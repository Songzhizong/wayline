package main

import (
	"bytes"
	"crypto/rand"
	"net"
	"net/netip"
	"sync/atomic"
	"time"

	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"golang.org/x/sys/unix"
)

// sing_tun requires both interfaces. Forward all ordinary traffic to the
// original Mihomo tunnel, including all TCP connections.
type nativeTunnel interface {
	C.Tunnel
	P.Tunnel
}

// One private socket per dual grant. Its datagrams must cross the actual
// utun and sing-tun in both directions, without invoking a node or resolver.
type tunHealth struct {
	nativeTunnel
	socket    *net.UDPConn
	source    netip.AddrPort
	challenge atomic.Pointer[[16]byte]
	udp       *tunUDPScope
}

// A mounted grant has a fixed graph. Its packet callbacks must not take
// rt.gate: mount and teardown hold that lock while operating the stack.
type tunUDPScope struct {
	id      string
	epoch   uint64
	retired atomic.Bool
}

type tunPacket struct {
	C.UDPPacket
	addr  scopedAddr
	scope *tunUDPScope
}

func (p tunPacket) LocalAddr() net.Addr { return p.addr }

func (p tunPacket) WriteBack(data []byte, addr net.Addr) (int, error) {
	if p.scope.retired.Load() {
		return 0, net.ErrClosed
	}
	return p.UDPPacket.WriteBack(data, addr)
}

var healthDestination = netip.MustParseAddrPort("198.51.100.12:7444")

func openHealth(native C.Tunnel, name string) (*tunHealth, error) {
	inner, ok := native.(nativeTunnel)
	dev, err := net.InterfaceByName(name)
	if !ok || err != nil || dev.Index <= 0 {
		return nil, unavailable
	}
	sock, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(198, 18, 0, 1)})
	if err != nil {
		return nil, err
	}
	raw, err := sock.SyscallConn()
	bound := false
	if err != nil || raw.Control(func(fd uintptr) {
		if unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF, dev.Index) != nil {
			return
		}
		n, err := unix.GetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF)
		bound = err == nil && n == dev.Index
	}) != nil || !bound {
		sock.Close()
		return nil, unavailable
	}
	return &tunHealth{nativeTunnel: inner, socket: sock, source: sock.LocalAddr().(*net.UDPAddr).AddrPort()}, nil
}

func (h *tunHealth) HandleUDPPacket(p C.UDPPacket, m *C.Metadata) {
	if m.Type != C.TUN || m.SourceAddrPort() != h.source || m.DstIP.Unmap() != healthDestination.Addr() || m.DstPort != healthDestination.Port() {
		if scope := h.udp; scope != nil && m.Type == C.TUN {
			if scope.retired.Load() {
				p.Drop()
				return
			}
			addr := packetAddr(p, m, scope.epoch)
			addr.key = scope.id + "/" + addr.key
			p = tunPacket{p, addr, scope}
		}
		h.nativeTunnel.HandleUDPPacket(p, m)
		return
	}
	defer p.Drop()
	expected := h.challenge.Load()
	if expected != nil && bytes.Equal(p.Data(), expected[:]) {
		_, _ = p.WriteBack(expected[:], net.UDPAddrFromAddrPort(healthDestination))
	}
}

func (h *tunHealth) check() bool {
	var token [16]byte
	if _, err := rand.Read(token[:]); err != nil {
		return false
	}
	h.challenge.Store(&token)
	defer h.challenge.Store(nil)
	if h.socket.SetDeadline(time.Now().Add(time.Second)) != nil {
		return false
	}
	if _, err := h.socket.WriteToUDPAddrPort(token[:], healthDestination); err != nil {
		return false
	}
	var answer [17]byte
	n, peer, err := h.socket.ReadFromUDPAddrPort(answer[:])
	return err == nil && peer == healthDestination && bytes.Equal(answer[:n], token[:])
}
