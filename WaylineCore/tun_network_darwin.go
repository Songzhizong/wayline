package main

import (
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync/atomic"

	"github.com/metacubex/mihomo/component/dialer"
)

// Private to one single-target session. A device may retain its name and
// index across network changes, including a DHCP reconfiguration.
type tunNetwork struct {
	index     int
	name      string
	gateway   netip.Addr
	addresses []netip.Prefix
}

func readTUNNetwork(index int) (tunNetwork, error) {
	dev, err := net.InterfaceByIndex(index)
	if err != nil || dev.Flags&net.FlagUp == 0 || dev.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 ||
		strings.HasPrefix(dev.Name, "utun") {
		return tunNetwork{}, unavailable
	}
	gateway, err := defaultGateway(index)
	if err != nil {
		return tunNetwork{}, err
	}
	addrs, err := dev.Addrs()
	if err != nil {
		return tunNetwork{}, err
	}
	n := tunNetwork{index: dev.Index, name: dev.Name, gateway: gateway}
	for _, addr := range addrs {
		if ip, ok := addr.(*net.IPNet); ok && ip.IP.To4() != nil && ip.IP.IsGlobalUnicast() {
			bits, size := ip.Mask.Size()
			if size != 32 {
				return tunNetwork{}, unavailable
			}
			a, _ := netip.AddrFromSlice(ip.IP.To4())
			n.addresses = append(n.addresses, netip.PrefixFrom(a, bits))
		}
	}
	if len(n.addresses) == 0 {
		return tunNetwork{}, unavailable
	}
	slices.SortFunc(n.addresses, netip.Prefix.Compare)
	return n, nil
}

func (n tunNetwork) matches(now tunNetwork) bool {
	return n.index == now.index && n.name == now.name && n.gateway == now.gateway &&
		len(n.addresses) > 0 && slices.Equal(n.addresses, now.addresses)
}

func (n tunNetwork) current() bool {
	now, err := readTUNNetwork(n.index)
	return err == nil && n.matches(now)
}

// Native detection can switch to another valid interface. A single-target
// grant cannot follow it. Never return an empty name (unbound dial).
type tunExitGuard struct {
	network tunNetwork
	native  dialer.InterfaceFinder
	retired atomic.Bool
}

func guardTUNExit(dev *net.Interface) *tunExitGuard {
	n, err := readTUNNetwork(dev.Index)
	if err != nil || n.name != dev.Name {
		return nil
	}
	g := &tunExitGuard{network: n, native: dialer.DefaultInterfaceFinder.Load()}
	if g.native == nil || !dialer.DefaultInterfaceFinder.CompareAndSwap(g.native, g) {
		return nil
	}
	return g
}

func (g *tunExitGuard) current() bool {
	if g.retired.Load() {
		return false
	}
	if dialer.DefaultInterfaceFinder.Load() != g || dialer.DefaultInterface.Load() != "" ||
		g.native.FindInterfaceName(singleTargetIP) != g.network.name || !g.network.current() {
		g.retired.Store(true)
		return false
	}
	return !g.retired.Load()
}

func (g *tunExitGuard) FindInterfaceName(dst netip.Addr) string {
	if g.current() {
		name := g.native.FindInterfaceName(dst)
		if (dst.IsLoopback() || name == g.network.name) && !g.retired.Load() {
			return name
		}
	}
	g.retired.Store(true)
	return "<invalid>"
}
