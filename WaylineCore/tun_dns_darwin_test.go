package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/transport/socks5"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mipstack"
	"github.com/metacubex/sing/common"
	"github.com/miekg/dns"
	"golang.org/x/sys/unix"
)

type startupResolver struct {
	resolver.Resolver
	calls int
}

func (s *startupResolver) ExchangeContext(_ context.Context, q *dns.Msg) (*dns.Msg, error) {
	s.calls++
	return fixedDNS(q, []string{"192.0.2.12"}, 30), nil
}

func TestDailyTUNDNSStartup(t *testing.T) {
	for _, outcome := range []string{"ready", "timeout", "stop", "replace"} {
		t.Run(outcome, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				var r tunResolver
				upstream := new(startupResolver)
				ready := make(chan struct{})
				lifetime, stop := context.WithCancel(t.Context())
				defer stop()
				r.begin(upstream, ready, lifetime)
				ctx, cancel := context.WithTimeout(t.Context(), resolver.DefaultDnsRelayTimeout)
				defer cancel()
				result := make(chan bool, 1)
				go func() {
					msg, err := r.ServeMsg(ctx, new(dns.Msg).SetQuestion("test.example.org.", dns.TypeA))
					result <- err == nil && msg != nil && len(msg.Answer) == 1
				}()
				synctest.Wait()
				if upstream.calls != 0 || len(result) != 0 {
					t.Fatal("query did not wait for activation")
				}
				switch outcome {
				case "ready":
					close(ready)
				case "stop":
					stop()
				case "replace":
					r.begin(upstream, nil, nil)
					close(ready)
				case "timeout":
					time.Sleep(resolver.DefaultDnsRelayTimeout)
				}
				ok := <-result
				if ok != (outcome == "ready") || (ok && upstream.calls != 1) || (!ok && upstream.calls != 0) {
					t.Fatal("incorrect startup delivery", ok, upstream.calls)
				}
			})
		})
	}
}

