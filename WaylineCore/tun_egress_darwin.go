package main

import (
	"context"
	"errors"
	"fmt"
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

// Only fixed codes, address family and a Darwin errno may cross process
// boundaries. Never serialize a Go error, address, device name or index.
type tunIssue string

func (e tunIssue) Error() string { return string(e) }

func issue(stage, reason string, family int, err error) tunIssue {
	var number unix.Errno
	if errors.Is(err, context.DeadlineExceeded) {
		number = unix.ETIMEDOUT
	} else if !errors.As(err, &number) || number > 255 {
		number = 0
	}
	return tunIssue(fmt.Sprintf("%s:%s:%d:%d", stage, reason, family, number))
}

func dialFailure(stage string, err error) tunIssue {
	if guard, ok := dialer.DefaultInterfaceFinder.Load().(*tunExitGuard); ok && guard.retired.Load() {
		return issue(stage, "guardRetired", 0, err)
	}
	return issue(stage, "openUDP", 0, err)
}

// Inspect only fresh diagnostic sockets. Never connect or write to a live
// flow's descriptor. UDP connect selects a source without transmitting data.
func socketExit(stage string, socket any, exit *net.Interface, peer netip.AddrPort) tunIssue {
	udp, ok := common.Cast[*net.UDPConn](socket)
	if !ok {
		return issue(stage, "unwrap", 0, nil)
	}
	raw, err := udp.SyscallConn()
	if err != nil {
		return issue(stage, "descriptor", 0, err)
	}
	var source net.IP
	var failure tunIssue
	family := 4
	err = raw.Control(func(fd uintptr) {
		n := int(fd)
		addr, err := unix.Getsockname(n)
		if err != nil {
			failure = issue(stage, "localAddress", 0, err)
			return
		}
		level, option := unix.IPPROTO_IP, unix.IP_BOUND_IF
		// Darwin DIRECT uses a dual-stack wildcard socket for IPv4 too.
		if _, ok := addr.(*unix.SockaddrInet6); ok {
			family = 6
			level, option = unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF
		}
		bound, err := unix.GetsockoptInt(n, level, option)
		if err != nil {
			failure = issue(stage, "bindingRead", family, err)
			return
		}
		if bound != exit.Index {
			reason := "otherInterface"
			if bound == 0 {
				reason = "unbound"
			}
			failure = issue(stage, reason, family, nil)
			return
		}
		if peer.IsValid() {
			var remote unix.Sockaddr = &unix.SockaddrInet4{Port: int(peer.Port()), Addr: peer.Addr().As4()}
			if level == unix.IPPROTO_IPV6 {
				remote = &unix.SockaddrInet6{Port: int(peer.Port()), Addr: peer.Addr().As16()}
			}
			if err := unix.Connect(n, remote); err != nil {
				failure = issue(stage, "selectSource", family, err)
				return
			}
			addr, err = unix.Getsockname(n)
			if err != nil {
				failure = issue(stage, "selectedAddress", family, err)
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
	if err != nil {
		return issue(stage, "descriptor", family, err)
	}
	if failure != "" {
		return failure
	}
	return sourceFailure(stage, family, source, exit)
}

func sourceFailure(stage string, family int, src net.IP, dev *net.Interface) tunIssue {
	if src.To4() == nil || src.IsUnspecified() {
		return issue(stage, "noIPv4", family, nil)
	}
	addresses, err := dev.Addrs()
	if err != nil {
		return issue(stage, "exitAddresses", family, err)
	}
	for _, addr := range addresses {
		if ip, ok := addr.(*net.IPNet); ok && ip.IP.Equal(src) {
			return ""
		}
	}
	if src.Equal(net.ParseIP("198.18.0.1")) {
		return issue(stage, "tunnelSource", family, nil)
	}
	return issue(stage, "otherSource", family, nil)
}

// The unbound control follows ordinary routing. Only WLT9 leaves the
// target on the original interface. Binding checks below apply to all grants.
func ordinarySource(src net.IP, exit *net.Interface, scoped bool) bool {
	if scoped {
		return !src.Equal(net.ParseIP("198.18.0.1")) && sourceFailure("source", 4, src, exit) == ""
	}
	return src.Equal(net.ParseIP("198.18.0.1"))
}

// The two DNS paths use different dialers:
// Mihomo's interface finder is process-local, not inherited by Wayline DNS.
func (rt *localRuntime) verifyTUNExit(exit *net.Interface, scoped bool) string {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	direct := rt.active.Proxies["DIRECT"]
	if direct == nil {
		return string(issue("direct", "missingDirect", 0, nil))
	}
	if direct.Type() != C.Direct {
		return string(issue("direct", "wrongDirect", 0, nil))
	}
	packet, err := direct.ListenPacketContext(ctx, &C.Metadata{NetWork: C.UDP, Type: C.TUN, DstIP: singleTargetIP, DstPort: 7443})
	if err != nil {
		return string(dialFailure("direct", err))
	}
	defer packet.Close()
	if failure := socketExit("direct", packet, exit, netip.AddrPortFrom(singleTargetIP, 7443)); failure != "" {
		return string(failure)
	}

	// Port 53 can be intercepted locally even before the first datagram.
	// Use a synthetic upstream port for a comparable socket-option check.
	upstream := netip.AddrPortFrom(singleTargetIP, 1053).String()
	native, err := tunnel.NewDNSDialer(nil, nil, "").DialContext(ctx, "udp", upstream)
	if err != nil {
		return string(dialFailure("nativeDNS", err))
	}
	defer native.Close()
	if failure := socketExit("nativeDNS", native, exit, netip.AddrPort{}); failure != "" {
		return string(failure)
	}

	// UDP connect selects a source without sending a DNS request.
	client := dns.Client{Net: "udp"}
	plain, err := client.DialContext(ctx, upstream)
	if err != nil {
		return string(issue("source", "openUDP", 0, err))
	}
	defer plain.Close()
	if !ordinarySource(plain.LocalAddr().(*net.UDPAddr).IP, exit, scoped) {
		if scoped {
			return string(issue("source", "otherSource", 4, nil))
		}
		return string(issue("source", "bypass", 4, nil))
	}
	client.Dialer = dnsInterfaceDialer(exit.Index, false)
	bound, err := client.DialContext(ctx, upstream)
	if err != nil {
		return string(dialFailure("boundDNS", err))
	}
	defer bound.Close()
	if failure := socketExit("boundDNS", bound.Conn, exit, netip.AddrPort{}); failure != "" {
		return string(failure)
	}
	return ""
}
