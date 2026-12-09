package main

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"time"

	"github.com/miekg/dns"
	"tailscale.com/tsnet"
)

type guestRouteKey struct {
	fd     int
	udp    bool
	target netip.AddrPort
}

type guestRoute struct {
	local    netip.AddrPort
	cancel   context.CancelFunc
	listener io.Closer
	mu       sync.Mutex
	streams  []io.Closer
	closed   bool
}

var guestRoutes = struct {
	sync.Mutex
	entries map[guestRouteKey]*guestRoute
}{entries: make(map[guestRouteKey]*guestRoute)}

func (r *guestRoute) add(c io.Closer) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed {
		c.Close()
		return false
	}
	r.streams = append(r.streams, c)
	return true
}

func (r *guestRoute) close() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed {
		return
	}
	r.closed = true
	r.cancel()
	r.listener.Close()
	for _, c := range r.streams {
		c.Close()
	}
}

func closeGuestRoutes(fd int) {
	guestRoutes.Lock()
	defer guestRoutes.Unlock()
	for key, r := range guestRoutes.entries {
		if fd == -1 || key.fd == fd {
			delete(guestRoutes.entries, key)
			r.close()
		}
	}
}

func forgetGuestRoute(key guestRouteKey, r *guestRoute) {
	guestRoutes.Lock()
	if guestRoutes.entries[key] == r {
		delete(guestRoutes.entries, key)
	}
	guestRoutes.Unlock()
	r.close()
}

func guestOriginal(fd int, udp bool, local netip.AddrPort) (netip.AddrPort, bool) {
	guestRoutes.Lock()
	defer guestRoutes.Unlock()
	for key, r := range guestRoutes.entries {
		if key.fd == fd && key.udp == udp && r.local == local {
			return key.target, true
		}
	}
	return netip.AddrPort{}, false
}

func guestEndpoint(key guestRouteKey, sourcePort int) (netip.AddrPort, error) {
	target := key.target.Addr()
	if target.IsUnspecified() || target.IsMulticast() || target.IsLinkLocalUnicast() ||
		target.IsLoopback() && key.target.Port() != 53 {
		return netip.AddrPort{}, nil
	}
	node.Lock()
	server, policy := node.server, node.policy
	if server == nil {
		node.Unlock()
		return netip.AddrPort{}, nil
	}
	guestRoutes.Lock()
	node.Unlock()
	defer guestRoutes.Unlock()
	if existing := guestRoutes.entries[key]; existing != nil {
		return existing.local, nil
	}
	if len(guestRoutes.entries) >= 1024 {
		return netip.AddrPort{}, errors.New("too many guest flows")
	}
	loop := netip.MustParseAddr("127.0.0.1")
	network := "4"
	if target.Is6() {
		loop = netip.IPv6Loopback()
		network = "6"
	}
	ctx, cancel := context.WithCancel(context.Background())
	r := &guestRoute{cancel: cancel}
	if key.udp {
		s, err := net.ListenUDP("udp"+network, net.UDPAddrFromAddrPort(netip.AddrPortFrom(loop, 0)))
		if err != nil {
			cancel()
			return netip.AddrPort{}, err
		}
		r.listener, r.local = s, s.LocalAddr().(*net.UDPAddr).AddrPort()
		guestRoutes.entries[key] = r
		go runGuestUDP(ctx, r, key, s, sourcePort, server, policy)
	} else {
		s, err := net.ListenTCP("tcp"+network, net.TCPAddrFromAddrPort(netip.AddrPortFrom(loop, 0)))
		if err != nil {
			cancel()
			return netip.AddrPort{}, err
		}
		r.listener, r.local = s, s.Addr().(*net.TCPAddr).AddrPort()
		guestRoutes.entries[key] = r
		go runGuestTCP(ctx, r, key, s, sourcePort, server, policy)
	}
	return r.local, nil
}

func runGuestTCP(ctx context.Context, r *guestRoute, key guestRouteKey, s *net.TCPListener, sourcePort int, server *tsnet.Server, policy routingPolicy) {
	defer forgetGuestRoute(key, r)
	s.SetDeadline(time.Now().Add(15 * time.Second))
	var client *net.TCPConn
	for {
		accepted, err := s.AcceptTCP()
		if err != nil {
			return
		}
		peer := accepted.RemoteAddr().(*net.TCPAddr)
		if peer.Port == sourcePort && peer.IP.IsLoopback() {
			client = accepted
			break
		}
		accepted.Close()
	}
	s.Close()
	if !r.add(client) {
		return
	}
	if key.target.Port() == 53 {
		for {
			var length uint16
			if binary.Read(client, binary.BigEndian, &length) != nil || length == 0 {
				return
			}
			wire := make([]byte, length)
			if _, err := io.ReadFull(client, wire); err != nil {
				return
			}
			answer, err := guestDNS(ctx, server, policy, key.target, wire, true)
			if err != nil || len(answer) > 65535 {
				return
			}
			if binary.Write(client, binary.BigEndian, uint16(len(answer))) != nil {
				return
			}
			if _, err = client.Write(answer); err != nil {
				return
			}
		}
	}
	upstream, err := dialForNode(ctx, server, policy, "tcp", key.target.String())
	if err != nil || !r.add(upstream) {
		return
	}
	relay(client, upstream, bufio.NewReader(client))
}