// Only the utun transport is omitted. The DNS relay, redir-host mapping,
// tunnel metadata preprocessing, rules, and both TCP endpoints are real.
func TestDailyTUNDNSRouting(t *testing.T) {
	dnsTestDirectory(t)
	t.Setenv("WAYLINE_TUN_SESSION", "")
	oldService, oldMapper, oldResolver := resolver.DefaultService, resolver.DefaultHostMapper, resolver.DefaultResolver
	defer func() {
		resolver.DefaultService, resolver.DefaultHostMapper, resolver.DefaultResolver = oldService, oldMapper, oldResolver
	}()
	resolver.DefaultResolver = linkedResolver{resolver.SystemResolver, "rule"}
	rtDNS := &localRuntime{daily: &dailyAttachment{lifetime: t.Context()}, tunSession: "11111111-1111-4111-8111-111111111111"}
	rtDNS.advanceTUNGraph()
	activateTestDNS(t, rtDNS, "proxy", "direct", "blocked")
	defer rtDNS.unmountDaily()
	resolver.DefaultService, resolver.DefaultHostMapper = &dailyResolver, &dailyResolver
	var direct, proxy atomic.Int32
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		direct.Add(1)
		fmt.Fprint(w, "direct")
	}))
	defer origin.Close()
	relay := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect {
			t.Error("expected CONNECT")
			return
		}
		proxy.Add(1)
		c, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(2 * time.Second))
		rw.WriteString("HTTP/1.1 200 OK\r\n\r\n")
		rw.Flush()
		if _, err := http.ReadRequest(rw.Reader); err == nil {
			rw.WriteString("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nproxy")
			rw.Flush()
		}
	}))
	defer relay.Close()
	cfg, _, code := runtimeConfig([]byte(fmt.Sprintf(`mode: rule
mixed-port: 8000
sniffer:
  enable: true
  override-destination: false
  sniff:
    HTTP: {ports: ["80", "8080"]}
    TLS: {ports: ["443", "8443"]}
    QUIC: {ports: ["443"]}
proxies: [{name: wl_n_test, type: http, server: 127.0.0.1, port: %d}]
rules: ['DOMAIN,blocked.example.org,REJECT', 'DOMAIN,direct.example.org,DIRECT', 'NETWORK,UDP,wl_n_test', 'NETWORK,UDP,REJECT', 'MATCH,wl_n_test']
`, relay.Listener.Addr().(*net.TCPAddr).Port)))
	if code != "" {
		t.Fatal(code)
	}
	addr := origin.Listener.Addr().(*net.TCPAddr).AddrPort()
	// The native mapper intentionally ignores loopback answers. Redirect
	// DIRECT only after rule selection so no test packet can leave the host.
	original := cfg.Proxies["DIRECT"]
	cfg.Proxies["DIRECT"] = dnsTestProxy{Proxy: original, dial: func(ctx context.Context) (C.Conn, error) {
		return original.DialContext(ctx, &C.Metadata{NetWork: C.TCP, DstIP: addr.Addr(), DstPort: addr.Port()})
	}}
	serviceTestRuntime(t, cfg)
	for _, label := range []string{"proxy", "direct", "blocked"} {
		domain := label + ".example.org"
		q := new(dns.Msg).SetQuestion(domain+".", dns.TypeA)
		payload, _ := q.Pack()
		answer, err := resolver.RelayDnsPacket(t.Context(), payload, make([]byte, 2048))
		var msg dns.Msg
		host, ok := resolver.FindHostByIP(singleTargetIP)
		if err != nil || msg.Unpack(answer) != nil || len(answerIPs(&msg)) != 1 || !ok || host != domain {
			t.Fatalf("missing real-IP mapping for %s", label)
		}
		client, conn := net.Pipe()
		client.SetDeadline(time.Now().Add(3 * time.Second))
		done := make(chan struct{})
		go func() {
			defer close(done)
			tunnel.Tunnel.HandleTCPConn(conn, &C.Metadata{Type: C.TUN, NetWork: C.TCP, DstIP: singleTargetIP, DstPort: addr.Port()})
		}()
		fmt.Fprintf(client, "GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", domain)
		data, err := io.ReadAll(client)
		client.Close()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Fatal("tunnel did not exit")
		}
		if err != nil || (label == "blocked" && len(data) != 0) || (label != "blocked" && !strings.Contains(string(data), label)) {
			t.Fatalf("wrong %s response: %d bytes, %v", label, len(data), err)
		}
	}
	if direct.Load() != 1 || proxy.Load() != 1 {
		t.Fatal("unexpected endpoint delivery")
	}
}

// A second Mips stack plays the OS side of a Darwin packet socket. Neither
// end creates a device, changes routes or sends synthetic IP packets off-host.
func packetHost(t *testing.T, rt *localRuntime) *mipstack.Stack {
	t.Helper()
	t.Setenv("PATH", t.TempDir()) // suppress sing-tun's close-time DNS flush
	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
	if err != nil || pair[0] <= 2 || unix.SetNonblock(pair[1], true) != nil {
		t.Fatal("socketpair")
	}
	wire := os.NewFile(uintptr(pair[1]), "packet peer")
	d := &dailyAttachment{lifetime: t.Context(), ingress: tunIngress{nativeTunnel: rt.Tunnel.(nativeTunnel)}}
	opts := nativeTUNOptions(true)
	opts.Device, opts.FileDescriptor, opts.RecvMsgX, opts.AutoRoute = "lo0", pair[0], false, false
	d.stack, err = sing_tun.New(opts, &d.ingress)
	if err != nil {
		t.Fatal(err)
	}
	rt.daily, rt.tunSession = d, "11111111-1111-4111-8111-111111111111"
	rt.advanceTUNGraph()
	t.Cleanup(func() { rt.unmountDaily() })
	host, err := mipstack.New(mipstack.Config{LocalAddresses: append(opts.Inet4Address, opts.Inet6Address...)})
	if err != nil || host.Start() != nil {
		t.Fatal("host stack")
	}
	var wg sync.WaitGroup
	t.Cleanup(func() {
		host.Close()
		wire.Close()
		wg.Wait()
	})
	wg.Go(func() {
		buf, sizes := make([]byte, 1504), []int{0}
		for {
			if _, err := host.Read([][]byte{buf}, sizes, 4); err != nil {
				return
			}
			buf[3] = unix.AF_INET
			if buf[4]>>4 == 6 {
				buf[3] = unix.AF_INET6
			}
			if _, err := wire.Write(buf[:4+sizes[0]]); err != nil {
				return
			}
		}
	})
	wg.Go(func() {
		buf := make([]byte, 1504)
		for {
			n, err := wire.Read(buf)
			if err != nil || n < 4 {
				return
			}
			if _, err := host.Write([][]byte{buf[:n]}, 4); err != nil {
				return
			}
		}
	})
	return host
}

