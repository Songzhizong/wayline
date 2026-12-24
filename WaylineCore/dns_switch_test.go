package main

import (
	"context"
	"crypto/x509"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/miekg/dns"
)

func dnsTestDirectory(t *testing.T) {
	t.Helper()
	dir, err := os.MkdirTemp("/private/tmp", "wld-test-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	t.Setenv("WAYLINE_DNS_DIR", dir)
}

type dnsTestProxy struct {
	C.Proxy
	dial func(context.Context) (C.Conn, error)
}

func (p dnsTestProxy) DialContext(ctx context.Context, _ *C.Metadata) (C.Conn, error) {
	return p.dial(ctx)
}

func dnsTestRuntime(t *testing.T, p dnsTestProxy) (*localRuntime, *net.UnixListener) {
	t.Helper()
	rt := &localRuntime{active: &runtimePlan{Config: &config.Config{Proxies: map[string]C.Proxy{"group": p}}}}
	l, err := serveLink("dial", rt.dnsDial)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close(); rt.dnsLinks.close() })
	if err := rt.dnsLinks.rotate(rt.active.Proxies); err != nil {
		t.Fatal(err)
	}
	rt.ready.Store(true)
	return rt, l
}

// One reused relay per selected member, even though the runtime group name
// stays the same. The answer identifies the server that actually got the POST.
func TestDNSRelaySwitch(t *testing.T) {
	dnsTestDirectory(t)
	var selected, dials atomic.Int32
	var servers []*httptest.Server
	var posts [3]atomic.Int32
	for i, ip := range []string{"192.0.2.10", "192.0.2.11", "192.0.2.12"} {
		srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			b, _ := io.ReadAll(r.Body)
			q := new(dns.Msg)
			if q.Unpack(b) != nil {
				t.Error("invalid request")
				return
			}
			posts[i].Add(1)
			wire, _ := fixedDNS(q, []string{ip}, 60).Pack()
			w.Header().Set("Content-Type", "application/dns-message")
			w.Write(wire)
		}))
		defer srv.Close()
		servers = append(servers, srv)
	}
	p := dnsTestProxy{dial: func(ctx context.Context) (C.Conn, error) {
		dials.Add(1)
		c, err := new(net.Dialer).DialContext(ctx, "tcp", servers[selected.Load()].Listener.Addr().String())
		if err != nil {
			return nil, err
		}
		return outbound.NewConn(c, outbound.NewDirect()), nil
	}}
	rt, l := dnsTestRuntime(t, p)
	e := newDNS()
	roots := x509.NewCertPool()
	for _, srv := range servers {
		roots.AddCert(srv.Certificate())
	}
	s := dnsServer{roots: roots, ID: "a", Transport: "DoH", Address: servers[0].URL, Route: "main", Enabled: true}
	cfg := dnsConfig{Cache: true, Capacity: 5, Primary: []string{"a"}, Servers: []dnsServer{s}, Routes: map[string]string{"main": "group"}}
	install := func() {
		c := cfg
		c.Version = rt.dnsLinks.version
		c.pool = &dohPool{}
		t.Cleanup(c.pool.close)
		e.install(&c)
	}
	lookup := func(name string) string {
		return strings.Join(answerIPs(e.answer(new(dns.Msg).SetQuestion(name+".example.org.", dns.TypeA), "system")), ",")
	}
	install()
	if lookup("cached") != "192.0.2.10" || lookup("warm") != "192.0.2.10" || dials.Load() != 1 {
		t.Fatal("bad initial relay")
	}
	for i := 1; i <= 2; i++ {
		selected.Store(int32(i))
		if i == 1 {
			// A change internal to an automatic group does not revoke an
			// existing HTTP connection. A graph replacement does.
			if lookup("automatic") != "192.0.2.10" {
				t.Fatal("unexpected auto reconnect")
			}
			rt.gate.Lock()
			err := rt.dnsLinks.rotate(rt.active.Proxies)
			rt.gate.Unlock()
			if err != nil {
				t.Fatal(err)
			}
		} else {
			previous := rt
			l.Close()
			rt, l = dnsTestRuntime(t, p)
			previous.dnsLinks.close()
			if !currentDNSVersion(rt.dnsLinks.version) {
				t.Fatal("old instance revoked replacement")
			}
		}
		ctx, cancel := context.WithTimeout(t.Context(), time.Second)
		stale, err := dialViaCore(ctx, servers[0].Listener.Addr().String(), "group", e.cfg.Version, true, nil)
		cancel()
		if stale != nil || classifyDNSFailure(err).kind != "route" {
			t.Fatal("retired dial accepted")
		}
		if cached, fresh := lookup("cached"), lookup("fresh"); cached != "" || fresh != "" {
			t.Errorf("stale answers, switch=%d cached=%s fresh=%s", i, cached, fresh)
		}
		install()
		if lookup("cached") != []string{"", "192.0.2.11", "192.0.2.12"}[i] {
			t.Fatal("wrong member")
		}
	}
	if posts[0].Load() != 3 || posts[1].Load() != 1 || posts[2].Load() != 1 || dials.Load() != 3 {
		t.Fatal("unexpected stale relay use")
	}
	t.Logf("dials=%d posts=%d/%d/%d", dials.Load(), posts[0].Load(), posts[1].Load(), posts[2].Load())
}

