package main

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"strconv"
	"strings"
	"time"
)

// Protected by node.Mutex, including closeSDKRelays called from stop().
var sdkRelays = make(map[io.Closer]struct{})

func closeSDKRelays() {
	closeGuestRoutes(-1)
	for stream := range sdkRelays {
		stream.Close()
		delete(sdkRelays, stream)
	}
}

func releaseSDKStream(stream io.Closer) {
	stream.Close()
	node.Lock()
	delete(sdkRelays, stream)
	node.Unlock()
}

// Some iOS libraries only accept a host and TCP port. Limit each local entry
// to one connection to one predetermined destination and expire it promptly
// when the caller cancels or fails before connecting.
func startSDKRelay(host string, port int) (map[string]any, error) {
	if host == "" || strings.ContainsAny(host, "\r\n /@") || port < 1 || port > 65535 {
		return nil, errors.New("invalid TCP destination")
	}
	node.Lock()
	server, policy := node.server, node.policy
	defer node.Unlock()
	if server == nil {
		return nil, errors.New("Tailscale is stopped")
	}
	target := net.JoinHostPort(host, strconv.Itoa(port))
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return nil, err
	}
	if err := listener.SetDeadline(time.Now().Add(8 * time.Second)); err != nil {
		listener.Close()
		return nil, err
	}
	sdkRelays[listener] = struct{}{}
	go func() {
		client, err := listener.AcceptTCP()
		releaseSDKStream(listener)
		if err != nil {
			return
		}
		node.Lock()
		current := server == node.server
		if current {
			sdkRelays[client] = struct{}{}
		}
		node.Unlock()
		defer releaseSDKStream(client)
		if !current {
			return
		}
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		upstream, err := dialForNode(ctx, server, policy, "tcp", target)
		cancel()
		if err != nil {
			return
		}
		node.Lock()
		current = server == node.server
		if current {
			sdkRelays[upstream] = struct{}{}
		}
		node.Unlock()
		defer releaseSDKStream(upstream)
		if !current {
			return
		}
		relay(client, upstream, bufio.NewReader(client))
	}()
	return map[string]any{"address": listener.Addr().String()}, nil
}
