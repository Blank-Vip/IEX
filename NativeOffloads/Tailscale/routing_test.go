package main

import (
	"net/netip"
	"testing"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/types/key"
	"tailscale.com/types/views"
)

func TestTailnetDestinationClassification(t *testing.T) {
	peerIP := netip.MustParseAddr("100.99.2.3")
	subnetIP := netip.MustParseAddr("10.20.30.40")
	routes := views.SliceOf([]netip.Prefix{netip.MustParsePrefix("10.20.30.0/24")})
	status := &ipnstate.Status{
		CurrentTailnet: &ipnstate.TailnetStatus{Name: "tailnet", MagicDNSSuffix: "ze.test.ts.net."},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{key.NodePublic{}: {
			DNSName:       "nas.ze.test.ts.net.",
			TailscaleIPs:  []netip.Addr{peerIP},
			Online:        true,
			PrimaryRoutes: &routes,
		}},
	}
	cases := []struct {
		name string
		want bool
	}{
		{"NAS.ze.test.ts.net.", true},
		{"ze.test.ts.net", true},
		{"nas", true},
		{peerIP.String(), false},
		{"fd7a:115c:a1e0::12", false},
		{"203.0.113.1", false},
		{"public.example", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := isMagicDNSName(tc.name, status); got != tc.want {
				t.Fatalf("isMagicDNSName() = %t, want %t", got, tc.want)
			}
		})
	}
	if !tailnetIP(peerIP, status, false) {
		t.Fatal("peer address must stay on the tailnet")
	}
	if tailnetIP(subnetIP, status, false) {
		t.Fatal("a subnet route must be ignored when acceptance is off")
	}
	if !tailnetIP(subnetIP, status, true) {
		t.Fatal("an accepted subnet route must stay on the tailnet")
	}
}

func TestExitNodeFailClosedWhenPeerIsOffline(t *testing.T) {
	ip := netip.MustParseAddr("100.88.0.2")
	peer := &ipnstate.PeerStatus{TailscaleIPs: []netip.Addr{ip}, ExitNodeOption: true, Online: false}
	status := &ipnstate.Status{Peer: map[key.NodePublic]*ipnstate.PeerStatus{key.NodePublic{}: peer}}
	if exitNodeReady(status, ip.String()) {
		t.Fatal("offline exit node must not be reported ready")
	}
	peer.Online = true
	peer.ExitNode = true
	if !exitNodeReady(status, ip.String()) {
		t.Fatal("selected online exit node must be reported ready")
	}
}

func TestDeleteRejectsPathOutsideAppStateDirectoryShape(t *testing.T) {
	for _, path := range []string{"", "root/Tailscale", "C:/Users/Example", "C:/else/Tailscale/child", "C:/else/Arbitrary/Tailscale"} {
		if validStatePath(path) {
			t.Fatalf("deleteState(%q) accepted unsafe path", path)
		}
	}
}
