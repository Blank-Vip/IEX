package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"github.com/miekg/dns"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/tsaddr"
	"tailscale.com/tsnet"
	"tailscale.com/wgengine/netstack"
)

type routingPolicy struct {
	exitIP       string
	exitDNS      bool
	failClosed   bool
	acceptRoutes bool
}

func dialRouted(ctx context.Context, network, address string) (net.Conn, error) {
	node.Lock()
	server, policy := node.server, node.policy
	node.Unlock()
	if server == nil {
		return nil, errors.New("Tailscale is stopped")
	}
	return dialForNode(ctx, server, policy, network, address)
}

func dialForNode(ctx context.Context, server *tsnet.Server, policy routingPolicy, network, address string) (net.Conn, error) {
	host, portText, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	port, err := strconv.ParseUint(portText, 10, 16)
	if err != nil || port == 0 {
		return nil, errors.New("invalid destination port")
	}
	// Application traffic can keep using its normal route during interactive login.
	// Tailnet destinations never fall back to a public address lookup.
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	client, err := server.LocalClient()
	if err != nil {
		return nil, err
	}
	st, err := client.Status(ctx)
	if err != nil {
		return nil, err
	}
	if policy.exitIP != "" && policy.failClosed && !exitNodeReady(st, policy.exitIP) && !isMagicDNSName(host, st) {
		return nil, errors.New("selected Tailscale exit node is not available")
	}
	magicDNS := isMagicDNSName(host, st)
	if st.BackendState != "Running" && (magicDNS || policy.exitIP != "" || !strings.Contains(host, ".")) {
		return nil, fmt.Errorf("Tailscale node is %s", st.BackendState)
	}
	var ips []netip.Addr
	if ip, err := netip.ParseAddr(host); err == nil {
		ips = []netip.Addr{ip.Unmap()}
	} else if magicDNS || (policy.exitIP != "" && (policy.exitDNS || policy.failClosed)) {
		ips, err = resolveThroughNode(ctx, server, host, st, magicDNS)
		if err != nil {
			return nil, err
		}
	} else {
		ips, err = net.DefaultResolver.LookupNetIP(ctx, "ip", host)
		if err != nil {
			return nil, err
		}
	}
	var failures []error
	for _, ip := range ips {
		ip = ip.Unmap()
		tail := tailnetIP(ip, st, policy.acceptRoutes)
		exit := policy.exitIP != "" && !ip.IsLoopback()
		if exit && !tail && !exitNodeReady(st, policy.exitIP) {
			if policy.failClosed {
				return nil, errors.New("selected Tailscale exit node is not available")
			}
			exit = false
		}
		ipp := netip.AddrPortFrom(ip, uint16(port))
		var conn net.Conn
		if tail || exit {
			if st.BackendState != "Running" {
				return nil, errors.New("Tailscale is not connected")
			}
			core, ok := server.Sys().Netstack.GetOK()
			stack, typed := core.(*netstack.Impl)
			if !ok || !typed || stack == nil {
				return nil, errors.New("Tailscale network stack unavailable")
			}
			// Pin the chosen route to userspace, even if the peer disappears
			// between the status snapshot and the dial. No host-network fallback.
			switch network {
			case "tcp", "tcp4", "tcp6":
				conn, err = stack.DialContextTCP(ctx, ipp)
			case "udp", "udp4", "udp6":
				conn, err = stack.DialContextUDP(ctx, ipp)
			default:
				return nil, errors.New("unsupported transport")
			}
		} else {
			conn, err = (&net.Dialer{}).DialContext(ctx, network, ipp.String())
		}
		if err == nil {
			return conn, nil
		}
		failures = append(failures, err)
	}
	if len(failures) == 0 {
		return nil, errors.New("no usable address for host")
	}
	return nil, errors.Join(failures...)
}

