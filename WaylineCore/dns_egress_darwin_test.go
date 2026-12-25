package main

import (
	"net"
	"sync/atomic"
	"testing"

	"github.com/miekg/dns"
	"golang.org/x/net/route"
	"golang.org/x/sys/unix"
)

func TestDNSExitRetirement(t *testing.T) {
	for _, protocol := range []string{"DoH", "DoT", "DoQ"} {
		t.Run(protocol, func(t *testing.T) {
			dnsTestDirectory(t)
			var requests atomic.Int32
			s := gatedDNSServer(t, protocol, func() {}, func(q *dns.Msg) *dns.Msg {
				requests.Add(1)
				return fixedDNS(q, []string{loopback}, 60)
			})
			var lost atomic.Bool
			exit := &dnsExit{index: 1, valid: func() bool { return !lost.Load() }}
			c := dnsConfig{egress: exit, Direct: s.ID, Servers: []dnsServer{s}, Cache: true, Capacity: 4, pool: new(dohPool)}
			defer c.pool.close()
			e := newDNS()
			e.install(&c)
			q := new(dns.Msg).SetQuestion("node.example.org.", dns.TypeA)
			if len(answerIPs(e.answer(q, "direct"))) != 1 || len(e.cache) != 1 {
				t.Fatal("missing warm cache")
			}
			lost.Store(true)
			if e.answer(q, "direct").Rcode != dns.RcodeServerFailure {
				t.Fatal("retired cache hit")
			}
			lost.Store(false)
			if _, err := c.exchange(t.Context(), q, s, nil); err == nil || requests.Load() != 1 || exit.current() {
				t.Fatal("retired exit reused")
			}
		})
	}
}

func TestDNSExitGuards(t *testing.T) {
	dnsTestDirectory(t)
	t.Setenv("WAYLINE_TUN_SESSION", "active")
	l := linkedResolver{role: "node"}
	if !l.Invalid() {
		t.Fatal("missing node link enables system fallback")
	}
	if _, err := l.LookupIPv4(t.Context(), "node.example.org"); err == nil {
		t.Fatal("unexpected resolution")
	}
	exit := &dnsExit{index: 1, valid: func() bool { return true }}
	for _, addr := range []string{"node.example.org:53", "[2001:db8::1]:53", "0.0.0.0:53", "224.0.0.1:53"} {
		if _, err := exit.dialer(addr); err == nil {
			t.Fatal("admitted unsupported address")
		}
	}
	// An invalid binding must abort the socket before any packet is written.
	bad := &dnsExit{index: 1 << 30, valid: func() bool { return true }}
	d, err := bad.dialer("192.0.2.12:53")
	if err != nil || d.Control == nil {
		t.Fatal("missing socket control")
	}
	lc := net.ListenConfig{Control: d.Control}
	if pc, err := lc.ListenPacket(t.Context(), "udp4", ":0"); err == nil {
		pc.Close()
		t.Fatal("fell back to unbound socket")
	}
}

func TestDNSExitLostDuringHandshake(t *testing.T) {
	for _, protocol := range []string{"DoH", "DoT", "DoQ"} {
		t.Run(protocol, func(t *testing.T) {
			var lost atomic.Bool
			s := gatedDNSServer(t, protocol, func() { lost.Store(true) }, func(q *dns.Msg) *dns.Msg {
				t.Error("query transmitted after loss")
				return fixedDNS(q, []string{loopback}, 60)
			})
			c := dnsConfig{egress: &dnsExit{index: 1, valid: func() bool { return !lost.Load() }}}
			q := new(dns.Msg).SetQuestion("node.example.org.", dns.TypeA)
			if _, err := c.exchange(t.Context(), q, s, nil); err == nil || !lost.Load() {
				t.Fatal("expected handshake followed by refusal")
			}
		})
	}
}

func TestPhysicalGatewayDuringSplitCapture(t *testing.T) {
	row := func(index, flags int, first, mask byte) *route.RouteMessage {
		a := make([]route.Addr, unix.RTAX_MAX)
		a[unix.RTAX_DST] = &route.Inet4Addr{IP: [4]byte{first}}
		a[unix.RTAX_NETMASK] = &route.Inet4Addr{IP: [4]byte{mask}}
		a[unix.RTAX_GATEWAY] = &route.Inet4Addr{IP: [4]byte{192, 0, 2, 1}}
		return &route.RouteMessage{Index: index, Flags: flags, Addrs: a}
	}
	flags := unix.RTF_UP | unix.RTF_GATEWAY
	original := row(3, flags, 0, 0)
	split := []route.Message{row(7, unix.RTF_UP, 0, 128), row(7, unix.RTF_UP, 128, 128), row(3, flags|unix.RTF_IFSCOPE, 0, 0)}
	if g, err := physicalGateway(3, append(split, original)); err != nil || g.String() != "192.0.2.1" {
		t.Fatal("lost original gateway")
	}
	for _, bad := range [][]route.Message{split, {original, original}, {original, row(7, flags, 0, 0)}, {row(7, flags, 0, 0)}, {row(3, flags|unix.RTF_BLACKHOLE, 0, 0)}, {row(3, flags|unix.RTF_REJECT, 0, 0)}} {
		if _, err := physicalGateway(3, bad); err == nil {
			t.Fatal("untrusted default accepted")
		}
	}
}
