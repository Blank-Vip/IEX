package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"

	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"tailscale.com/ipn"
	"tailscale.com/net/proxymux"
	"tailscale.com/net/socks5"
	"tailscale.com/tsnet"
)

type request struct {
	Operation          string `json:"operation"`
	Hostname           string `json:"hostname"`
	StateDir           string `json:"stateDir"`
	AuthKey            string `json:"authKey"`
	AcceptRoutes       bool   `json:"acceptRoutes"`
	ExitNodeIP         string `json:"exitNodeIP"`
	Address            string `json:"address"`
	ExitNodeDNS        bool   `json:"exitNodeDNS"`
	ExitNodeFailClosed bool   `json:"exitNodeFailClosed"`
	InterfaceName      string `json:"interfaceName"`
	Host               string `json:"host"`
	Port               int    `json:"port"`
}

type response struct {
	OK     bool            `json:"ok"`
	Error  string          `json:"error,omitempty"`
	Result json.RawMessage `json:"result,omitempty"`
}

var node struct {
	sync.Mutex
	server   *tsnet.Server
	proxy    net.Listener
	password string
	policy   routingPolicy
	stateDir string
}

func envelope(value any, err error) string {
	result := response{OK: err == nil}
	if err != nil {
		result.Error = err.Error()
	} else if value != nil {
		result.Result, _ = json.Marshal(value)
	}
	data, _ := json.Marshal(result)
	return string(data)
}

func handle(raw string) string {
	var input request
	if err := json.Unmarshal([]byte(raw), &input); err != nil {
		return envelope(nil, fmt.Errorf("invalid request: %w", err))
	}
	switch input.Operation {
	case "configure":
		return envelope(nil, configure(input))
	case "login":
		return envelope(nil, login())
	case "networkChanged":
		return envelope(nil, networkChanged(input.InterfaceName))
	case "proxy":
		value, err := proxyConfiguration()
		return envelope(value, err)
	case "forward":
		value, err := startSDKRelay(input.Host, input.Port)
		return envelope(value, err)
	case "status":
		value, err := status()
		return envelope(value, err)
	case "stop":
		return envelope(nil, stop())
	case "logout":
		return envelope(nil, logout())
	case "delete":
		return envelope(nil, deleteState(input.StateDir))
	case "dial":
		return envelope(nil, dial(input.Address))
	default:
		return envelope(nil, fmt.Errorf("unknown operation %q", input.Operation))
	}
}

func configure(input request) error {
	return configureAt(input, "")
}

func configureAt(input request, controlURL string) error {
	if input.StateDir == "" {
		return errors.New("Tailscale state directory is required")
	}
	if input.Hostname == "" {
		input.Hostname = "ze-ios"
	}
	node.Lock()
	defer node.Unlock()
	if node.server != nil {
		if input.StateDir != node.stateDir {
			return errors.New("the active device state directory differs")
		}
		if node.proxy == nil {
			if err := startProxyLocked(); err != nil {
				return err
			}
		}
		return updatePrefsLocked(input)
	}
	if err := os.MkdirAll(input.StateDir, 0700); err != nil {
		return fmt.Errorf("create state directory: %w", err)
	}
	server := &tsnet.Server{
		Hostname: input.Hostname, Dir: input.StateDir, AuthKey: input.AuthKey, ControlURL: controlURL,
		Logf: func(string, ...any) {}, UserLogf: func(string, ...any) {},
	}
	if err := server.Start(); err != nil {
		if server.Sys() != nil {
			_ = server.Close()
		}
		return fmt.Errorf("start Tailscale: %w", err)
	}
	node.server = server
	node.stateDir = input.StateDir
	if err := updatePrefsLocked(input); err != nil {
		_ = server.Close()
		node.server = nil
		return err
	}
	if err := startProxyLocked(); err != nil {
		_ = server.Close()
		node.server = nil
		return err
	}
	return nil
}

func startProxyLocked() error {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return fmt.Errorf("start local Tailscale proxy: %w", err)
	}
	secret := make([]byte, 24)
	if _, err := rand.Read(secret); err != nil {
		listener.Close()
		return fmt.Errorf("create proxy authentication secret: %w", err)
	}
	node.password = hex.EncodeToString(secret)
	node.proxy = newTrackedListener(listener)
	socksListener, httpListener := proxymux.SplitSOCKSAndHTTP(node.proxy)
	socksProxy := &socks5.Server{Logf: func(string, ...any) {}, Dialer: dialRouted, Username: "ze", Password: node.password}
	go func() { _ = socksProxy.Serve(socksListener) }()
	go serveHTTPProxy(httpListener, dialRouted, node.password)
	return nil
}

func proxyConfiguration() (map[string]any, error) {
	node.Lock()
	defer node.Unlock()
	if node.server == nil || node.proxy == nil || node.password == "" {
		return nil, errors.New("Tailscale local proxy is not running")
	}
	address := node.proxy.Addr().String()
	return map[string]any{"socksAddress": address, "httpAddress": address, "username": "ze", "password": node.password}, nil
}

func login() error {
	node.Lock()
	server := node.server
	node.Unlock()
	if server == nil {
		return errors.New("Tailscale node is not running")
	}
	client, err := server.LocalClient()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	return client.StartLoginInteractive(ctx)
}

