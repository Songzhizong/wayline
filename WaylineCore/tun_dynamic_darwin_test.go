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
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	lc "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	tun "github.com/metacubex/sing-tun"
	"golang.org/x/net/route"
	"golang.org/x/sys/unix"
)

func TestNativeTUNStartupDiagnostics(t *testing.T) {
	for _, sample := range []struct {
		err  error
		want string
	}{
		{os.NewSyscallError("Connect", unix.EPERM), "stack:openDevice:0:1"},
		{os.NewSyscallError("SIOCAIFADDR", unix.EINVAL), "stack:setupDevice:0:22"},
		{fmt.Errorf("add route: 192.0.2.0/24: %w", unix.EPERM), "stack:addRoutes:0:1"},
		{fmt.Errorf("add route: 192.0.2.0/24: %w", unix.EEXIST), "overlap"},
		{errors.New("unknown failure at login.example.org"), "stack"},
	} {
		if actual := nativeListenerFailure(fmt.Errorf("configure tun interface: %w", sample.err)); actual != sample.want {
			t.Fatalf("unexpected native failure for %s", sample.want)
		}
	}
}

func TestNativeTUNProfile(t *testing.T) {
	o := nativeTUNOptions()
	if !o.Enable || o.FileDescriptor != 0 || o.Device != "" || !o.AutoRoute || !o.AutoDetectInterface || o.AutoRedirect ||
		o.Stack != C.TunMips || o.MTU != 1500 || len(o.Inet4Address) != 1 || o.Inet4Address[0] != netip.MustParsePrefix("198.18.0.1/30") ||
		len(o.Inet6Address)+len(o.RouteAddress)+len(o.RouteExcludeAddress) != 0 ||
		o.DNSMode != tun.DNSModeDisabled || len(o.DNSHijack) != 1 || o.DNSHijack[0] != "any:53" {
		t.Fatal("unexpected native device, routing or DNS policy")
	}
	for _, iface := range []string{"en0", "utun42"} {
		cfg, _, code := runtimeConfig([]byte(fmt.Sprintf(`mode: rule
mixed-port: 8000
proxies: [{name: wl_n_test, type: socks5, server: 127.0.0.1, port: 1, interface-name: %s}]
rules: ["MATCH,REJECT"]
`, iface)))
		if code != "" || cfg.permitsNativeTUN() != (iface == "en0") {
			t.Fatal("explicit interface policy", code)
		}
	}
}

func TestNativeTUNRouteObservation(t *testing.T) {
	row := func(index int, p netip.Prefix, gateway netip.Addr) *route.RouteMessage {
		a := make([]route.Addr, unix.RTAX_MAX)
		a[unix.RTAX_DST] = &route.Inet4Addr{IP: p.Addr().As4()}
		a[unix.RTAX_NETMASK] = &route.Inet4Addr{IP: [4]byte(net.CIDRMask(p.Bits(), 32))}
		a[unix.RTAX_GATEWAY] = &route.Inet4Addr{IP: gateway.As4()}
		return &route.RouteMessage{Index: index, Flags: unix.RTF_UP | unix.RTF_GATEWAY | unix.RTF_GLOBAL, Addrs: a}
	}
	ipv6 := func(flags int) *route.RouteMessage {
		a := make([]route.Addr, unix.RTAX_MAX)
		a[unix.RTAX_DST], a[unix.RTAX_NETMASK] = &route.Inet6Addr{}, &route.Inet6Addr{}
		return &route.RouteMessage{Index: 4, Flags: unix.RTF_UP | unix.RTF_GATEWAY | flags, Addrs: a}
	}
	base := []route.Message{
		row(3, netip.MustParsePrefix("0.0.0.0/0"), netip.MustParseAddr("192.0.2.1")),
		ipv6(unix.RTF_IFSCOPE),
	}
	if index, reason := nativePaths(base, 0); index != 3 || reason != "" || !nativeDetached(base, 6) {
		t.Fatal("ordinary IPv4 network rejected", reason)
	}
	if _, reason := nativePaths(append(base, ipv6(0)), 0); reason != "ipv6Path" {
		t.Fatal("IPv6 bypass")
	}
	conflict := row(7, nativeTUNAddress.Masked(), netip.MustParseAddr("192.0.2.1"))
	if _, reason := nativePaths(append(base, conflict), 0); reason != "overlap" {
		t.Fatal("reserved address overlap")
	}
	opts := tun.Options{AutoRoute: true, Inet4Address: nativeTUNOptions().Inet4Address}
	prefixes, err := opts.BuildAutoRouteRanges(false)
	if err != nil || len(prefixes) == 0 {
		t.Fatal("no native ranges")
	}
	rows := base
	for _, p := range prefixes {
		if _, reason := nativePaths(rows, 6); reason != "missingRoute" {
			t.Fatal("partial route installation accepted")
		}
		r := row(6, p, opts.Inet4GatewayAddr())
		r.Flags |= unix.RTF_STATIC
		rows = append(rows, r)
		if nativeDetached(rows, 0) || nativeDetached(rows, 6) {
			t.Fatal("route survived partial setup")
		}
	}
	if index, reason := nativePaths(rows, 6); index != 3 || reason != "" {
		t.Fatal("native gateway routes rejected", reason)
	}
	if _, reason := nativePaths(rows, 0); reason == "" {
		t.Fatal("a second capture was admitted")
	}
	foreign := row(7, netip.MustParsePrefix("203.0.113.0/24"), netip.AddrFrom4([4]byte{}))
	foreign.Addrs[unix.RTAX_GATEWAY] = &route.LinkAddr{Index: 7}
	for own, table := range map[int][]route.Message{0: base, 6: rows} {
		for _, flag := range []int{0, unix.RTF_IFSCOPE, unix.RTF_WASCLONED, unix.RTF_LOCAL, unix.RTF_LLINFO} {
			foreign.Flags = unix.RTF_UP | unix.RTF_STATIC | flag
			want := ""
			if flag == 0 {
				want = "otherPath"
			}
			if _, reason := nativePaths(append(slices.Clone(table), foreign), own); reason != want {
				t.Fatalf("static interface route own=%d flag=%d: got %q, want %q", own, flag, reason, want)
			}
		}
	}
}