// Accept exactly one TCP connection and one UDP association. Echo payloads
// locally rather than forwarding to the addresses in the SOCKS frames.
func packetRelay(t *testing.T, udpTarget string) int {
	t.Helper()
	l, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	addr := l.Addr().(*net.TCPAddr)
	u, err := net.ListenUDP("udp4", &net.UDPAddr{IP: addr.IP, Port: addr.Port})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { u.Close() })
	complete := make(chan struct{})
	t.Cleanup(func() { close(complete) })
	go func() {
		for _, cmd := range []socks5.Command{socks5.CmdConnect, socks5.CmdUDPAssociate} {
			c, err := l.Accept()
			if err != nil {
				return
			}
			defer c.Close()
			c.SetDeadline(time.Now().Add(4 * time.Second))
			dst, got, _, err := socks5.ServerHandshake(c, nil)
			if err != nil || got != cmd {
				return
			}
			if cmd == socks5.CmdConnect {
				if dst.String() != "proxy.example.org:443" {
					return
				}
				io.CopyN(c, c, 4)
				continue
			}
			var buf [1024]byte
			n, remote, err := u.ReadFromUDP(buf[:])
			if err != nil {
				return
			}
			dst, _, err = socks5.DecodeUDPPacket(buf[:n])
			if err == nil && dst.String() == udpTarget {
				u.WriteToUDP(buf[:n], remote)
				<-complete // keep the UDP association alive through the reply
			}
		}
	}()
	return addr.Port
}

func TestNativeTUNPacketPath(t *testing.T) {
	t.Run("IPv4", func(t *testing.T) { testNativePackets(t, "4", singleTargetIP, netip.MustParseAddr("203.0.113.10")) })
	t.Run("IPv6", func(t *testing.T) {
		testNativePackets(t, "6", netip.MustParseAddr("2001:db8::12"), netip.MustParseAddr("2001:db8::10"))
	})
}
func testNativePackets(t *testing.T, family string, tcpIP, udpIP netip.Addr) {
	udpTarget := netip.AddrPortFrom(udpIP, 8443)

	dnsTestDirectory(t)
	oldService, oldMapper, oldResolver := resolver.DefaultService, resolver.DefaultHostMapper, resolver.DefaultResolver
	t.Cleanup(func() {
		resolver.DefaultService, resolver.DefaultHostMapper, resolver.DefaultResolver = oldService, oldMapper, oldResolver
	})
	resolver.DefaultService, resolver.DefaultHostMapper = &dailyResolver, &dailyResolver
	resolver.DefaultResolver = linkedResolver{resolver.SystemResolver, "rule"}
	cfg, _, code := runtimeConfig([]byte(fmt.Sprintf(`mode: rule
mixed-port: 8000
find-process-mode: off
proxies: [{name: wl_n_test, type: socks5, server: 127.0.0.1, port: %d, udp: true}]
rules: ['DOMAIN,proxy.example.org,wl_n_test', 'IP-CIDR,%s,wl_n_test,no-resolve', 'MATCH,REJECT']
`, packetRelay(t, udpTarget.String()), netip.PrefixFrom(udpIP, udpIP.BitLen()))))
	if code != "" {
		t.Fatal(code)
	}
	cfg.Proxies["DIRECT"] = cfg.Proxies["REJECT"]
	rt := serviceTestRuntime(t, cfg)
	host := packetHost(t, rt)
	activateTestDNS(t, rt, "proxy")
	dial := func(network string, dst netip.AddrPort) net.Conn {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
		defer cancel()
		dial := host.DialUDP
		if strings.HasPrefix(network, "tcp") {
			dial = host.DialTCP
		}
		c, err := dial(ctx, network, netip.AddrPort{}, dst)
		if err != nil {
			t.Fatal(err)
		}
		c.SetDeadline(time.Now().Add(3 * time.Second))
		t.Cleanup(func() { c.Close() })
		return c
	}
	echo := func(c net.Conn, data string) {
		t.Helper()
		if _, err := io.WriteString(c, data); err != nil {
			t.Fatal(err)
		}
		buf := make([]byte, len(data))
		if _, err := io.ReadFull(c, buf); err != nil || string(buf) != data {
			t.Fatal("missing packet reply", err)
		}
	}
	for _, network := range []string{"udp" + family, "tcp" + family} {
		dst, kind := "203.0.113.10:53", uint16(dns.TypeA)
		if network[3] == '6' {
			dst, kind = "[2001:db8::10]:53", dns.TypeAAAA
		}
		c := &dns.Conn{Conn: dial(network, netip.MustParseAddrPort(dst))}
		q := new(dns.Msg).SetQuestion("proxy.example.org.", kind)
		if err := c.WriteMsg(q); err != nil {
			t.Fatal(err)
		}
		if response, err := c.ReadMsg(); err != nil || response.Id != q.Id || len(answerIPs(response)) != 1 {
			t.Fatalf("%s DNS hijack failed: %v", network, err)
		}
	}
	echo(dial("tcp"+family, netip.AddrPortFrom(tcpIP, 443)), "ping")
	echo(dial("udp"+family, udpTarget), "pong")
}

