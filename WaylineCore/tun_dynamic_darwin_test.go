package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	lc "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	tun "github.com/metacubex/sing-tun"
	"golang.org/x/sys/unix"
)

// Use only a datagram socketpair and loopback. Disable utun-only batch options
// and prevent Darwin's native close hook from launching dscacheutil.
func TestDynamicTUNKeepsProxy(t *testing.T) {
	t.Setenv("PATH", t.TempDir())
	listen := func() net.Listener {
		l, e := net.Listen("tcp4", "127.0.0.1:0")
		if e != nil {
			t.Fatal(e)
		}
		return l
	}
	echo := listen()
	defer echo.Close()
	go func() {
		c, e := echo.Accept()
		if e == nil {
			defer c.Close()
			io.Copy(c, c)
		}
	}()
	port := listen()
	addr := port.Addr().String()
	p := port.Addr().(*net.TCPAddr).Port
	port.Close()
	cfg, _, code := runtimeConfig([]byte(fmt.Sprintf("mode: rule\nmixed-port: %d\nrules: ['MATCH,DIRECT']\n", p)))
	if code != "" {
		t.Fatal(code)
	}
	defer inbound.SetAllowedIPs(inbound.AllowedIPs())
	inbound.SetAllowedIPs([]netip.Prefix{netip.MustParsePrefix("127.0.0.0/8")})
	rt := serviceTestRuntime(t, cfg)
	rt.ports.Mixed = p
	if !rt.bind() {
		t.Fatal("bind")
	}
	defer func() {
		for _, l := range rt.listeners {
			l.Close()
		}
	}()
	c, e := net.Dial("tcp4", addr)
	if e != nil {
		t.Fatal(e)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(10 * time.Second))
	fmt.Fprintf(c, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", echo.Addr(), echo.Addr())
	reader := bufio.NewReader(c)
	resp, e := http.ReadResponse(reader, &http.Request{Method: "CONNECT"})
	if e != nil || resp.StatusCode != 200 {
		t.Fatal("connect", e)
	}
	check := func() {
		if _, e := c.Write([]byte("x")); e != nil {
			t.Fatal(e)
		}
		if b, e := reader.ReadByte(); e != nil || b != 'x' {
			t.Fatal("echo", e)
		}
	}
	check()
	dnsTestDirectory(t)
	rt.dynamic = true
	rt.ready.Store(true)
	const id = "11111111-1111-4111-8111-111111111111"
	request := func(path, key string, status int) {
		t.Helper()
		w := httptest.NewRecorder()
		rt.handle(nil, w, httptest.NewRequest("PUT", path, strings.NewReader(`{"payload":"`+key+`"}`)))
		if w.Code != status {
			t.Fatalf("%s: %d", path, w.Code)
		}
	}
	request("/wayline/tun", "invalid", 409)
	defer rt.unmountDaily()
	for i := 0; i < 3; i++ {
		pair, e := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
		if e != nil || pair[0] <= 2 {
			t.Fatal(e)
		}
		opts := lc.Tun{Enable: true, AutoDetectInterface: true, Device: "lo0", FileDescriptor: pair[0], Stack: config.DefaultRawConfig().Tun.Stack, DNSMode: tun.DNSModeDisabled, MTU: 1500, Inet4Address: []netip.Prefix{netip.MustParsePrefix("127.0.0.1/30")}}
		l, e := sing_tun.New(opts, rt.Tunnel)
		if e != nil {
			t.Fatal(e)
		}
		check()
		// Supply the already opened fixture instead of contacting the Helper.
		link, err := serveLink("egress", func(*net.UnixConn) {})
		if err != nil {
			t.Fatal(err)
		}
		g := &tunExitGuard{native: dialer.DefaultInterfaceFinder.Load()}
		if g.native == nil || !dialer.DefaultInterfaceFinder.CompareAndSwap(g.native, g) {
			t.Fatal("finder")
		}
		rt.daily = &dailyAttachment{&singleTarget{channel: &net.UnixConn{}, stack: l, guard: g, lease: -1}, link}
		rt.tunSession = id
		dailyResolver.begin(resolver.SystemResolver)
		if _, ok := dailyResolver.FindHostByIP(singleTargetIP); ok {
			t.Fatal("stale mapping")
		}
		dailyResolver.InsertHostByIP(singleTargetIP, "test.example.org")
		request("/wayline/tun", id, 409)
		request("/wayline/tun/stop", "21111111-1111-4111-8111-111111111111", 409)
		if rt.daily == nil || !dailyResolver.MappingEnabled() {
			t.Fatal("wrong session detached")
		}
		request("/wayline/tun/stop", id, 204)
		if rt.daily != nil || rt.tunSession != "" || dailyResolver.MappingEnabled() {
			t.Fatal("grant not released")
		}
		if dialer.DefaultInterfaceFinder.Load() != nil {
			t.Fatal("stale finder")
		}
		unix.Close(pair[1])
		check()
	}
}

// Exercise Mihomo's real NAT table with a loopback destination. Only the
// device, health socket and Helper channel are stand-ins.
func TestDynamicTUNUDPReload(t *testing.T) {
	t.Setenv("WAYLINE_DNS_DIR", "")
	dst, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	configFor := func(target string) *runtimePlan {
		cfg, _, code := runtimeConfig([]byte("mode: rule\nmixed-port: 8000\nfind-process-mode: off\nrules: ['MATCH," + target + "']\n"))
		if code != "" {
			t.Fatal(code)
		}
		return cfg
	}
	rt := serviceTestRuntime(t, configFor("DIRECT"))
	defer rt.unmountDaily()
	send := func(id string) {
		link, err := net.ListenUnix("unix", &net.UnixAddr{Name: t.TempDir() + "/x", Net: "unix"})
		if err != nil {
			t.Fatal(err)
		}
		h := &tunHealth{nativeTunnel: rt.Tunnel.(nativeTunnel), socket: &net.UDPConn{},
			udp: &tunUDPScope{id: id, epoch: rt.generation}}
		rt.tunSession = id
		rt.daily = &dailyAttachment{target: &singleTarget{channel: &net.UnixConn{}, lease: -1, health: h}, listener: link}
		h.HandleUDPPacket(&healthPacket{data: []byte(id)}, &C.Metadata{
			NetWork: C.UDP, Type: C.TUN, SrcIP: netip.MustParseAddr("127.0.0.1"), SrcPort: 7000,
			DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: uint16(dst.LocalAddr().(*net.UDPAddr).Port)})
	}
	var buf [32]byte
	send("first")
	dst.SetReadDeadline(time.Now().Add(2 * time.Second))
	if n, _, err := dst.ReadFromUDP(buf[:]); err != nil || string(buf[:n]) != "first" {
		t.Fatal("missing DIRECT packet", err)
	}
	rt.unmountDaily()
	if code := rt.replace(configFor("REJECT")); code != 204 {
		t.Fatal(code)
	}
	send("second")
	dst.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	if n, _, err := dst.ReadFromUDP(buf[:]); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("unexpected packet after REJECT: %q, %v", buf[:n], err)
	}
}

