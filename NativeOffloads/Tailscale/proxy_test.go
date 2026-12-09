package main

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"
)

// Both the proxy's password challenge and the original HTTP/TLS exchanges
// run over real TCP sockets. A dialer pointed at a loopback fixture keeps
// these regression tests independent of the user's tailnet.
func TestHTTPProxyTraffic(t *testing.T) {
	origin := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Proxy-Authorization") != "" {
			t.Error("proxy credential was forwarded")
		}
		payload, err := io.ReadAll(r.Body)
		if err != nil {
			t.Error(err)
		}
		_, _ = w.Write(payload)
	})
	for _, tls := range []bool{false, true} {
		var service *httptest.Server
		if tls {
			service = httptest.NewTLSServer(origin)
		} else {
			service = httptest.NewServer(origin)
		}
		t.Cleanup(service.Close)
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		tracked := newTrackedListener(ln)
		t.Cleanup(func() { tracked.Close() })
		go serveHTTPProxy(tracked, (&net.Dialer{}).DialContext, "test-secret")
		endpoint := &url.URL{Scheme: "http", Host: ln.Addr().String(), User: url.UserPassword("ze", "wrong")}
		transport := &http.Transport{Proxy: http.ProxyURL(endpoint)}
		if tls {
			transport.TLSClientConfig = service.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
		}
		client := &http.Client{Transport: transport, Timeout: 5 * time.Second}
		resp, err := client.Get(service.URL)
		if tls {
			if err == nil {
				resp.Body.Close()
				t.Fatal("CONNECT accepted wrong password")
			}
		} else {
			if err != nil {
				t.Fatal(err)
			}
			resp.Body.Close()
			if resp.StatusCode != 407 {
				t.Fatalf("auth status %d", resp.StatusCode)
			}
		}
		endpoint.User = url.UserPassword("ze", "test-secret")
		transport.CloseIdleConnections()
		body := bytes.Repeat([]byte("Ze test payload"), 16000)
		resp, err = client.Post(service.URL, "application/octet-stream", bytes.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		data, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil || resp.StatusCode != 200 || !bytes.Equal(data, body) {
			t.Fatalf("transfer: tls=%v status=%d length=%d err=%v", tls, resp.StatusCode, len(data), err)
		}
		tracked.Close()
		req, err := http.NewRequestWithContext(context.Background(), "GET", service.URL, nil)
		if err != nil {
			t.Fatal(err)
		}
		if resp, err = client.Do(req); err == nil {
			resp.Body.Close()
			t.Fatal("stopped proxy accepted request")
		}
	}
}
