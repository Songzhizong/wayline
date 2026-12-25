package main

import (
	"bytes"
	C "github.com/metacubex/mihomo/constant"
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
	h.challenge.Store(&token)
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