type tunPacketSink struct {
	nativeTunnel
	packet C.UDPPacket
}

func (s *tunPacketSink) HandleUDPPacket(p C.UDPPacket, _ *C.Metadata) { s.packet = p }

func TestDynamicTUNUDPKeysAndRetirement(t *testing.T) {
	sink := new(tunPacketSink)
	meta := C.Metadata{Type: C.TUN, NetWork: C.UDP, DstIP: singleTargetIP, DstPort: 443}
	h := &tunHealth{nativeTunnel: sink, socket: &net.UDPConn{}, udp: &tunUDPScope{id: "first", epoch: 1}}
	p := &healthPacket{}
	key := func() string {
		h.HandleUDPPacket(p, &meta)
		return C.NewPacketAdapter(sink.packet, &meta).Key()
	}
	first := key()
	old := sink.packet
	if first != key() {
		t.Fatal("unstable key")
	}
	meta.DstPort++
	if first == key() {
		t.Fatal("destination alias")
	}
	meta.DstPort--
	(&singleTarget{channel: &net.UnixConn{}, lease: -1, health: h}).close()
	if _, err := old.WriteBack([]byte("old"), p.LocalAddr()); !errors.Is(err, net.ErrClosed) || p.reply != nil {
		t.Fatal("late reply forwarded")
	}
	h.HandleUDPPacket(p, &meta)
	if p.dropped != 1 {
		t.Fatal("retired input forwarded")
	}
	h.udp = &tunUDPScope{id: "second", epoch: 1}
	if first == key() {
		t.Fatal("grant alias")
	}
	h.udp = &tunUDPScope{id: "first", epoch: 2}
	if first == key() {
		t.Fatal("generation alias")
	}
	if _, err := sink.packet.WriteBack([]byte("new"), p.LocalAddr()); err != nil || string(p.reply) != "new" {
		t.Fatal("current reply dropped")
	}
}