// Exercise DIRECT's real wildcard ListenPacket and WriteTo with an explicit
// Darwin binding. A loopback destination at socket creation would skip the
// binding, so apply the test destination NAT only after the socket is open.
type boundTestDirect struct {
	C.Proxy
	echo netip.AddrPort
}

func (d boundTestDirect) ListenPacketContext(ctx context.Context, m *C.Metadata) (C.PacketConn, error) {
	if m.Type != C.TUN || m.DstIP != singleTargetIP || m.DstPort != d.echo.Port() {
		return nil, unavailable
	}
	pc, err := d.Proxy.ListenPacketContext(ctx, m)
	if err != nil {
		return nil, err
	}
	if !boundToLoopback(pc) {
		pc.Close()
		return nil, unavailable
	}
	m.DstIP = d.echo.Addr()
	return localPacketConn{pc, d.echo}, nil
}

func boundToLoopback(pc C.PacketConn) bool {
	u, ok := common.Cast[*net.UDPConn](pc)
	if !ok {
		return false
	}
	lo, err := net.InterfaceByName("lo0")
	if err != nil {
		return false
	}
	level, option := unix.IPPROTO_IP, unix.IP_BOUND_IF
	if u.LocalAddr().(*net.UDPAddr).IP.To4() == nil {
		level, option = unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF
	}
	raw, err := u.SyscallConn()
	bound := false
	return err == nil && raw.Control(func(fd uintptr) {
		index, err := unix.GetsockoptInt(int(fd), level, option)
		bound = err == nil && index == lo.Index
	}) == nil && bound
}

type localPacketConn struct {
	C.PacketConn
	echo netip.AddrPort
}

func (c localPacketConn) WriteTo(data []byte, addr net.Addr) (int, error) {
	if peer, ok := addr.(*net.UDPAddr); !ok || peer.AddrPort() != c.echo {
		return 0, unavailable
	}
	return c.PacketConn.WriteTo(data, addr)
}

