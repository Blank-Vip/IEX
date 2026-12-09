package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/net/proxy"
	"tailscale.com/net/netns"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration"
	"tailscale.com/tstest/integration/testcontrol"
)

func TestNodeLifecycleAndTailnetTraffic(t *testing.T) {
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	discard := func(string, ...any) {}
	control := &testcontrol.Server{
		DERPMap:   integration.RunDERPAndSTUN(t, discard, "127.0.0.1"),
		DNSConfig: &tailcfg.DNSConfig{Proxied: true}, MagicDNSDomain: "ze-tests.ts.net",
		RequireAuth: true, AllNodesSameUser: true, Logf: discard,
	}
	control.HTTPTestServer = httptest.NewUnstartedServer(control)
	control.HTTPTestServer.Start()
	t.Cleanup(control.HTTPTestServer.Close)
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	config := request{StateDir: filepath.Join(t.TempDir(), "Application Support", "Tailscale"), Hostname: "ze-test"}
	if err := configureAt(config, control.HTTPTestServer.URL); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stop() })
	authorize := func(server *tsnet.Server) {
		t.Helper()
		client, err := server.LocalClient()
		if err != nil {
			t.Fatal(err)
		}
		for {
			s, err := client.Status(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if s.AuthURL != "" && control.CompleteAuth(s.AuthURL) {
				return
			}
			if s.BackendState == "Running" {
				return
			}
			select {
			case <-ctx.Done():
				t.Fatal("authorization URL timeout")
			case <-time.After(100 * time.Millisecond):
			}
		}
	}
	if err := login(); err != nil {
		t.Fatal(err)
	}
	authorize(node.server)
	before, err := node.server.Up(ctx)
	if err != nil {
		t.Fatal(err)
	}

	peer := &tsnet.Server{Dir: t.TempDir(), Hostname: "peer-test", ControlURL: control.HTTPTestServer.URL, Logf: discard, UserLogf: discard}
	if err := peer.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = peer.Close() })
	authorize(peer)
	p, err := peer.Up(ctx)
	if err != nil {
		t.Fatal(err)
	}
	ln, err := peer.Listen("tcp", ":18080")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			_, _ = io.WriteString(c, "Ze echo")
			c.Close()
		}
	}()

	// Wait for the peer's DNS registration to propagate to the first node.
	localClient, _ := node.server.LocalClient()
	for {
		st, err := localClient.Status(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if isMagicDNSName("peer-test", st) {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("peer registration timeout")
		case <-time.After(100 * time.Millisecond):
		}
	}
	exerciseGuestRoutes(t, ctx, peer, p.TailscaleIPs[0])
	endpoint, err := proxyConfiguration()
	if err != nil {
		t.Fatal(err)
	}
	entry, err := proxy.SOCKS5("tcp", endpoint["socksAddress"].(string), &proxy.Auth{User: "ze", Password: endpoint["password"].(string)}, &net.Dialer{Timeout: 8 * time.Second})
	if err != nil {
		t.Fatal(err)
	}
	for _, host := range []string{p.TailscaleIPs[0].String(), "peer-test", p.Self.DNSName} {
		c, err := entry.(proxy.ContextDialer).DialContext(ctx, "tcp", net.JoinHostPort(host, "18080"))
		if err != nil {
			t.Fatalf("dial %s: %v", host, err)
		}
		c.SetDeadline(time.Now().Add(4 * time.Second))
		payload, err := io.ReadAll(c)
		c.Close()
		if err != nil || string(payload) != "Ze echo" {
			t.Fatalf("bad response via %s: %q, %v", host, payload, err)
		}
	}
	if err := stop(); err != nil {
		t.Fatal(err)
	}
	if err := configureAt(config, control.HTTPTestServer.URL); err != nil {
		t.Fatal(err)
	}
	after, err := node.server.Up(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprint(before.TailscaleIPs) != fmt.Sprint(after.TailscaleIPs) {
		t.Fatal("identity changed after restart")
	}
	if err := deleteState(config.StateDir); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(config.StateDir); !os.IsNotExist(err) {
		t.Fatalf("state directory still exists: %v", err)
	}
}
