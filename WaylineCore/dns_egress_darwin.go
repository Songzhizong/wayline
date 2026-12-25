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

// Historical, process-scoped FD experiments.
func (rt *localRuntime) grantDNS(t *singleTarget) (*net.UnixListener, <-chan struct{}, error) {
	return serveDNSExit(context.Background(), rt.tunSession, rt.dnsLinks.version, nil, func() int {
		if !t.guard.current() {
			return 0
		}
		return t.exit.Index
	})
}

// The peer authenticates once with the session and the opening graph. Its
// fixed physical exit lasts only while this connection and grant are live.
func serveDNSExit(ctx context.Context, session, version string, ready chan<- struct{}, index func() int) (*net.UnixListener, <-chan struct{}, error) {
	if version == "" {
		return nil, nil, unavailable
	}
	lost := make(chan struct{})
	var started atomic.Bool
	expected := session + version
	l, err := serveLink("egress", func(c *net.UnixConn) {
		buf := make([]byte, len(expected))
		if _, err := io.ReadFull(c, buf); err != nil || string(buf) != expected {
			return
		}
		exit := index()
		if exit <= 0 || ctx.Err() != nil || !started.CompareAndSwap(false, true) {
			return
		}
		defer close(lost)
		stop := context.AfterFunc(ctx, func() { c.Close() })
		defer stop()
		if binary.Write(c, binary.BigEndian, uint32(exit)) != nil {
			return
		}
		if c.SetDeadline(time.Time{}) != nil {
			return
		}
		var b [1]byte
		// The authenticated worker signals once after publishing dns-ready.
		// EOF before or after that signal revokes this same grant.
		if _, err := io.ReadFull(c, b[:]); err != nil || b[0] != 1 {
			return
		}
		if ready != nil {
			close(ready)
		}
		c.Read(b[:])
	})
	if err == nil && ctx.Done() != nil {
		// A timed-out controller request may never start its DNS worker.
		timer := time.AfterFunc(15*time.Second, func() {
			if started.CompareAndSwap(false, true) {
				close(lost)
			}
		})
		context.AfterFunc(ctx, func() { timer.Stop() })
	}
	return l, lost, err
}

type dnsExit struct {
	notifyReady func() error
	index       int
	valid       func() bool
	retired     atomic.Bool
}

// Every installed DNS policy holds its own view of the session. A graph
// change revokes old pools, cache hits and delayed replies without detaching
// the listener or requiring another claim from the DNS process.
func (e *dnsExit) forVersion(version string) *dnsExit {
	return &dnsExit{index: e.index, valid: func() bool {
		return version != "" && currentDNSVersion(version) && e.current()
	}}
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
func claimDNSExit(session, version string) (*dnsExit, tunIssue) {
	if !singleTargetID.MatchString(session) || version == "" || !currentDNSVersion(version) {
		return nil, issue("dnsStart", "version", 0, nil)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	conn, err := openLink(ctx, "egress")
	if err != nil {
		return nil, issue("dnsStart", "channel", 0, err)
	}
	ok := false
	defer func() {
		if !ok {
			conn.Close()
		}
	}()
	var index uint32
	if _, err = io.WriteString(conn, session+version); err != nil || binary.Read(conn, binary.BigEndian, &index) != nil || index == 0 || conn.SetDeadline(time.Time{}) != nil {
		return nil, issue("dnsStart", "grant", 0, nil)
	}
	dev, err := net.InterfaceByIndex(int(index))
	if err != nil {
		return nil, issue("dnsStart", "device", 0, err)
	}
	network, err := readTUNNetwork(dev.Index)
	if err != nil || network.name != dev.Name {
		return nil, issue("dnsStart", "network", 0, err)
	}
	raw, err := conn.(*net.UnixConn).SyscallConn()
	if err != nil {
		return nil, issue("dnsStart", "channel", 0, err)
	}
	exit := &dnsExit{index: dev.Index, notifyReady: func() error {
		_, err := conn.Write([]byte{1})
		return err
	}, valid: func() bool {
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
	// Real direct sockets bind via dnsInterfaceDialer before any traffic.
	// A synthetic UDP connect is not evidence of their source selection.
	if !exit.forVersion(version).current() {
		return nil, issue("dnsStart", "revoked", 0, err)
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
	return exit, ""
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
