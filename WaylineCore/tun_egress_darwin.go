package main

import (
	"context"
	"net"
	"net/netip"
	"strings"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/sing/common"
	"github.com/miekg/dns"
	"golang.org/x/sys/unix"
)

var singleTargetIP = netip.MustParseAddr("192.0.2.12")

func validTUNExit(dev *net.Interface, own string) bool {
	if dev.Index <= 0 || dev.Name == "" || dev.Name == own || dev.Flags&net.FlagUp == 0 ||
		dev.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 || strings.HasPrefix(dev.Name, "utun") {
		return false
	}
	finder := dialer.DefaultInterfaceFinder.Load()
	return dialer.DefaultInterface.Load() == "" && finder != nil && finder.FindInterfaceName(singleTargetIP) == dev.Name
}

// Inspect only fresh diagnostic sockets. Never connect or write to a live
// flow's descriptor. UDP connect selects a source without transmitting data.
func socketExit(socket any, exit *net.Interface, peer netip.AddrPort) bool {
	udp, ok := common.Cast[*net.UDPConn](socket)
	if !ok {
		return false
	}
	raw, err := udp.SyscallConn()
	if err != nil {
		return false
	}
	var source net.IP
	err = raw.Control(func(fd uintptr) {
		n := int(fd)
		addr, err := unix.Getsockname(n)
		if err != nil {
			return
		}
		level, option := unix.IPPROTO_IP, unix.IP_BOUND_IF
		// Darwin DIRECT uses a dual-stack wildcard socket for IPv4 too.
		if _, ok := addr.(*unix.SockaddrInet6); ok {
			level, option = unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF
		}
		bound, err := unix.GetsockoptInt(n, level, option)
		if err != nil || bound != exit.Index {
			return
		}
		if peer.IsValid() {
			var remote unix.Sockaddr = &unix.SockaddrInet4{Port: int(peer.Port()), Addr: peer.Addr().As4()}
			if level == unix.IPPROTO_IPV6 {
				remote = &unix.SockaddrInet6{Port: int(peer.Port()), Addr: peer.Addr().As16()}
			}
			if unix.Connect(n, remote) != nil {
				return
			}
			addr, err = unix.Getsockname(n)
			if err != nil {
				return
			}
		}
		switch a := addr.(type) {
		case *unix.SockaddrInet4:
			source = a.Addr[:]
		case *unix.SockaddrInet6:
			source = a.Addr[:]
		}
	})
	return err == nil && sourceOn(source, exit)
}

func sourceOn(src net.IP, dev *net.Interface) bool {
	if src.To4() == nil || src.IsUnspecified() {
		return false
	}
	addresses, err := dev.Addrs()
	if err != nil {
		return false
	}
	for _, addr := range addresses {
		if ip, ok := addr.(*net.IPNet); ok && ip.IP.Equal(src) {
			return true
		}
	}
	return false
}

// The unbound control follows ordinary routing. Only WLT9 leaves the
// target on the original interface. Binding checks below apply to all grants.
func ordinarySource(src net.IP, exit *net.Interface, scoped bool) bool {
	if scoped {
		return !src.Equal(net.ParseIP("198.18.0.1")) && sourceOn(src, exit)
	}
	return src.Equal(net.ParseIP("198.18.0.1"))
}

// The two DNS paths use different dialers:
// Mihomo's interface finder is process-local, not inherited by Wayline DNS.
func (rt *localRuntime) verifyTUNExit(exit *net.Interface, scoped bool) bool {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	direct := rt.active.Proxies["DIRECT"]
	if direct == nil || direct.Type() != C.Direct {
		return false
	}
	packet, err := direct.ListenPacketContext(ctx, &C.Metadata{NetWork: C.UDP, Type: C.TUN, DstIP: singleTargetIP, DstPort: 7443})
	if err != nil {
		return false
	}
	defer packet.Close()
	if !socketExit(packet, exit, netip.AddrPortFrom(singleTargetIP, 7443)) {
		return false
	}

	// Port 53 can be intercepted locally even before the first datagram.
	// Use a synthetic upstream port for a comparable socket-option check.
	upstream := netip.AddrPortFrom(singleTargetIP, 1053).String()
	native, err := tunnel.NewDNSDialer(nil, nil, "").DialContext(ctx, "udp", upstream)
	if err != nil {
		return false
	}
	defer native.Close()
	if !socketExit(native, exit, netip.AddrPort{}) {
		return false
	}

	// UDP connect selects a source without sending a DNS request.
	client := dns.Client{Net: "udp"}
	plain, err := client.DialContext(ctx, upstream)
	if err != nil {
		return false
	}
	defer plain.Close()
	if !ordinarySource(plain.LocalAddr().(*net.UDPAddr).IP, exit, scoped) {
		return false
	}
	client.Dialer = dnsInterfaceDialer(exit.Index, false)
	bound, err := client.DialContext(ctx, upstream)
	if err != nil {
		return false
	}
	defer bound.Close()
	return socketExit(bound.Conn, exit, netip.AddrPort{})
}