func TestDNSClearWhileResolving(t *testing.T) {
	pc, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Close()
	e := newDNS()
	e.cfg = &dnsConfig{Cache: true, Capacity: 5, Plaintext: true, Primary: []string{"a"}, Servers: []dnsServer{{ID: "a", Enabled: true, Address: pc.LocalAddr().String(), Transport: "UDP", Route: "direct"}}}
	q := new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA)
	done := make(chan *dns.Msg, 1)
	go func() { done <- e.answer(q, "system") }()
	buf := make([]byte, 1232)
	pc.SetReadDeadline(time.Now().Add(time.Second))
	n, addr, err := pc.ReadFrom(buf)
	if err != nil {
		t.Fatal(err)
	}
	msg := new(dns.Msg)
	if msg.Unpack(buf[:n]) != nil {
		t.Fatal("invalid question")
	}
	e.mu.Lock()
	e.clearLocked()
	e.mu.Unlock()
	wire, _ := fixedDNS(msg, []string{"192.0.2.10"}, 30).Pack()
	pc.WriteTo(wire, addr)
	r := <-done
	if len(e.cache) > 0 || len(answerIPs(r)) > 0 {
		t.Fatal("late reply returned or cached after clear")
	}
}

func TestDNSCancelInFlight(t *testing.T) {
	for _, network := range []string{"udp", "tcp"} {
		t.Run(network, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			sent := make(chan struct{})
			release := make(chan struct{})
			srv := &dns.Server{Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
				close(sent)
				<-release
				w.WriteMsg(fixedDNS(q, []string{"192.0.2.10"}, 30))
			})}
			var address string
			var err error
			if network == "udp" {
				srv.PacketConn, err = net.ListenPacket("udp4", "127.0.0.1:0")
				if err != nil {
					t.Fatal(err)
				}
				address = srv.PacketConn.LocalAddr().String()
			} else {
				srv.Listener, err = net.Listen("tcp4", "127.0.0.1:0")
				if err != nil {
					t.Fatal(err)
				}
				address = srv.Listener.Addr().String()
			}
			go srv.ActivateAndServe()
			defer srv.Shutdown()
			defer close(release)
			done := make(chan *dns.Msg, 1)
			go func() {
				r, _ := (&dnsConfig{}).exchange(ctx, new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA), dnsServer{Address: address, Route: "direct", Transport: strings.ToUpper(network)}, nil)
				done <- r
			}()
			select {
			case <-sent:
			case <-time.After(time.Second):
				t.Fatal("query missing")
			}
			start := time.Now()
			cancel()
			select {
			case r := <-done:
				if r != nil {
					t.Fatal("published late reply")
				}
				t.Log("cancelled after one packet in", time.Since(start))
			case <-time.After(250 * time.Millisecond):
				t.Fatal("still blocked after cancellation")
			}
		})
	}
}

func TestDNSCancelProxyDial(t *testing.T) {
	dnsTestDirectory(t)
	started, stopped := make(chan struct{}), make(chan struct{})
	rt, _ := dnsTestRuntime(t, dnsTestProxy{dial: func(ctx context.Context) (C.Conn, error) {
		close(started)
		<-ctx.Done()
		close(stopped)
		return nil, ctx.Err()
	}})
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	done := make(chan struct{})
	go func() {
		defer close(done)
		dialViaCore(ctx, "192.0.2.12:853", "group", rt.dnsLinks.version, false, nil)
	}()
	select {
	case <-started:
	case <-ctx.Done():
		t.Fatal("no dial")
	}
	cancel()
	select {
	case <-stopped:
	case <-time.After(300 * time.Millisecond):
		t.Fatal("proxy dial orphaned")
	}
	<-done
}

