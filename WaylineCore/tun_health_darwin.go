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
	challenge atomic.Pointer[healthChallenge]
}

// A native listener starts before its device can be inspected. Publish the
// private probe after binding it, and admit traffic only on a live graph.
// Callbacks must not take rt.gate: mount, graph swaps and teardown hold it.
type tunIngress struct {
	nativeTunnel
	probe atomic.Pointer[tunHealth]
	graph atomic.Pointer[tunGraph]
}

type tunGraph struct {
	id      string
	epoch   uint64
	retired atomic.Bool
}

func (h *tunIngress) retire() {
	if s := h.graph.Swap(nil); s != nil {
		s.retired.Store(true)
	}
}

func (h *tunIngress) HandleTCPConn(c net.Conn, m *C.Metadata) {
	if h.graph.Load() == nil {
		c.Close()
		return
	}
	h.nativeTunnel.HandleTCPConn(c, m)
}

func (h *tunIngress) HandleUDPPacket(p C.UDPPacket, m *C.Metadata) {
	if probe := h.probe.Load(); probe != nil && probe.answer(p, m) {
		return
	}
	scope := h.graph.Load()
	if scope == nil || scope.retired.Load() {
		p.Drop()
		return
	}
	addr := packetAddr(p, m, scope.epoch)
	addr.key = scope.id + "/" + addr.key
	h.nativeTunnel.HandleUDPPacket(tunPacket{p, addr, scope}, m)
}

type tunPacket struct {
	C.UDPPacket
	addr  scopedAddr
	scope *tunGraph
}

func (p tunPacket) LocalAddr() net.Addr { return p.addr }

func (p tunPacket) WriteBack(data []byte, addr net.Addr) (int, error) {
	if p.scope.retired.Load() {
		return 0, net.ErrClosed
	}
	return p.UDPPacket.WriteBack(data, addr)
}

var healthDestination = netip.MustParseAddrPort("198.51.100.12:7444")

type healthChallenge struct {
	token [16]byte
	// Observe the return path without changing whether the probe succeeds.
	reply atomic.Pointer[tunIssue]
}

func openHealth(native C.Tunnel, name string) (*tunHealth, tunIssue) {
	inner, ok := native.(nativeTunnel)
	dev, err := net.InterfaceByName(name)
	if !ok {
		return nil, issue("healthOpen", "handler", 4, nil)
	}
	if err != nil || dev.Index <= 0 {
		return nil, issue("healthOpen", "device", 4, err)
	}
	sock, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(198, 18, 0, 1)})
	if err != nil {
		return nil, issue("healthOpen", "listen", 4, err)
	}
	raw, err := sock.SyscallConn()
	failure := issue("healthOpen", "descriptor", 4, nil)
	if err == nil {
		err = raw.Control(func(fd uintptr) {
			if err := unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF, dev.Index); err != nil {
				failure = issue("healthOpen", "bind", 4, err)
				return
			}
			n, err := unix.GetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF)
			if err != nil {
				failure = issue("healthOpen", "bindingRead", 4, err)
			} else if n != dev.Index {
				failure = issue("healthOpen", "wrongTunnel", 4, nil)
			} else {
				failure = ""
			}
		})
	}
	if err != nil {
		failure = issue("healthOpen", "descriptor", 4, err)
	}
	if failure != "" {
		sock.Close()
		return nil, failure
	}
	return &tunHealth{nativeTunnel: inner, socket: sock, source: sock.LocalAddr().(*net.UDPAddr).AddrPort()}, ""
}

func (h *tunHealth) HandleUDPPacket(p C.UDPPacket, m *C.Metadata) {
	if !h.answer(p, m) {
		h.nativeTunnel.HandleUDPPacket(p, m)
	}
}

func (h *tunHealth) answer(p C.UDPPacket, m *C.Metadata) bool {
	if m.Type != C.TUN || m.SourceAddrPort() != h.source || m.DstIP.Unmap() != healthDestination.Addr() || m.DstPort != healthDestination.Port() {
		return false
	}
	defer p.Drop()
	expected := h.challenge.Load()
	if expected != nil && bytes.Equal(p.Data(), expected.token[:]) {
		n, err := p.WriteBack(expected.token[:], net.UDPAddrFromAddrPort(healthDestination))
		var failure tunIssue
		if err != nil || n != len(expected.token) {
			failure = issue("health", "writeBack", 4, err)
		}
		expected.reply.Store(&failure)
	}
	return true
}

func (c *healthChallenge) verify(answer []byte, peer netip.AddrPort, err error) tunIssue {
	if err != nil {
		reply := c.reply.Load()
		if reply == nil {
			return issue("health", "noChallenge", 4, err)
		}
		if *reply != "" {
			return *reply
		}
		return issue("health", "noReturn", 4, err)
	}
	if peer != healthDestination {
		return issue("health", "peer", 4, nil)
	}
	if !bytes.Equal(answer, c.token[:]) {
		return issue("health", "challenge", 4, nil)
	}
	return ""
}

func (h *tunHealth) check() tunIssue {
	var probe healthChallenge
	if _, err := rand.Read(probe.token[:]); err != nil {
		return issue("health", "random", 4, err)
	}
	h.challenge.Store(&probe)
	defer h.challenge.Store(nil)
	if err := h.socket.SetDeadline(time.Now().Add(time.Second)); err != nil {
		return issue("health", "deadline", 4, err)
	}
	if _, err := h.socket.WriteToUDPAddrPort(probe.token[:], healthDestination); err != nil {
		return issue("health", "send", 4, err)
	}
	var answer [17]byte
	n, peer, err := h.socket.ReadFromUDPAddrPort(answer[:])
	if err != nil {
		return probe.verify(nil, peer, err)
	}
	return probe.verify(answer[:n], peer, nil)
}
