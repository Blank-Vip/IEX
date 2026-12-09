package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/miekg/dns"
	"tailscale.com/tsnet"
)

func exerciseGuestRoutes(t *testing.T, ctx context.Context, peer *tsnet.Server, peerIP netip.Addr) {
	t.Helper()
	// Reserve a source port, mirroring the iSH socket bind before its call
	// into the bridge. The guest-facing traffic below is ordinary TCP/UDP.
	src, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	tcpSrc := src.Addr().(*net.TCPAddr)
	src.Close()
	key := guestRouteKey{1001, false, netip.AddrPortFrom(peerIP, 18080)}
	dst, err := guestEndpoint(key, tcpSrc.Port)
	if err != nil || !dst.IsValid() {
		t.Fatalf("TCP allocation: %v %v", dst, err)
	}
	dialer := &net.Dialer{LocalAddr: tcpSrc}
	c, err := dialer.DialContext(ctx, "tcp", dst.String())
	if err != nil {
		t.Fatal(err)
	}
	c.SetDeadline(time.Now().Add(5 * time.Second))
	payload, err := io.ReadAll(c)
	c.Close()
	if err != nil || string(payload) != "Ze echo" {
		t.Fatalf("guest TCP read: %q %v", payload, err)
	}
	closeGuestRoutes(key.fd)

	udpServer, err := peer.ListenPacket("udp4", net.JoinHostPort(peerIP.String(), "18081"))
	if err != nil {
		t.Fatal(err)
	}
	defer udpServer.Close()
	go func() {
		var b [128]byte
		n, src, err := udpServer.ReadFrom(b[:])
		if err == nil {
			udpServer.WriteTo(b[:n], src)
		}
	}()
	guest, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer guest.Close()
	testDatagram := func(target netip.AddrPort, request []byte) []byte {
		t.Helper()
		k := guestRouteKey{1002, true, target}
		local, err := guestEndpoint(k, guest.LocalAddr().(*net.UDPAddr).Port)
		if err != nil {
			t.Fatal(err)
		}
		_, err = guest.WriteToUDPAddrPort(request, local)
		if err != nil {
			t.Fatal(err)
		}
		guest.SetReadDeadline(time.Now().Add(6 * time.Second))
		var b [4096]byte
		n, from, err := guest.ReadFromUDPAddrPort(b[:])
		if err != nil {
			t.Fatal(err)
		}
		original, ok := guestOriginal(k.fd, true, from)
		if !ok || original != target {
			t.Fatalf("original source = %v, want %v", original, target)
		}
		return b[:n]
	}
	defer closeGuestRoutes(1002)
	if got := string(testDatagram(netip.AddrPortFrom(peerIP, 18081), []byte("echo datagram"))); got != "echo datagram" {
		t.Fatalf("UDP echo %q", got)
	}
	query := new(dns.Msg)
	query.SetQuestion("peer-test.", dns.TypeA)
	q, err := query.Pack()
	if err != nil {
		t.Fatal(err)
	}
	var reply dns.Msg
	if err := reply.Unpack(testDatagram(netip.MustParseAddrPort("192.0.2.53:53"), q)); err != nil {
		t.Fatal(err)
	}
	for _, rr := range reply.Answer {
		if a, ok := rr.(*dns.A); ok && a.A.String() == peerIP.String() {
			return
		}
	}
	t.Fatal(fmt.Sprintf("missing MagicDNS address %s: %v", peerIP, reply.Answer))
}