func TestDNSSharedLookupCancellation(t *testing.T) {
	var calls atomic.Int32
	release := make(chan struct{})
	cancelCtx, cancel := context.WithCancel(t.Context())
	defer cancel()
	a := dnsPolicyServer(t, "a", func(q *dns.Msg) *dns.Msg {
		calls.Add(1)
		<-release
		return fixedDNS(q, []string{"192.0.2.12"}, 60)
	})
	e := newDNS()
	e.install(&dnsConfig{Servers: []dnsServer{a}, Primary: []string{"a"}, Cache: true, Capacity: 10, Plaintext: true, Record: true})
	start := func(ctx context.Context) <-chan *dns.Msg {
		done := make(chan *dns.Msg, 1)
		go func() { done <- e.answerContext(ctx, new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA), "rule") }()
		return done
	}
	one, two := start(cancelCtx), start(t.Context())
	deadline := time.Now().Add(time.Second)
	for {
		e.mu.Lock()
		task := e.pending.shared["rule|www.example.org|A"]
		ready := task != nil && task.users == 2
		e.mu.Unlock()
		if ready {
			break
		}
		if time.Now().After(deadline) {
			close(release)
			t.Fatal("no shared query")
		}
		time.Sleep(time.Millisecond)
	}
	cancel()
	select {
	case r := <-one:
		if r.Rcode != dns.RcodeServerFailure {
			t.Error("cancelled consumer got data")
		}
	case <-time.After(300 * time.Millisecond):
		t.Error("cancelled consumer blocked")
	}
	close(release)
	if r := <-two; len(answerIPs(r)) != 1 || calls.Load() != 1 || len(e.entries) != 1 || len(e.pending.shared) != 0 {
		t.Fatal("live consumer lost shared result or orphaned a query")
	}
}

func TestDNSRetireNetworkInFlight(t *testing.T) {
	started, release := make(chan struct{}), make(chan struct{})
	var count atomic.Int32
	a := dnsPolicyServer(t, "a", func(q *dns.Msg) *dns.Msg {
		if count.Add(1) == 1 {
			close(started)
			<-release
		}
		return fixedDNS(q, []string{"192.0.2.12"}, 60)
	})
	e := newDNS()
	c := dnsConfig{Servers: []dnsServer{a}, Primary: []string{"a"}, Cache: true, Capacity: 10, Plaintext: true, Record: true}
	e.install(&c)
	q := new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA)
	done := make(chan *dns.Msg, 1)
	go func() { done <- e.answer(q, "system") }()
	select {
	case <-started:
	case <-time.After(time.Second):
		close(release)
		t.Fatal("no query")
	}
	next := c
	next.Network = dnsNetwork{Protected: []string{"example.org"}}
	e.install(&next)
	select {
	case r := <-done:
		if r.Rcode != dns.RcodeServerFailure {
			t.Error("stale result")
		}
	case <-time.After(300 * time.Millisecond):
		t.Error("old lookup did not exit")
	}
	close(release)
	if len(e.entries) > 0 || len(e.cache) > 0 || e.answer(q, "system").Rcode != dns.RcodeServerFailure || count.Load() != 1 {
		t.Fatal("old network escaped into new configuration")
	}
	e.install(&c)
	if len(answerIPs(e.answer(q, "system"))) != 1 || count.Load() != 2 {
		t.Fatal("failed to recover after new network")
	}
}

