package main

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/base64"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"strings"
	"sync"
	"time"
)

func proxyAuthorized(header, password string) bool {
	const prefix = "Basic "
	if len(header) < len(prefix) || !strings.EqualFold(header[:len(prefix)], prefix) {
		return false
	}
	decoded, err := base64.StdEncoding.DecodeString(strings.TrimSpace(header[len(prefix):]))
	if err != nil {
		return false
	}
	i := strings.LastIndexByte(string(decoded), ':')
	if i <= 0 || string(decoded[:i]) != "ze" {
		return false
	}
	return subtle.ConstantTimeCompare(decoded[i+1:], []byte(password)) == 1
}

// The multiplexer stops accepting when its listener closes, but leaves existing
// connections alive. Own those connections too so old credentials stop working
// immediately when the user stops or deletes this node.
type trackedListener struct {
	net.Listener
	mu          sync.Mutex
	connections map[*trackedConn]struct{}
	closed      bool
}

type trackedConn struct {
	net.Conn
	owner *trackedListener
}

func newTrackedListener(listener net.Listener) *trackedListener {
	return &trackedListener{Listener: listener, connections: make(map[*trackedConn]struct{})}
}

func (l *trackedListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		c.Close()
		return nil, net.ErrClosed
	}
	tracked := &trackedConn{Conn: c, owner: l}
	l.connections[tracked] = struct{}{}
	return tracked, nil
}

func (c *trackedConn) Close() error {
	c.owner.mu.Lock()
	delete(c.owner.connections, c)
	c.owner.mu.Unlock()
	return c.Conn.Close()
}

func (l *trackedListener) Close() error {
	l.mu.Lock()
	l.closed = true
	for c := range l.connections {
		_ = c.Conn.Close()
	}
	l.connections = nil
	l.mu.Unlock()
	return l.Listener.Close()
}

type streamDial func(context.Context, string, string) (net.Conn, error)

func serveHTTPProxy(listener net.Listener, dial streamDial, password string) {
	transport := &http.Transport{DialContext: dial, IdleConnTimeout: 30 * time.Second}
	defer transport.CloseIdleConnections()
	proxy := &httputil.ReverseProxy{
		Transport: transport,
		// ReverseProxy removes hop-by-hop headers and streams arbitrary-length
		// bodies. Strip the local proxy credential before contacting a peer.
		Rewrite: func(r *httputil.ProxyRequest) { r.Out.Header.Del("Proxy-Authorization") },
	}
	server := &http.Server{ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 60 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !proxyAuthorized(r.Header.Get("Proxy-Authorization"), password) {
			w.Header().Set("Proxy-Authenticate", `Basic realm="Ze Tailscale"`)
			http.Error(w, "proxy authentication required", http.StatusProxyAuthRequired)
			return
		}
		if r.Method == http.MethodConnect {
			serveConnect(w, r, dial)
			return
		}
		if r.URL.Scheme != "http" || r.URL.Host == "" {
			http.Error(w, "absolute HTTP URL required", http.StatusBadRequest)
			return
		}
		proxy.ServeHTTP(w, r)
	})}
	_ = server.Serve(listener)
}

func serveConnect(w http.ResponseWriter, r *http.Request, dial streamDial) {
	if _, _, err := net.SplitHostPort(r.Host); err != nil {
		http.Error(w, "CONNECT requires host:port", http.StatusBadRequest)
		return
	}
	upstream, err := dial(r.Context(), "tcp", r.Host)
	if err != nil {
		http.Error(w, "destination unreachable", http.StatusBadGateway)
		return
	}
	defer upstream.Close()
	client, buffer, err := http.NewResponseController(w).Hijack()
	if err != nil {
		http.Error(w, "CONNECT unavailable", http.StatusInternalServerError)
		return
	}
	defer client.Close()
	if _, err = buffer.WriteString("HTTP/1.1 200 Connection Established\r\n\r\n"); err != nil {
		return
	}
	if err = buffer.Flush(); err != nil {
		return
	}
	relay(client, upstream, buffer.Reader)
}

func relay(client, upstream net.Conn, buffered *bufio.Reader) {
	done := make(chan struct{})
	go func() {
		_, _ = io.Copy(upstream, buffered)
		if half, ok := upstream.(interface{ CloseWrite() error }); ok {
			_ = half.CloseWrite()
		} else {
			_ = upstream.Close()
		}
		close(done)
	}()
	_, _ = io.Copy(client, upstream)
	_ = client.Close()
	_ = upstream.Close()
	<-done
}
