// Only in the temporary --live-network-change signed copy. Substitute
// observations, never change a host interface, route, or recovery signal.
package main

import (
	"context"
	"errors"
	"net/netip"
	"os"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/component/iface"
	C "github.com/metacubex/mihomo/constant"
)

type networkFault struct {
	kind, tunnel string
}

var activeFault atomic.Pointer[networkFault]

func requestedFault() string {
	data, _ := os.ReadFile(proofFile + ".trigger")
	return string(data)
}

func observed(fault string) {
	if os.WriteFile(proofFile+".observed", []byte(fault), 0600) != nil {
		os.Exit(1)
	}
}

func sampleNetwork(n tunNetwork) (tunNetwork, error) {
	if f := activeFault.Load(); f != nil && f.kind == "link-loss" {
		observed(f.kind)
		return tunNetwork{}, unavailable
	}
	switch requestedFault() {
	case "gateway":
		if os.Args[1] == "run-single-target-v2" {
			n.gateway = n.gateway.Next()
			observed("gateway")
		}
	case "dns-address":
		if os.Args[1] == "dns-tun-v1" {
			n.addresses = nil
			observed("dns-address")
		}
	}
	return n, nil
}

func sampleFinder(name string) string {
	if f := activeFault.Load(); f != nil {
		switch f.kind {
		case "switch":
			observed(f.kind)
			return "en-test"
		case "loop":
			observed(f.kind)
			return f.tunnel
		}
	}
	return name
}

// Run synchronously on the lease watcher so it cannot withdraw the stack
// before the first failed dial. Only the production guard ends the session.
func networkTick(rt *localRuntime, tunnel string) {
	f := requestedFault()
	switch f {
	case "switch", "loop", "link-loss":
	default:
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	direct := rt.active.Proxies["DIRECT"]
	activeFault.Store(&networkFault{kind: f, tunnel: tunnel})
	conn, err := direct.DialContext(ctx, &C.Metadata{Type: C.TUN, NetWork: C.TCP, DstIP: singleTargetIP, DstPort: 7443})
	activeFault.Store(nil)
	if conn != nil {
		conn.Close()
		return
	}
	if !errors.Is(err, iface.ErrIfaceNotFound) {
		return
	}

	// The original network is visible again. The old grant must stay dead.
	packet, err := direct.ListenPacketContext(ctx, &C.Metadata{Type: C.TUN, NetWork: C.UDP, DstIP: singleTargetIP, DstPort: 7443})
	if packet != nil {
		packet.Close()
		return
	}
	if !errors.Is(err, iface.ErrIfaceNotFound) {
		return
	}
	node, err := outbound.NewSocks5(outbound.Socks5Option{Name: "Fixture", Server: singleTargetIP.String(), Port: 1080, UDP: true})
	if err != nil {
		return
	}
	dst := netip.MustParseAddr("203.0.113.10")
	conn, err = node.DialContext(ctx, &C.Metadata{Type: C.TUN, NetWork: C.TCP, DstIP: dst, DstPort: 443})
	if conn != nil {
		conn.Close()
		return
	}
	if !errors.Is(err, iface.ErrIfaceNotFound) {
		return
	}
	packet, err = node.ListenPacketContext(ctx, &C.Metadata{Type: C.TUN, NetWork: C.UDP, DstIP: dst, DstPort: 443})
	if packet != nil {
		packet.Close()
		return
	}
	if !errors.Is(err, iface.ErrIfaceNotFound) {
		return
	}
	if os.WriteFile(proofFile+".blocked", []byte(f), 0600) != nil {
		os.Exit(1)
	}
}