func TestDNSColdSmartPolicy(t *testing.T) {
	for _, role := range []string{"system", "direct"} {
		t.Run(role, func(t *testing.T) {
			dnsTestDirectory(t)
			e, calls := dnsFixture(t)
			c := e.cfg
			var foreign atomic.Int32
			b := dnsPolicyServer(t, "foreign", func(q *dns.Msg) *dns.Msg { foreign.Add(1); return fixedDNS(q, []string{"192.0.2.19"}, 30) })
			c.Servers = append(c.Servers, b)
			c.Strategy, c.Foreign, c.ForeignWhenConnected = "smart", "foreign", true
			c.Domestic = []string{"a"}
			lookup := func(name string) string {
				return strings.Join(answerIPs(e.answer(new(dns.Msg).SetQuestion(name, dns.TypeA), role)), ",")
			}
			if lookup("warm.example.org.") != "192.0.2.42" || calls.Load() != 1 {
				t.Fatal("standalone policy unavailable")
			}
			d := dnsRelays{}
			if err := d.rotate(nil); err != nil {
				t.Fatal(err)
			}
			defer d.close()
			warm, cold := lookup("warm.example.org."), lookup("cold.example.org.")
			if warm != "" || cold != "" || calls.Load() != 1 || foreign.Load() != 0 {
				t.Fatalf("unacknowledged graph: warm answer=%t cold answer=%t default=%d foreign=%d", warm != "", cold != "", calls.Load(), foreign.Load())
			}
			if lookup("local.example.cn.") != "192.0.2.42" || calls.Load() != 2 {
				t.Fatal("independent domestic policy blocked")
			}
			next := *c
			next.Version = d.version
			next.Routes = map[string]string{"main": "Proxy"}
			e.install(&next)
			if lookup("warm.example.org.") != "192.0.2.19" || foreign.Load() != 1 || calls.Load() != 2 {
				t.Fatal("connected smart policy not used")
			}
		})
	}
}

func TestDNSDirectAdmissionInFlight(t *testing.T) {
	for _, phase := range []string{"answer", "retry", "bootstrap", "truncated"} {
		t.Run(phase, func(t *testing.T) {
			dnsTestDirectory(t)
			started, release := make(chan struct{}), make(chan struct{})
			var defaults, backups atomic.Int32
			a := dnsPolicyServer(t, "default", func(q *dns.Msg) *dns.Msg {
				if defaults.Add(1) == 1 && phase != "bootstrap" {
					close(started)
					<-release
				}
				if phase == "truncated" {
					r := new(dns.Msg).SetReply(q)
					r.Truncated = true
					return r
				}
				if phase == "retry" {
					return new(dns.Msg).SetRcode(q, dns.RcodeServerFailure)
				}
				return fixedDNS(q, []string{loopback}, 30)
			})
			b := dnsPolicyServer(t, "backup", func(q *dns.Msg) *dns.Msg {
				backups.Add(1)
				return fixedDNS(q, []string{loopback}, 30)
			})
			var tcp atomic.Int32
			if phase == "truncated" {
				listener, err := net.Listen("tcp4", a.Address)
				if err != nil {
					t.Fatal(err)
				}
				defer listener.Close()
				srv := &dns.Server{Listener: listener, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
					tcp.Add(1)
					_ = w.WriteMsg(fixedDNS(q, []string{loopback}, 30))
				})}
				go srv.ActivateAndServe()
				defer srv.Shutdown()
			}
			_, port, err := net.SplitHostPort(a.Address)
			if err != nil {
				t.Fatal(err)
			}
			a.Address = net.JoinHostPort("resolver.example.org", port)
			a.Bootstrap = "127.0.0.1 127.0.0.1"
			c := &dnsConfig{Strategy: "smart", ForeignWhenConnected: true, Foreign: "foreign", Primary: []string{"default"}, Fallback: "backup", Plaintext: true, Cache: true, Capacity: 4}
			expected := int32(1)
			if phase == "bootstrap" {
				expected = 0
				a.Bootstrap = ""
				c.Bootstrap = loopback
				c.bootstrapQuery = func(_ context.Context, q *dns.Msg, _ string) (*dns.Msg, error) {
					close(started)
					<-release
					return fixedDNS(q, []string{loopback}, 30), nil
				}
			}
			c.Servers = []dnsServer{a, b}
			e := newDNS()
			e.install(c)
			done := make(chan *dns.Msg, 1)
			go func() { done <- e.answer(new(dns.Msg).SetQuestion("pending.example.org.", dns.TypeA), "direct") }()
			select {
			case <-started:
			case <-time.After(2 * time.Second):
				close(release)
				t.Fatal("no in-flight lookup")
			}
			d := dnsRelays{}
			err = d.rotate(nil)
			close(release)
			if err != nil {
				t.Fatal(err)
			}
			defer d.close()
			r := <-done
			if r.Rcode != dns.RcodeServerFailure || len(e.cache) != 0 || defaults.Load() != expected || backups.Load() != 0 || tcp.Load() != 0 {
				t.Fatalf("retired query: rcode=%d cache=%d default=%d backup=%d tcp=%d", r.Rcode, len(e.cache), defaults.Load(), backups.Load(), tcp.Load())
			}
		})
	}
}

