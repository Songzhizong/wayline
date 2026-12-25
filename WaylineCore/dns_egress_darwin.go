package main

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"os"
	"sync/atomic"
	"time"

	"golang.org/x/net/route"
	"golang.org/x/sys/unix"
)

// Only the signed single-target runtime grants a DNS exit. Its socket stays
// open for exactly one DNS child. Losing either process retires both.
func (rt *localRuntime) grantDNS(t *singleTarget) (*net.UnixListener, <-chan struct{}, error) {
	if rt.dnsLinks.version == "" {
		return nil, nil, unavailable
	}
	lost := make(chan struct{})
	var started atomic.Bool
	expected := rt.tunSession + rt.dnsLinks.version
	l, err := serveLink("egress", func(c *net.UnixConn) {
		buf := make([]byte, len(expected))
		if _, err := io.ReadFull(c, buf); err != nil || string(buf) != expected {
			return
		}
		if !t.guard.current() || !started.CompareAndSwap(false, true) {
			return
		}
		defer close(lost)
		if binary.Write(c, binary.BigEndian, uint32(t.exit.Index)) != nil {
			return
		}
		if c.SetDeadline(time.Time{}) != nil {
			return
		}
		var b [1]byte
		c.Read(b[:])
	})
	return l, lost, err
}

type dnsExit struct {
	index   int
	valid   func() bool
	retired atomic.Bool
}

func (e *dnsExit) current() bool {
	if e == nil {
		return true
	}
	// A brief loss between watchdog ticks must retire the grant too.
	if e.retired.Load() {
		return false
	}
	if e.index <= 0 || e.valid == nil || !e.valid() {
		e.retired.Store(true)
		return false
	}
	return !e.retired.Load()
}

// A changed unscoped IPv4 gateway is a new network even if macOS reuses
// the same device. The controlled /32 never changes that default.
func defaultGateway(index int) (netip.Addr, error) {
	rib, err := route.FetchRIB(unix.AF_INET, route.RIBTypeRoute, 0)
	if err != nil {
		return netip.Addr{}, err
	}
	messages, err := route.ParseRIB(route.RIBTypeRoute, rib)
	if err != nil {
		return netip.Addr{}, err
	}
	return physicalGateway(index, messages)
}

// More-specific capture routes must never become the original exit.
// Require the original unscoped default to remain unique and usable.
func physicalGateway(index int, messages []route.Message) (netip.Addr, error) {
	if index <= 0 {
		return netip.Addr{}, unavailable
	}
	var result netip.Addr
	for _, msg := range messages {
		r, ok := msg.(*route.RouteMessage)
		if !ok || len(r.Addrs) <= unix.RTAX_NETMASK || r.Flags&unix.RTF_IFSCOPE != 0 {
			continue
		}
		dst, ok := r.Addrs[unix.RTAX_DST].(*route.Inet4Addr)
		mask, hasMask := r.Addrs[unix.RTAX_NETMASK].(*route.Inet4Addr)
		if !ok || !hasMask || dst.IP != [4]byte{} || mask.IP != [4]byte{} {
			continue
		}
		gw, ok := r.Addrs[unix.RTAX_GATEWAY].(*route.Inet4Addr)
		if !ok || result.IsValid() || r.Index != index || r.Flags&(unix.RTF_UP|unix.RTF_GATEWAY) != unix.RTF_UP|unix.RTF_GATEWAY ||
			r.Flags&(unix.RTF_REJECT|unix.RTF_BLACKHOLE) != 0 {
			return netip.Addr{}, unavailable
		}
		result = netip.AddrFrom4(gw.IP)
	}
	if !result.IsGlobalUnicast() {
		return netip.Addr{}, unavailable
	}
	return result, nil
}

// An isolated resolver cannot rejoin a later grant or silently transition to
// standalone. No identity, address or interface is accepted from DNS settings.
func claimDNSExit(session, version string) (*dnsExit, error) {
	if !singleTargetID.MatchString(session) || version == "" || !currentDNSVersion(version) {
		return nil, unavailable
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	conn, err := openLink(ctx, "egress")
	if err != nil {
		return nil, err
	}
	ok := false
	defer func() {
		if !ok {
			conn.Close()
		}
	}()
	var index uint32
	if _, err = io.WriteString(conn, session+version); err != nil || binary.Read(conn, binary.BigEndian, &index) != nil || index == 0 || conn.SetDeadline(time.Time{}) != nil {
		return nil, unavailable
	}
	dev, err := net.InterfaceByIndex(int(index))
	if err != nil {
		return nil, err
	}
	network, err := readTUNNetwork(dev.Index)
	if err != nil || network.name != dev.Name {
		return nil, unavailable
	}
	raw, err := conn.(*net.UnixConn).SyscallConn()
	if err != nil {
		return nil, err
	}
	exit := &dnsExit{index: dev.Index, valid: func() bool {
		if !currentDNSVersion(version) {
			return false
		}
		live := false
		err := raw.Control(func(fd uintptr) {
			var b [1]byte
			_, _, e := unix.Recvfrom(int(fd), b[:], unix.MSG_PEEK|unix.MSG_DONTWAIT)
			live = e == unix.EAGAIN
		})
		if err != nil || !live {
			return false
		}
		return network.current()
	}}
	// Prove the real child binds the original exit, without writing a datagram.
	address := netip.AddrPortFrom(singleTargetIP, 1053).String()
	d, err := exit.dialer(address)
	if err != nil {
		return nil, err
	}
	probe, err := d.DialContext(ctx, "udp4", address)
	if err != nil {
		return nil, err
	}
	defer probe.Close()
	if !socketExit(probe, dev, netip.AddrPort{}) {
		return nil, unavailable
	}
	ok = true
	// This dedicated process owns every cache, idle transport and in-flight
	// operation for this grant. Never keep a warm pool after revocation.
	go func() {
		defer conn.Close()
		for exit.current() {
			time.Sleep(200 * time.Millisecond)
		}
		// On app death stdin is already closing. Let serveDNS unwind its
		// listeners and orphan cleanup before forcing process termination.
		if os.Getppid() <= 1 {
			time.Sleep(time.Second)
		}
		os.Exit(1)
	}()
	return exit, nil
}

func (e *dnsExit) dialer(address string) (*net.Dialer, error) {
	if e == nil {
		return new(net.Dialer), nil
	}
	peer, err := netip.ParseAddrPort(address)
	if err != nil || !peer.Addr().Is4() || !e.current() {
		return nil, unavailable
	}
	index := e.index
	if peer.Addr().IsLoopback() {
		lo, err := net.InterfaceByName("lo0")
		if err != nil {
			return nil, err
		}
		index = lo.Index
	} else if !peer.Addr().IsGlobalUnicast() {
		return nil, unavailable
	}
	return dnsInterfaceDialer(index, false), nil
}