func TestNativeTUNBoundDirectUDP(t *testing.T) {
	echo, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	dst := echo.LocalAddr().(*net.UDPAddr).AddrPort()
	cfg, _, code := runtimeConfig([]byte("mode: rule\nmixed-port: 8000\nfind-process-mode: off\nrules: ['NETWORK,UDP,DIRECT','MATCH,REJECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	direct := outbound.NewDirectWithOption(outbound.DirectOption{Name: "DIRECT", Interface: "lo0"})
	cfg.Proxies["DIRECT"] = boundTestDirect{adapter.NewProxy(direct), dst}
	rt := serviceTestRuntime(t, cfg)
	host := packetHost(t, rt)
	c, err := host.DialUDP(t.Context(), "udp4", netip.AddrPort{}, netip.AddrPortFrom(singleTargetIP, dst.Port()))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	until := time.Now().Add(3 * time.Second)
	c.SetDeadline(until)
	echo.SetDeadline(until)
	if _, err = c.Write([]byte("out")); err != nil {
		t.Fatal(err)
	}
	var buf [16]byte
	n, peer, err := echo.ReadFromUDP(buf[:])
	if err != nil || string(buf[:n]) != "out" || !peer.IP.IsLoopback() {
		t.Fatal("missing bound DIRECT datagram", err)
	}
	if _, err := echo.WriteToUDP([]byte("back"), peer); err != nil {
		t.Fatal(err)
	}
	if n, err := c.Read(buf[:]); err != nil || string(buf[:n]) != "back" {
		t.Fatal("missing DIRECT reply", err)
	}
}

func activateTestDNS(t *testing.T, rt *localRuntime, labels ...string) {
	t.Helper()
	root := t.TempDir()
	old := supervised
	supervised = &managedSession{root: root, helper: os.Getppid()}
	t.Cleanup(func() { supervised = old })
	if err := os.Symlink(rt.tunSession, root+"/grant"); err != nil {
		t.Fatal(err)
	}
	rt.daily.exit = 1
	rt.dnsLinks.version = "v-test"
	cfg := &dnsConfig{IPv6: true}
	for _, label := range labels {
		cfg.Hosts = append(cfg.Hosts, dnsHost{Name: label + ".example.org", Enabled: true, Addresses: "192.0.2.12 2001:db8::12"})
	}
	cmd := tunDNSPolicy{Session: rt.tunSession, Version: "stale", Config: cfg, Network: &dnsNetwork{}, Routes: map[string]string{}}
	guard := dnsGuard{version: rt.dnsLinks.version}
	if _, ok := guard.admission(); ok || rt.installTUNDNS(cmd) != 409 {
		t.Fatal("stale graph admitted")
	}
	cmd.Version = rt.dnsLinks.version
	if rt.installTUNDNS(cmd) != 204 || rt.installTUNDNS(cmd) != 409 {
		t.Fatal("policy activation")
	}
	if _, ok := guard.admission(); !ok {
		t.Fatal("native resolver not admitted")
	}
}

func TestDailyTUNDNSPolicyLifetime(t *testing.T) {
	dnsTestDirectory(t)
	rt := &localRuntime{daily: &dailyAttachment{lifetime: t.Context()}, tunSession: "11111111-1111-4111-8111-111111111111"}
	rt.advanceTUNGraph()
	defer rt.unmountDaily()
	activateTestDNS(t, rt, "first")
	guard := dnsGuard{version: rt.dnsLinks.version}
	before, _ := guard.admission()
	q := new(dns.Msg).SetQuestion("first.example.org.", dns.TypeA)
	for _, role := range []string{"rule", "direct", "node"} {
		l := linkedResolver{resolver.SystemResolver, role}
		if r, err := l.ExchangeContext(t.Context(), q); err != nil || len(r.Answer) != 1 {
			t.Fatalf("%s did not resolve through session Hosts: %v", role, err)
		}
	}
	rt.retireTUNGraph()
	if before.policy.pending.Err() == nil || before.policy.cfg.egress.current() {
		t.Fatal("retired policy still usable")
	}
	rt.advanceTUNGraph()
	l := linkedResolver{resolver.SystemResolver, "rule"}
	if _, err := l.ExchangeContext(t.Context(), q); err == nil || !l.Invalid() {
		t.Fatal("pending session used previous policy or system DNS")
	}
	activateTestDNS(t, rt, "second")
	if after, ok := guard.admission(); !ok || after == before {
		t.Fatal("policy replacement under an unchanged graph was missed")
	}
}