func TestDNSExplicitDirectDuringStartup(t *testing.T) {
	dnsTestDirectory(t)
	d := dnsRelays{}
	if err := d.rotate(nil); err != nil {
		t.Fatal(err)
	}
	defer d.close()
	e, calls := dnsFixture(t)
	var explicit atomic.Int32
	s := dnsPolicyServer(t, "explicit", func(q *dns.Msg) *dns.Msg {
		explicit.Add(1)
		return fixedDNS(q, []string{loopback}, 30)
	})
	c := e.cfg
	c.Servers = append(c.Servers, s)
	c.Strategy, c.Foreign, c.ForeignWhenConnected, c.Direct = "smart", "foreign", true, "explicit"
	l, err := serveLink("direct", e.handleCore("direct"))
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	direct := linkedResolver{role: "direct"}
	for _, host := range []string{"www.example.org", loopback} {
		ips, err := direct.LookupIPv4(t.Context(), host)
		if err != nil || len(ips) != 1 || !ips[0].IsLoopback() {
			t.Fatal("explicit direct failed")
		}
	}
	if calls.Load() != 0 || explicit.Load() != 1 {
		t.Fatal("unexpected DNS traffic for explicit or numeric direct")
	}
}

func TestDNSRuleAdmission(t *testing.T) {
	dnsTestDirectory(t)
	d := dnsRelays{}
	if err := d.rotate(nil); err != nil {
		t.Fatal(err)
	}
	defer d.close()
	cfg, _, code := runtimeConfig([]byte(`
mode: rule
port: 8888
rules:
  - IP-CIDR,192.0.2.0/24,DIRECT
  - IP-CIDR,192.0.2.0/24,DIRECT,no-resolve
  - SUB-RULE,(NETWORK,TCP),nested
  - OR,((NETWORK,UDP),(IP-CIDR,192.0.2.0/24)),DIRECT
  - MATCH,REJECT
sub-rules:
  nested:
    - IP-CIDR,192.0.2.0/24,DIRECT
`))
	if code != "" {
		t.Fatal(code)
	}
	defer closeProviders(cfg)
	cfg.guardDNS(d.version)
	match := func(index int, netw C.NetWork, resolve func(*C.Metadata)) string {
		m := &C.Metadata{Host: "www.example.org", NetWork: netw}
		ok, target := cfg.Rules[index].Match(m, C.RuleMatchHelper{ResolveIP: func() { resolve(m) }})
		if !ok {
			return "miss"
		}
		return target
	}
	success := func(m *C.Metadata) { m.DstIP = netip.MustParseAddr("192.0.2.12") }
	unexpected := func(*C.Metadata) { t.Error("unexpected lookup") }
	if match(0, C.TCP, success) != "DIRECT" {
		t.Fatal("disabled DNS changed native resolution")
	}
	l, err := serveLink("rule", func(*net.UnixConn) {})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	if match(1, C.TCP, unexpected) != "miss" || match(3, C.UDP, unexpected) != "DIRECT" {
		t.Fatal("no-resolve or short circuit changed")
	}
	for _, i := range []int{0, 2, 3} {
		if match(i, C.TCP, unexpected) != "REJECT" {
			t.Fatal("pending DNS allowed fallthrough")
		}
	}
	m := &C.Metadata{Host: "www.example.org", NetWork: C.TCP}
	success(m)
	if ok, target := cfg.Rules[0].Match(m, C.RuleMatchHelper{ResolveIP: func() {}}); !ok || target != "DIRECT" {
		t.Fatal("resolved IP blocked")
	}
	if !publishDNS(d.version) {
		t.Fatal("publish")
	}
	defer withdrawDNS()
	for _, i := range []int{0, 2, 3} {
		if match(i, C.TCP, success) != "DIRECT" || match(i, C.TCP, func(*C.Metadata) {}) != "miss" {
			t.Fatal("stable native semantics changed")
		}
	}
	if match(0, C.TCP, func(m *C.Metadata) {
		if !withdrawDNS() || !publishDNS(d.version) {
			t.Fatal("republish")
		}
		success(m)
	}) != "REJECT" {
		t.Fatal("same-graph network transition accepted stale address")
	}
	if match(0, C.TCP, func(*C.Metadata) {
		if err := d.rotate(nil); err != nil {
			t.Fatal(err)
		}
	}) != "REJECT" || match(0, C.TCP, unexpected) != "REJECT" {
		t.Fatal("graph transition allowed fallthrough")
	}
}