func isMagicDNSName(host string, st *ipnstate.Status) bool {
	host = strings.TrimSuffix(strings.ToLower(host), ".")
	if st.CurrentTailnet != nil {
		suffix := strings.ToLower(strings.TrimSuffix(st.CurrentTailnet.MagicDNSSuffix, "."))
		if suffix != "" && (host == suffix || strings.HasSuffix(host, "."+suffix)) {
			return true
		}
	}
	if strings.HasSuffix(host, ".ts.net") {
		return true
	}
	for _, peer := range st.Peer {
		full := strings.TrimSuffix(strings.ToLower(peer.DNSName), ".")
		short, _, _ := strings.Cut(full, ".")
		if full != "" && (host == full || host == short) {
			return true
		}
	}
	return false
}

func tailnetIP(ip netip.Addr, st *ipnstate.Status, acceptRoutes bool) bool {
	if tsaddr.IsTailscaleIP(ip) {
		return true
	}
	for _, peer := range st.Peer {
		for _, addr := range peer.TailscaleIPs {
			if addr == ip {
				return true
			}
		}
		if acceptRoutes && peer.Online && peer.PrimaryRoutes != nil {
			for _, route := range peer.PrimaryRoutes.All() {
				if route.Bits() > 0 && route.Contains(ip) {
					return true
				}
			}
		}
	}
	return false
}

func exitNodeReady(st *ipnstate.Status, requested string) bool {
	ip, err := netip.ParseAddr(requested)
	if err != nil {
		return false
	}
	for _, peer := range st.Peer {
		if !peer.Online || !peer.ExitNode {
			continue
		}
		for _, addr := range peer.TailscaleIPs {
			if addr == ip {
				return true
			}
		}
	}
	return false
}

func resolveThroughNode(ctx context.Context, server *tsnet.Server, host string, st *ipnstate.Status, magic bool) ([]netip.Addr, error) {
	if magic {
		name := strings.TrimSuffix(strings.ToLower(host), ".")
		for _, peer := range st.Peer {
			full := strings.TrimSuffix(strings.ToLower(peer.DNSName), ".")
			short, _, _ := strings.Cut(full, ".")
			if full != "" && (name == full || name == short) && len(peer.TailscaleIPs) != 0 {
				return peer.TailscaleIPs, nil
			}
		}
	}
	if magic && !strings.Contains(host, ".") && st.CurrentTailnet != nil {
		host = host + "." + strings.TrimSuffix(st.CurrentTailnet.MagicDNSSuffix, ".")
	}
	manager, ok := server.Sys().DNSManager.GetOK()
	if !ok {
		return nil, errors.New("Tailscale DNS manager unavailable")
	}
	var addresses []netip.Addr
	var lastErr error
	for _, qtype := range []uint16{dns.TypeA, dns.TypeAAAA} {
		q := new(dns.Msg)
		q.SetQuestion(dns.Fqdn(host), qtype)
		wire, err := q.Pack()
		if err != nil {
			return nil, err
		}
		reply, err := manager.Query(ctx, wire, "tcp", netip.MustParseAddrPort("127.0.0.1:0"))
		if err != nil {
			lastErr = err
			continue
		}
		answer := new(dns.Msg)
		if err = answer.Unpack(reply); err != nil {
			lastErr = err
			continue
		}
		if answer.Rcode != dns.RcodeSuccess {
			lastErr = fmt.Errorf("Tailscale DNS response %s", dns.RcodeToString[answer.Rcode])
			continue
		}
		for _, rr := range answer.Answer {
			var data net.IP
			switch result := rr.(type) {
			case *dns.A:
				data = result.A
			case *dns.AAAA:
				data = result.AAAA
			}
			if ip, ok := netip.AddrFromSlice(data); ok {
				addresses = append(addresses, ip.Unmap())
			}
		}
	}
	if len(addresses) == 0 {
		if lastErr != nil {
			return nil, lastErr
		}
		return nil, errors.New("Tailscale DNS returned no address")
	}
	return addresses, nil
}