func runGuestUDP(ctx context.Context, r *guestRoute, key guestRouteKey, s *net.UDPConn, sourcePort int, server *tsnet.Server, policy routingPolicy) {
	defer forgetGuestRoute(key, r)
	var upstream net.Conn
	var buffer [65535]byte
	for {
		s.SetReadDeadline(time.Now().Add(2 * time.Minute))
		n, peer, err := s.ReadFromUDPAddrPort(buffer[:])
		if err != nil {
			return
		}
		if !peer.Addr().IsLoopback() || int(peer.Port()) != sourcePort {
			continue
		}
		if key.target.Port() == 53 {
			answer, err := guestDNS(ctx, server, policy, key.target, buffer[:n], false)
			if err == nil {
				_, _ = s.WriteToUDPAddrPort(answer, peer)
			}
			continue
		}
		if upstream == nil {
			upstream, err = dialForNode(ctx, server, policy, "udp", key.target.String())
			if err != nil || !r.add(upstream) {
				return
			}
			go func(replyTo netip.AddrPort, remote net.Conn) {
				var reply [65535]byte
				for {
					n, err := remote.Read(reply[:])
					if err != nil {
						return
					}
					if _, err = s.WriteToUDPAddrPort(reply[:n], replyTo); err != nil {
						return
					}
				}
			}(peer, upstream)
		}
		if _, err = upstream.Write(buffer[:n]); err != nil {
			return
		}
	}
}

func guestDNS(ctx context.Context, server *tsnet.Server, policy routingPolicy, resolver netip.AddrPort, wire []byte, tcp bool) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	var query dns.Msg
	if err := query.Unpack(wire); err != nil {
		return nil, err
	}
	if query.Response || len(query.Question) != 1 {
		return nil, errors.New("invalid guest DNS request")
	}
	client, err := server.LocalClient()
	if err != nil {
		return nil, err
	}
	state, err := client.Status(ctx)
	if err != nil {
		return nil, err
	}
	host := query.Question[0].Name
	if policy.exitIP != "" && policy.failClosed && !exitNodeReady(state, policy.exitIP) && !isMagicDNSName(host, state) {
		return nil, errors.New("selected Tailscale exit node is not available")
	}
	routeViaNode := isMagicDNSName(host, state) || tailnetIP(resolver.Addr(), state, policy.acceptRoutes) ||
		policy.exitIP != "" && (policy.exitDNS || policy.failClosed)
	network := "udp"
	if tcp {
		network = "tcp"
	}
	if !routeViaNode {
		answer, _, err := (&dns.Client{Net: network}).ExchangeContext(ctx, &query, resolver.String())
		if err != nil {
			return nil, err
		}
		return answer.Pack()
	}
	// A bare MagicDNS peer name is expanded before asking the node resolver.
	// Keep the guest's original question and supply a CNAME for that expansion.
	original := host
	if isMagicDNSName(host, state) && dns.CountLabel(host) == 1 && state.CurrentTailnet != nil {
		host = dns.Fqdn(host + state.CurrentTailnet.MagicDNSSuffix)
		query.Question[0].Name = host
		wire, err = query.Pack()
		if err != nil {
			return nil, err
		}
	}
	resolverAPI, ok := server.Sys().DNSManager.GetOK()
	if !ok {
		return nil, errors.New("node DNS unavailable")
	}
	answer, err := resolverAPI.Query(ctx, wire, network, netip.MustParseAddrPort("127.0.0.1:0"))
	if err != nil || host == original {
		return answer, err
	}
	var message dns.Msg
	if err = message.Unpack(answer); err != nil {
		return nil, err
	}
	if len(message.Question) != 1 {
		return nil, errors.New("invalid DNS response")
	}
	message.Question[0].Name = original
	if len(message.Answer) > 0 {
		message.Answer = append([]dns.RR{&dns.CNAME{Hdr: dns.RR_Header{Name: original, Rrtype: dns.TypeCNAME, Class: dns.ClassINET, Ttl: 60}, Target: host}}, message.Answer...)
	}
	return message.Pack()
}