// Force a native stack error after registration of the automatic finder and
// acquisition of the fixture socket. The next listener must still start.
func TestNativeTUNStackFailure(t *testing.T) {
	t.Setenv("PATH", t.TempDir())
	cfg, _, code := runtimeConfig([]byte("mode: rule\nmixed-port: 8000\nrules: ['MATCH,REJECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	rt := serviceTestRuntime(t, cfg)
	for _, invalid := range []bool{true, false} {
		pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
		if err != nil || pair[0] <= 2 {
			t.Fatal("socketpair")
		}
		defer unix.Close(pair[1])
		o := nativeTUNOptions()
		o.Device, o.FileDescriptor, o.RecvMsgX, o.AutoRoute = "lo0", pair[0], false, false
		if invalid {
			o.CongestionController = "invalid"
		}
		l, err := sing_tun.New(o, &tunIngress{nativeTunnel: rt.Tunnel.(nativeTunnel)})
		if l != nil {
			l.Close()
		}
		if (err != nil) != invalid || (l == nil) != invalid || dialer.DefaultInterfaceFinder.Load() != nil {
			t.Fatal("partial startup retained the finder or blocked reactivation")
		}
	}
}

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
	rt.dnsLinks.version = "v-test"
	rt.ready.Store(true)
	const id = "11111111-1111-4111-8111-111111111111"
	request := func(path, key string, status int) {
		t.Helper()
		w := httptest.NewRecorder()
		rt.handle(nil, w, httptest.NewRequest("PUT", path, strings.NewReader(`{"payload":"`+key+`"}`)))
		if w.Code != status || (status == 204 && w.Body.Len() != 0) || (path == "/wayline/tun" && status == 409 && w.Body.String() != "conflict") {
			t.Fatalf("%s: %d", path, w.Code)
		}
	}
	request("/wayline/tun", "invalid", 409)
	request("/wayline/tun", id, 409)
	defer rt.unmountDaily()
	for i := 0; i < 3; i++ {
		pair, e := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
		if e != nil || pair[0] <= 2 {
			t.Fatal(e)
		}
		opts := lc.Tun{Enable: true, AutoDetectInterface: true, Device: "lo0", FileDescriptor: pair[0], Stack: config.DefaultRawConfig().Tun.Stack, DNSMode: tun.DNSModeDisabled, MTU: 1500, Inet4Address: []netip.Prefix{netip.MustParsePrefix("127.0.0.1/30")}}
		d := new(dailyAttachment)
		d.ingress.nativeTunnel = rt.Tunnel.(nativeTunnel)
		l, e := sing_tun.New(opts, &d.ingress)
		if e != nil {
			t.Fatal(e)
		}
		check()
		// Supply the already opened fixture instead of requesting a device.
		link, err := serveLink("egress", func(*net.UnixConn) {})
		if err != nil {
			t.Fatal(err)
		}
		if dialer.DefaultInterfaceFinder.Load() == nil {
			t.Fatal("finder")
		}
		d.stack, d.listener = l, link
		rt.daily, rt.tunSession = d, id
		rt.advanceTUNGraph()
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

// Readers hold the adapter while the controller publishes a new choice.
func TestDynamicTUNLiveSelector(t *testing.T) {
	dnsTestDirectory(t)
	cfg, _, code := runtimeConfig([]byte("mode: rule\nmixed-port: 8000\n" +
		"proxy-groups: [{name: Pick, type: select, proxies: [REJECT,DIRECT], empty-fallback: REJECT}]\n" +
		"rules: ['IP-CIDR,192.0.2.0/24,Pick','MATCH,REJECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	defer closeProviders(cfg)
	rt := serviceTestRuntime(t, cfg)
	rt.dynamic, rt.managed, rt.tunSession = true, true, "fixture"
	rt.daily = &dailyAttachment{}
	defer dailyResolver.current.Store(dailyResolver.current.Load())
	rt.advanceTUNGraph()
	if err := rt.dnsLinks.rotate(cfg.Proxies); err != nil {
		t.Fatal(err)
	}
	defer rt.dnsLinks.close()
	cfg.guardDNS(rt.dnsLinks.version)
	selector := cfg.Proxies["Pick"].Adapter().(*outboundgroup.Selector)
	done := make(chan struct{})
	go func() {
		defer close(done)
		for range 10000 {
			if name := selector.Now(); name != "DIRECT" && name != "REJECT" {
				t.Error("invalid in-flight selector")
				return
			}
		}
	}()
	defer func() { <-done }()
	for i := range 20 {
		previous := rt.daily.ingress.graph.Load()
		old := cfg.Rules[0].(dnsGuard)
		if rt.selectMember(t.Context(), "Pick", "missing") != 400 || previous.retired.Load() ||
			rt.dnsLinks.version != old.version {
			t.Fatal("invalid selection retired the live session")
		}
		target := []string{"DIRECT", "REJECT"}[i%2]
		if rt.selectMember(t.Context(), "Pick", target) != 204 || selector.Now() != target {
			t.Fatal("selection replaced the live adapter")
		}
		next := cfg.Rules[0].(dnsGuard)
		if old.version == next.version || next.version != rt.dnsLinks.version || !currentDNSVersion(next.version) ||
			!previous.retired.Load() || rt.daily.ingress.graph.Load().epoch != previous.epoch+1 {
			t.Fatal("stale selection, DNS guard or UDP epoch")
		}
		if _, nested := next.RuleWrapper.(dnsGuard); nested {
			t.Fatal("nested old DNS guard")
		}
	}
}

// Exercise Mihomo's real NAT table with a loopback destination. Only the
// device and DNS lease are stand-ins. Swap graphs in the same active session.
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
	rt.managed, rt.dynamic = true, true
	rt.tunSession = "11111111-1111-4111-8111-111111111111"
	d := &dailyAttachment{ingress: tunIngress{nativeTunnel: rt.Tunnel.(nativeTunnel)}}
	rt.daily = d
	rt.advanceTUNGraph()
	defer rt.unmountDaily()
	send := func(id string) {
		d.ingress.HandleUDPPacket(&healthPacket{data: []byte(id)}, &C.Metadata{
			NetWork: C.UDP, Type: C.TUN, SrcIP: netip.MustParseAddr("127.0.0.1"), SrcPort: 7000,
			DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: uint16(dst.LocalAddr().(*net.UDPAddr).Port)})
	}
	var buf [32]byte
	send("first")
	dst.SetReadDeadline(time.Now().Add(2 * time.Second))
	if n, _, err := dst.ReadFromUDP(buf[:]); err != nil || string(buf[:n]) != "first" {
		t.Fatal("missing DIRECT packet", err)
	}
	previous := d.ingress.graph.Load()
	dailyResolver.InsertHostByIP(singleTargetIP, "test.example.org")
	conflict := configFor("REJECT")
	conflict.General.Interface = "utun42"
	if code := rt.replace(conflict); code != 409 || previous.retired.Load() {
		t.Fatal("incompatible graph disturbed live capture")
	}
	if code := rt.replace(configFor("REJECT")); code != 204 {
		t.Fatal(code)
	}
	if rt.daily != d || !previous.retired.Load() || d.ingress.graph.Load().epoch == previous.epoch {
		t.Fatal("listener changed or previous graph survived reload")
	}
	if _, found := dailyResolver.FindHostByIP(singleTargetIP); found {
		t.Fatal("previous mapping survived reload")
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
	h := &tunIngress{nativeTunnel: sink}
	h.graph.Store(&tunGraph{id: "first", epoch: 1})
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
	h.retire()
	if _, err := old.WriteBack([]byte("old"), p.LocalAddr()); !errors.Is(err, net.ErrClosed) || p.reply != nil {
		t.Fatal("late reply forwarded")
	}
	h.HandleUDPPacket(p, &meta)
	if p.dropped != 1 {
		t.Fatal("retired input forwarded")
	}
	h.graph.Store(&tunGraph{id: "second", epoch: 1})
	if first == key() {
		t.Fatal("grant alias")
	}
	h.graph.Store(&tunGraph{id: "first", epoch: 2})
	if first == key() {
		t.Fatal("generation alias")
	}
	if _, err := sink.packet.WriteBack([]byte("new"), p.LocalAddr()); err != nil || string(p.reply) != "new" {
		t.Fatal("current reply dropped")
	}
}

func TestRouteFailureReplies(t *testing.T) {
	first := map[byte]string{
		'0': "rowMismatch",
		'1': "rowDuplicate",
		'2': "upperLookup",
		'3': "linkProfile",
		'4': "linkRead",
		'5': "linkType",
		'6': "linkNotUp",
		'7': "linkWrite",
		'A': "addressRead",
		'B': "exitAddress",
		'C': "tableRead",
		'D': "tableRead6",
		'E': "topology",
		'F': "defaultExit",
		'G': "overlap",
		'H': "ipv6Path",
		'I': "otherPath",
		'J': "unknownPath",
		'K': "extraRoute",
		'L': "missingRoute",
		'M': "duplicateRoute",
		'N': "earlyRoute",
		'O': "lookup",
		'P': "lowerPath",
		'Q': "upperPath",
		'S': "loopPath",
		'T': "gatewayPath",
		'U': "ownership",
		'V': "interfaceRecord",
		'W': "intent",
		'X': "leaseCheck",
		'Y': "linkDown",
		'Z': "connected",
	}
	for i := 0; i < 256; i++ {
		reason := routeFailure(byte(i))
		if (reason == "") != (i == 'R') {
			t.Fatalf("invalid activation for %d", i)
		}
		if expected, ok := first[byte(i)]; ok {
			if reason != expected {
				t.Fatalf("pre-write stage %c: %s", i, reason)
			}
		} else if (i < 'a' || i > 'n') && i != 'R' && reason != "routeReply" {
			t.Fatal("unexpected diagnostic")
		}
	}
	if routeFailure('g') != "addFirst" || routeFailure('h') != "checkFirst" ||
		routeFailure('j') != "addSecond" || routeFailure('k') != "checkSecond" {
		t.Fatal("route stages")
	}
}

func TestRouteDiagnosticFrame(t *testing.T) {
	frame := []byte{'h', '0', 1, 8, 1, 1, 0, 0, 8, 1, 0, 0, 8, 9}
	decode := func(b []byte) string { return readRouteFailure(strings.NewReader(string(b)), '!') }
	if got := decode(frame); got != "checkFirst|rowMismatch|1|8|1|1|2049|2057" {
		t.Fatal(got)
	}
	for n := 0; n < len(frame); n++ {
		if decode(frame[:n]) != "routeReply" {
			t.Fatal("partial frame accepted")
		}
	}
	for i := 0; i < 256; i++ {
		frame[0] = byte(i)
		if decode(frame) == "" {
			t.Fatal("diagnostic granted activation")
		}
	}
	frame[0], frame[1] = 'n', 'R'
	if decode(frame) != "checkRoutes" {
		t.Fatal("invalid reason")
	}
	if readRouteFailure(nil, 'R') != "" || readRouteFailure(nil, 'h') != "checkFirst" {
		t.Fatal("legacy reply")
	}
}

func TestSubnetDiagnosticFrame(t *testing.T) {
	frame := []byte{'k', 'N', 17, 0, 255, 127, 0, 0, 0, 0, 0, 0, 0, 0, 8}
	decode := func(b []byte) string { return readRouteFailure(strings.NewReader(string(b)), '?') }
	if got := decode(frame); got != "checkSecond|earlyRoute|17|0|255|127|0|0|8" {
		t.Fatal(got)
	}
	if decode(frame[:14]) != "routeReply" {
		t.Fatal("missing ordinal")
	}
	frame[0], frame[1], frame[2], frame[4], frame[5] = 'j', 0, 0, 0, 0
	if got := decode(frame); got != "addSecond||0|0|0|0|0|0|8" {
		t.Fatal(got)
	}
	frame[14] = 9
	if decode(frame) != "addSecond" {
		t.Fatal("invalid ordinal")
	}
}