func networkChanged(interfaceName string) error {
	if strings.TrimSpace(interfaceName) == "" {
		return errors.New("default interface name is empty")
	}
	updateDefaultInterface(interfaceName)
	node.Lock()
	server := node.server
	node.Unlock()
	if server == nil {
		return errors.New("Tailscale node is not running")
	}
	monitor := server.Sys().NetMon.Get()
	if monitor == nil {
		return errors.New("Tailscale network monitor is not initialized")
	}
	monitor.InjectEvent()
	return nil
}

func updatePrefsLocked(input request) error {
	client, err := node.server.LocalClient()
	if err != nil {
		return err
	}
	prefs := &ipn.MaskedPrefs{
		Prefs: ipn.Prefs{Hostname: input.Hostname, RouteAll: input.AcceptRoutes, CorpDNS: input.ExitNodeDNS, ExitNodeAllowLANAccess: input.ExitNodeIP != ""}, HostnameSet: true,
		CorpDNSSet: true, RouteAllSet: true, ExitNodeIPSet: true, ExitNodeIDSet: true, ExitNodeAllowLANAccessSet: true,
	}
	if input.ExitNodeIP != "" {
		ip, err := netip.ParseAddr(input.ExitNodeIP)
		if err != nil {
			return fmt.Errorf("invalid exit node IP: %w", err)
		}
		prefs.ExitNodeIP = ip
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	if _, err := client.EditPrefs(ctx, prefs); err != nil {
		return fmt.Errorf("update Tailscale preferences: %w", err)
	}
	node.policy = routingPolicy{exitIP: input.ExitNodeIP, acceptRoutes: input.AcceptRoutes, exitDNS: input.ExitNodeDNS, failClosed: input.ExitNodeFailClosed}
	return nil
}

func status() (map[string]any, error) {
	node.Lock()
	server, listener := node.server, node.proxy
	node.Unlock()
	if server == nil {
		return map[string]any{"running": false, "peers": []any{}}, nil
	}
	client, err := server.LocalClient()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	state, err := client.Status(ctx)
	if err != nil {
		return nil, err
	}
	peers := make([]map[string]any, 0, len(state.Peer))
	for _, peer := range state.Peer {
		addresses := make([]string, 0, len(peer.TailscaleIPs))
		for _, address := range peer.TailscaleIPs {
			addresses = append(addresses, address.String())
		}
		peers = append(peers, map[string]any{"hostname": peer.HostName, "dnsName": peer.DNSName, "online": peer.Online, "ips": addresses, "exitNode": peer.ExitNode, "exitNodeOption": peer.ExitNodeOption})
	}
	sort.Slice(peers, func(i, j int) bool { return fmt.Sprint(peers[i]["dnsName"]) < fmt.Sprint(peers[j]["dnsName"]) })
	addresses := make([]string, 0, len(state.TailscaleIPs))
	for _, address := range state.TailscaleIPs {
		addresses = append(addresses, address.String())
	}
	result := map[string]any{"running": true, "backendState": state.BackendState, "authURL": state.AuthURL, "ips": addresses, "peers": peers}
	if state.Self != nil {
		result["dnsName"] = state.Self.DNSName
	}
	if state.CurrentTailnet != nil {
		result["tailnet"] = state.CurrentTailnet.Name
		result["magicDNSSuffix"] = state.CurrentTailnet.MagicDNSSuffix
	}
	if listener != nil {
		result["proxyAddress"] = listener.Addr().String()
	}
	return result, nil
}

func stop() error {
	node.Lock()
	defer node.Unlock()
	closeSDKRelays()
	if node.proxy != nil {
		_ = node.proxy.Close()
		node.proxy = nil
	}
	node.policy = routingPolicy{}
	node.stateDir = ""
	node.password = ""
	if node.server == nil {
		return nil
	}
	server := node.server
	node.server = nil
	return server.Close()
}

func logout() error {
	node.Lock()
	server := node.server
	node.Unlock()
	if server == nil {
		return stop()
	}
	client, err := server.LocalClient()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	if err := client.Logout(ctx); err != nil {
		return err
	}
	return stop()
}

func deleteState(stateDir string) error {
	if !validStatePath(stateDir) {
		return errors.New("invalid Tailscale application state directory")
	}
	if err := logout(); err != nil {
		return err
	}
	if err := os.RemoveAll(stateDir); err != nil {
		return fmt.Errorf("remove Tailscale state: %w", err)
	}
	return nil
}

func validStatePath(stateDir string) bool {
	cleaned := filepath.Clean(stateDir)
	if !filepath.IsAbs(cleaned) || filepath.Base(cleaned) != "Tailscale" || filepath.Base(filepath.Dir(cleaned)) != "Application Support" {
		return false
	}
	entry, err := os.Lstat(cleaned)
	return os.IsNotExist(err) || (err == nil && entry.IsDir() && entry.Mode()&os.ModeSymlink == 0)
}

func dial(address string) error {
	if address == "" {
		return errors.New("address is required")
	}
	node.Lock()
	server := node.server
	node.Unlock()
	if server == nil {
		return errors.New("Tailscale is stopped")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	connection, err := dialRouted(ctx, "tcp", address)
	if err != nil {
		return err
	}
	return connection.Close()
}

func main() {}
