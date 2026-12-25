package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/component/dialer"
	C "github.com/metacubex/mihomo/constant"
	"golang.org/x/sys/unix"
	"net"
	"net/netip"
	"testing"
)

type healthPacket struct {
	testPacket
	data, reply []byte
	dropped     int
	peer        string
}

func (p *healthPacket) Data() []byte { return p.data }
func (p *healthPacket) Drop()        { p.dropped++ }
func (p *healthPacket) WriteBack(b []byte, a net.Addr) (int, error) {
	p.reply = bytes.Clone(b)
	p.peer = a.String()
	return len(b), nil
}

type healthForward struct {
	nativeTunnel
	forwarded int
}

func (f *healthForward) HandleUDPPacket(C.UDPPacket, *C.Metadata) { f.forwarded++ }

func TestTUNHealthOnlyAnswersCurrentPrivateDatagram(t *testing.T) {
	inner := new(healthForward)
	h := &tunHealth{nativeTunnel: inner, source: netip.MustParseAddrPort("198.18.0.1:58001")}
	token := [16]byte{1, 2, 3}
	sample := C.Metadata{Type: C.TUN, NetWork: C.UDP, SrcIP: h.source.Addr(), SrcPort: h.source.Port(), DstIP: healthDestination.Addr(), DstPort: healthDestination.Port()}
	run := func(m C.Metadata, b []byte, forward, reply bool) {
		t.Helper()
		inner.forwarded = 0
		p := &healthPacket{data: b}
		h.HandleUDPPacket(p, &m)
		if forward {
			if inner.forwarded != 1 || p.dropped != 0 || p.reply != nil {
				t.Fatal("ordinary packet intercepted")
			}
		} else if inner.forwarded != 0 || p.dropped != 1 || (p.reply != nil) != reply || (reply && (p.peer != healthDestination.String() || !bytes.Equal(p.reply, token[:]))) {
			t.Fatal("incorrect challenge handling")
		}
	}
	run(sample, token[:], false, false)
	h.challenge.Store(&healthChallenge{token: token})
	run(sample, token[:], false, true)
	run(sample, token[1:], false, false)
	run(sample, make([]byte, 16), false, false)
	for _, edit := range []func(*C.Metadata){
		func(m *C.Metadata) { m.SrcPort++ }, func(m *C.Metadata) { m.DstPort++ },
		func(m *C.Metadata) { m.SrcIP = singleTargetIP }, func(m *C.Metadata) { m.DstIP = singleTargetIP },
		func(m *C.Metadata) { m.Type = C.SOCKS5 },
	} {
		m := sample
		edit(&m)
		run(m, token[:], true, false)
	}
}

func TestOrdinarySourceDistinguishesScopedGrant(t *testing.T) {
	// Use loopback as an isolated stand-in for the original interface.
	exit, err := net.InterfaceByName("lo0")
	if err != nil {
		t.Fatal(err)
	}
	tun := net.ParseIP("198.18.0.1")
	if !ordinarySource(tun, exit, false) || ordinarySource(tun, exit, true) ||
		ordinarySource(net.IPv4(127, 0, 0, 1), exit, false) ||
		!ordinarySource(net.IPv4(127, 0, 0, 1), exit, true) ||
		ordinarySource(net.IPv4zero, exit, true) {
		t.Fatal("unexpected unbound control path")
	}
}

func TestTUNProbeSocketDiagnostics(t *testing.T) {
	dev, err := net.InterfaceByName("lo0")
	if err != nil {
		t.Fatal(err)
	}
	// Use the real DIRECT adapter, with a loopback-only interface finder.
	// No packet is sent. UDP connect below only selects a loopback source.
	defer dialer.DefaultInterfaceFinder.Store(dialer.DefaultInterfaceFinder.Swap(testExit(dev.Name)))
	direct := adapter.NewProxy(outbound.NewDirect())
	pc, err := direct.ListenPacketContext(t.Context(), &C.Metadata{NetWork: C.UDP, Type: C.TUN, DstIP: singleTargetIP, DstPort: 7443})
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Close()
	if failure := socketExit("direct", pc, dev, netip.MustParseAddrPort("127.0.0.1:7443")); failure != "" {
		t.Fatal(failure)
	}
	udp, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer udp.Close()
	if got := socketExit("nativeDNS", udp, dev, netip.AddrPort{}); got != "nativeDNS:unbound:4:0" {
		t.Fatal(got)
	}
	d := dnsInterfaceDialer(dev.Index, false)
	conn, err := d.DialContext(t.Context(), "udp4", "127.0.0.1:1053")
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if got := socketExit("dnsStart", conn, dev, netip.AddrPort{}); got != "" {
		t.Fatal(got)
	}
	if got := socketExit("boundDNS", conn, &net.Interface{Index: dev.Index + 1}, netip.AddrPort{}); got != "boundDNS:otherInterface:4:0" {
		t.Fatal(got)
	}
	if got := sourceFailure("direct", 6, net.ParseIP("198.18.0.1"), dev); got != "direct:tunnelSource:6:0" {
		t.Fatal(got)
	}
	if got := sourceFailure("nativeDNS", 4, net.IPv4zero, dev); got != "nativeDNS:noIPv4:4:0" {
		t.Fatal(got)
	}
}

func TestTUNProbeRedaction(t *testing.T) {
	failure := issue("dnsStart", "openUDP", 4, fmt.Errorf("login.example.org: %w", unix.EACCES))
	var buf bytes.Buffer
	reportDNSFailure(json.NewEncoder(&buf), failure)
	var result struct {
		OK         bool
		TUNFailure string
	}
	if json.Unmarshal(buf.Bytes(), &result) != nil || result.OK || result.TUNFailure != "dnsStart:openUDP:4:13" ||
		bytes.Contains(buf.Bytes(), []byte("example.org")) {
		t.Fatal("invalid DNS diagnostic")
	}
	if _, failure := claimDNSExit("invalid", ""); failure != "dnsStart:version:0:0" {
		t.Fatal(failure)
	}
}

func TestTUNHealthReplyDiagnostics(t *testing.T) {
	var c healthChallenge
	timeout := func() tunIssue { return c.verify(nil, netip.AddrPort{}, unix.ETIMEDOUT) }
	if timeout() != "health:noChallenge:4:60" {
		t.Fatal("missing challenge")
	}
	failed := issue("health", "writeBack", 4, nil)
	c.reply.Store(&failed)
	if timeout() != failed {
		t.Fatal("write back")
	}
	c.reply.Store(new(tunIssue))
	if timeout() != "health:noReturn:4:60" {
		t.Fatal("missing return")
	}
	if c.verify(c.token[:], netip.AddrPort{}, nil) != "health:peer:4:0" ||
		c.verify(c.token[1:], healthDestination, nil) != "health:challenge:4:0" ||
		c.verify(c.token[:], healthDestination, nil) != "" {
		t.Fatal("unexpected probe result")
	}
}
