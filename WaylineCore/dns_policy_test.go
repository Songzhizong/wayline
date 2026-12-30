package main

import (
	"context"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	native "github.com/metacubex/mihomo/dns"
	"github.com/miekg/dns"
)

func dnsPolicyServer(t *testing.T, id string, handle func(*dns.Msg) *dns.Msg) dnsServer {
	t.Helper()
	pc, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := &dns.Server{PacketConn: pc, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
		if r := handle(q); r != nil {
			w.WriteMsg(r)
		}
	})}
	go srv.ActivateAndServe()
	t.Cleanup(func() { srv.Shutdown(); pc.Close() })
	return dnsServer{ID: id, Name: id, Transport: "UDP", Address: pc.LocalAddr().String(), Route: "direct", Enabled: true}
}

func TestInstalledDNSRuleOrderAndReplacement(t *testing.T) {
	engine := newDNS()
	c := &dnsConfig{Rules: []dnsRule{
		{Enabled: true, Kind: "suffix", Domains: "a.example.org，B.Example.Org, c.example.org", Name: "first"},
		{Enabled: true, Kind: "glob", Domains: "*.example.org", Name: "second"},
	}}
	engine.install(c)
	old := engine.cfg
	c.Rules[0].Domains = "d.example.org"
	engine.install(c)
	if old.plan("b.example.org", "system").rule != "first" ||
		engine.cfg.plan("b.example.org", "system").rule != "second" ||
		engine.cfg.plan("d.example.org", "system").rule != "first" {
		t.Fatal("rule order or snapshot changed")
	}
}

func TestDNSPolicyNegativeAndFallback(t *testing.T) {
	for _, code := range []int{dns.RcodeNameError, dns.RcodeSuccess, dns.RcodeServerFailure, dns.RcodeRefused} {
		t.Run(dns.RcodeToString[code], func(t *testing.T) {
			var primary, backup atomic.Int32
			a := dnsPolicyServer(t, "a", func(q *dns.Msg) *dns.Msg { primary.Add(1); return new(dns.Msg).SetRcode(q, code) })
			b := dnsPolicyServer(t, "b", func(q *dns.Msg) *dns.Msg { backup.Add(1); return fixedDNS(q, []string{"192.0.2.12"}, 30) })
			c := dnsConfig{Plaintext: true, Servers: []dnsServer{a, b}, Rules: []dnsRule{
				{Name: "first", Domains: "example.org", Kind: "suffix", Server: "a", Backup: "b", Enabled: true},
				{Name: "second", Domains: "www.example.org", Kind: "exact", Server: "b", Enabled: true},
			}}
			cmd := dnsCommand{Kind: "A", Domain: "www.example.org", Config: c, Tests: []dnsServer{{ID: "policy"}}}
			row := cmd.probe()[0]
			negative := code == dns.RcodeSuccess || code == dns.RcodeNameError
			if row.Rule != "first" || row.BuiltinRule || primary.Load() != 1 {
				t.Fatal("first rule not applied")
			}
			if negative {
				if backup.Load() != 0 || row.Address != "" || row.Status != dns.RcodeToString[code] || len(row.Probe.Attempts) != 1 {
					t.Fatal("negative answer triggered fallback")
				}
			} else if backup.Load() != 1 || row.Address != "192.0.2.12" || len(row.Probe.Attempts) != 2 || row.Probe.Attempts[0].Code != code {
				t.Fatal("backup not used or no failure evidence")
			}
			// Even lazy native fallback sends ordinary negative answers to backup.
			r := native.NewResolver(native.Config{
				Main:     []native.NameServer{{Net: "udp", Addr: a.Address}},
				Fallback: []native.NameServer{{Net: "udp", Addr: b.Address}}, FallbackLazyQuery: true,
			})
			q := new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA)
			before := backup.Load()
			reply, err := r.ExchangeContext(t.Context(), q)
			if err != nil || len(answerIPs(reply)) != 1 || backup.Load()-before != 1 {
				t.Fatal("native fallback behavior changed", err)
			}
		})
	}
}

func TestDNSParallelTraceAndDeadline(t *testing.T) {
	sent := make(chan struct{}, 2)
	var calls, fast atomic.Int32
	a := dnsPolicyServer(t, "slow", func(q *dns.Msg) *dns.Msg { calls.Add(1); sent <- struct{}{}; return nil })
	b := dnsPolicyServer(t, "fast", func(q *dns.Msg) *dns.Msg {
		fast.Add(1)
		select {
		case <-sent:
		case <-time.After(time.Second):
			t.Error("not parallel")
		}
		return fixedDNS(q, []string{"192.0.2.12"}, 30)
	})
	c := dnsConfig{Primary: []string{"slow", "fast"}, Parallel: true, Plaintext: true, Servers: []dnsServer{a, b}}
	cmd := dnsCommand{Kind: "A", Domain: "www.example.org", Config: c, Tests: []dnsServer{{ID: "policy"}}}
	row := cmd.probe()[0]
	attempts := row.Probe.Attempts
	if row.MS >= 500 || row.Status != "NOERROR" || len(attempts) != 2 || attempts[0].Failure != "cancelled" || attempts[0].Connected || attempts[1].Failure != "" || !attempts[1].Connected {
		t.Fatalf("invalid parallel evidence %+v", attempts)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
	defer cancel()
	q := new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA)
	r, _ := c.upstream(ctx, q, dnsPlan{ids: []string{"slow"}, backup: "fast"}, nil)
	// A socket deadline can win the race with the context timer. Verify
	// the actual deadline and backup traffic independently of timer delivery.
	if r != nil || calls.Load() != 2 || fast.Load() != 1 || !dnsBudgetExpired(ctx) {
		t.Fatalf("budget: reply=%t slow=%d fast=%d expired=%t context=%v", r != nil, calls.Load(), fast.Load(), dnsBudgetExpired(ctx), ctx.Err())
	}
	if dnsAttempt != 5*time.Second || dnsQueryBudget != 12*time.Second {
		t.Fatal("budget changed")
	}
}

func TestDNSWithoutGlobalBootstrap(t *testing.T) {
	var calls atomic.Int32
	s := dnsPolicyServer(t, "primary", func(q *dns.Msg) *dns.Msg {
		calls.Add(1)
		return fixedDNS(q, []string{"192.0.2.12"}, 60)
	})
	_, port, err := net.SplitHostPort(s.Address)
	if err != nil {
		t.Fatal(err)
	}
	q := new(dns.Msg).SetQuestion("probe.example.org.", dns.TypeA)
	c := dnsConfig{}
	for i := range 2 {
		r, err := c.exchange(t.Context(), q, s, nil)
		if err != nil || len(answerIPs(r)) != 1 || calls.Load() != int32(i+1) {
			t.Fatal("fixed address did not reach upstream", err)
		}
		s.Address, s.Bootstrap = net.JoinHostPort("dns.example.org", port), loopback
	}
	s.Bootstrap = ""
	if r, err := c.exchange(t.Context(), q, s, nil); r != nil || classifyDNSFailure(err).kind != "bootstrap" || calls.Load() != 2 {
		t.Fatal("missing bootstrap did not fail at address resolution", err)
	}
}

func TestDNSProtectionPreflightAndBootstrap(t *testing.T) {
	// Even if protection fails, bootstrap answers must point only to our
	// own listener, never an unowned port or a documentation address.
	var calls, bootstrap, tcp atomic.Int32
	upstream := dnsPolicyServer(t, "local", func(q *dns.Msg) *dns.Msg {
		calls.Add(1)
		return fixedDNS(q, []string{loopback}, 30)
	})
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	server := &dns.Server{Listener: listener, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
		tcp.Add(1)
		// Force a backup attempt as well.
		_ = w.WriteMsg(new(dns.Msg).SetRcode(q, dns.RcodeServerFailure))
	})}
	go server.ActivateAndServe()
	defer server.Shutdown()
	_, port, err := net.SplitHostPort(listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	e := newDNS()
	c := &dnsConfig{Primary: []string{"local"}, Servers: []dnsServer{upstream}, Plaintext: true, Bootstrap: loopback}
	q := new(dns.Msg).SetQuestion("example.com.", dns.TypeA)
	c.Protected = "example.com"
	c.Hosts = []dnsHost{{Enabled: true, Name: "example.com", Addresses: loopback}}
	c.bootstrapQuery = func(ctx context.Context, m *dns.Msg, addr string) (*dns.Msg, error) {
		if addr != "127.0.0.1:53" {
			t.Error("unexpected bootstrap target")
			return nil, unavailable
		}
		bootstrap.Add(1)
		return plainDNS(ctx, m, upstream.Address)
	}
	e.install(c)
	current := func() bool { return true }
	if ips := c.serverIPs(t.Context(), "dns.example.org", "", current); len(ips) != 1 || ips[0] != loopback || bootstrap.Load() != 1 || calls.Load() != 1 {
		t.Fatal("bootstrap positive control did not reach fixture")
	}
	cfg := *c
	cfg.Servers = []dnsServer{
		{ID: "first", Address: net.JoinHostPort("DNS.EXAMPLE.COM.", port), Transport: "TCP", Enabled: true, Route: "direct"},
		{ID: "second", Address: net.JoinHostPort("backup.example.com", port), Transport: "TCP", Enabled: true, Route: "direct"},
	}
	// Verify both controlled endpoints with the same call, changing only protection.
	for _, protected := range []bool{false, true} {
		cfg.Protected = ""
		want := int32(2)
		if protected {
			cfg.Protected = c.Protected
			want = 0
		}
		calls.Store(0)
		bootstrap.Store(0)
		tcp.Store(0)
		r, _ := cfg.upstream(t.Context(), q, dnsPlan{ids: []string{"first"}, backup: "second"}, nil)
		if r != nil || bootstrap.Load() != want || calls.Load() != want || tcp.Load() != want {
			t.Fatalf("protected=%t bootstrap=%d UDP=%d TCP=%d", protected, bootstrap.Load(), calls.Load(), tcp.Load())
		}
	}
	if c.preflight(t.Context(), q) != nil || len(c.serverIPs(t.Context(), "DNS.EXAMPLE.COM.", "", current)) != 0 || bootstrap.Load() != 0 || calls.Load() != 0 {
		t.Fatal("protected preflight or bootstrap reached public pool")
	}
	c.Protected = ""
	c.Network.Conflict = true
	if c.preflight(t.Context(), q) != nil || e.answer(q, "system").Rcode != dns.RcodeServerFailure || calls.Load() != 0 {
		t.Fatal("conflicted network accepted")
	}
	c.Network.Conflict = false
	if c.preflight(t.Context(), q) == nil || calls.Load() != 1 {
		t.Fatal("hosts replaced pool preflight")
	}
	c.Learned = []string{"example.com"}
	e.install(c)
	if e.answer(q, "system").Rcode != dns.RcodeServerFailure || calls.Load() != 1 {
		t.Fatal("learned suffix lost")
	}
}

func TestDNSRoleIsolationAndDNSSEC(t *testing.T) {
	var calls, do, cd atomic.Int32
	a := dnsPolicyServer(t, "a", func(q *dns.Msg) *dns.Msg {
		calls.Add(1)
		if opt := q.IsEdns0(); opt != nil {
			if len(opt.Option) != 0 {
				t.Error("client subnet forwarded")
			}
			if opt.Do() {
				do.Add(1)
			}
		}
		if q.CheckingDisabled {
			cd.Add(1)
		}
		return fixedDNS(q, []string{"192.0.2.12"}, 120)
	})
	e := newDNS()
	c := &dnsConfig{Cache: true, Record: true, Capacity: 4, TTL: 30, Plaintext: true, Primary: []string{"a"}, Direct: "a", Node: "a", Servers: []dnsServer{a}}
	e.install(c)
	q := new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA)
	q.SetEdns0(1232, false)
	q.IsEdns0().Option = append(q.IsEdns0().Option, &dns.EDNS0_SUBNET{Code: dns.EDNS0SUBNET, Family: 1, SourceNetmask: 24, Address: net.ParseIP("192.0.2.0")})
	for _, role := range []string{"system", "node", "rule", "direct"} {
		for range 2 {
			if ttlOf(e.answer(q, role)) != 30 {
				t.Fatal("TTL cap")
			}
		}
	}
	if len(e.cache) != 4 || e.hits != 4 || calls.Load() != 4 || len(e.entries) != 8 || e.entries[2].Rule != "代理节点" || e.entries[6].Rule != "直连出口" {
		t.Fatal("role caches not independent")
	}
	q.IsEdns0().SetDo()
	e.answer(q, "system")
	q.IsEdns0().SetDo(false)
	q.CheckingDisabled = true
	e.answer(q, "system")
	if calls.Load() != 6 || do.Load() != 1 || cd.Load() != 1 {
		t.Fatal("DNSSEC request used ordinary cache")
	}
	nativeResolver := native.NewResolver(native.Config{Main: []native.NameServer{{Net: "udp", Addr: a.Address}}, CacheMaxSize: 0})
	ordinary := new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA)
	for i := range 2 {
		ordinary.CheckingDisabled = i == 1
		if _, err := nativeResolver.ExchangeContext(t.Context(), ordinary.Copy()); err != nil {
			t.Fatal(err)
		}
	}
	if calls.Load() != 7 || cd.Load() != 1 {
		t.Fatal("native zero-sized cache no longer coalesces flags")
	}
	for key, item := range e.cache {
		item.stored = time.Now().Add(-time.Minute)
		e.cache[key] = item
	}
	ordinary.CheckingDisabled = false
	e.answer(ordinary, "system")
	c.Cache = false
	e.install(c)
	for range 2 {
		e.answer(ordinary, "system")
	}
	if calls.Load() != 10 || len(e.cache) != 0 {
		t.Fatal("expiration or disable ignored")
	}
}

func TestDNSLinkedRolesAndECH(t *testing.T) {
	dnsTestDirectory(t)
	var sent atomic.Int32
	a := dnsPolicyServer(t, "node", func(q *dns.Msg) *dns.Msg {
		sent.Add(1)
		if q.Question[0].Name == "v6.example.org." || q.Question[0].Name == "v4.example.org." {
			ipv4 := q.Question[0].Name == "v4.example.org."
			if ipv4 != (q.Question[0].Qtype == dns.TypeA) {
				time.Sleep(15 * time.Millisecond)
				return new(dns.Msg).SetReply(q)
			}
		}
		return fixedDNS(q, []string{"192.0.2.12", "2001:db8::1"}, 60)
	})
	b := dnsPolicyServer(t, "rule", func(q *dns.Msg) *dns.Msg { return fixedDNS(q, []string{"192.0.2.13"}, 60) })
	e := newDNS()
	c := &dnsConfig{Plaintext: true, IPv6: true, Primary: []string{"rule"}, Node: "node", Servers: []dnsServer{a, b}}
	e.install(c)
	for _, role := range []string{"node", "rule"} {
		l, err := serveLink(role, e.handleCore(role))
		if err != nil {
			t.Fatal(err)
		}
		defer l.Close()
	}
	node := linkedResolver{role: "node"}
	old := resolver.DisableIPv6
	resolver.DisableIPv6 = false
	defer func() { resolver.DisableIPv6 = old }()
	ips, err := node.LookupIP(t.Context(), "www.example.org")
	if err != nil || len(ips) != 2 || ips[0].String() != "192.0.2.12" || !ips[1].Is6() || sent.Load() != 2 {
		t.Fatal("missing dual stack", err)
	}
	if _, err := node.ResolveECH(t.Context(), "www.example.org"); err == nil || sent.Load() != 2 {
		t.Fatal("linked ECH escaped")
	}
	for i, name := range []string{"v4.example.org", "v6.example.org"} {
		start := time.Now()
		ips, err := node.LookupIP(t.Context(), name)
		if err != nil || len(ips) != 1 || ips[0].Is4() != (i == 0) || time.Since(start) < 15*time.Millisecond {
			t.Fatal("single-stack lookup did not wait for both families")
		}
	}
	resolver.DisableIPv6 = true
	if ips, err := node.LookupIP(t.Context(), "www.example.org"); err != nil || len(ips) != 1 || sent.Load() != 7 {
		t.Fatal("IPv6 off")
	}
	if _, err := node.LookupIP(t.Context(), "192.0.2.12"); err != nil || sent.Load() != 7 {
		t.Fatal("numeric node looked up")
	}
	if ips, err := (linkedResolver{role: "rule"}).LookupIPv4(t.Context(), "www.example.org"); err != nil || ips[0].String() != "192.0.2.13" {
		t.Fatal("wrong role")
	}
}

func TestDNSProbeBudgets(t *testing.T) {
	// Slow addresses share the row budget, including an explicitly chosen
	// backup. A measurement of the same server only gets a single 5 s budget.
	var packets atomic.Int32
	slow := dnsPolicyServer(t, "a", func(*dns.Msg) *dns.Msg { packets.Add(1); return nil })
	_, port, _ := net.SplitHostPort(slow.Address)
	slow.Address = "dns.example.org:" + port
	slow.Bootstrap = "127.0.0.1 127.0.0.1"
	backup := slow
	backup.ID = "b"
	backup.Bootstrap = "127.0.0.1"
	config := dnsConfig{Plaintext: true, Servers: []dnsServer{slow, backup}, Primary: []string{"a"}, Fallback: "b"}
	measure := dnsCommand{Op: "measure", Domain: "example.com", Kind: "A", Config: config, Tests: []dnsServer{slow}}
	probe := dnsCommand{Op: "probe", Domain: "example.com", Kind: "A", Config: config, Tests: []dnsServer{{ID: "policy"}}}
	measured := make(chan dnsEntry, 1)
	go func() { measured <- measure.measure().Records[0] }()
	p, m := probe.probe()[0], <-measured
	if m.MS < 4900 || m.MS > 5800 || len(m.Probe.Attempts) != 1 || p.MS < 11900 || p.MS > 12800 || len(p.Probe.Attempts) != 3 || packets.Load() != 4 {
		t.Fatalf("wrong budgets measure=%d probe=%d packets=%d", m.MS, p.MS, packets.Load())
	}
	if m.Probe.Attempts[0].Failure != "budget" || p.Probe.Attempts[0].Failure != "timeout" || p.Probe.Attempts[2].Failure != "budget" {
		t.Fatalf("wrong budget evidence %+v %+v", m.Probe.Attempts, p.Probe.Attempts)
	}
	t.Logf("measure=%dms probe=%dms packets=%d", m.MS, p.MS, packets.Load())
}

func TestDNSExplicitServerIsNotACommand(t *testing.T) {
	for _, id := range []string{"baseline", "private", "policy"} {
		var calls atomic.Int32
		s := dnsPolicyServer(t, id, func(q *dns.Msg) *dns.Msg {
			calls.Add(1)
			return fixedDNS(q, []string{"192.0.2.12"}, 1)
		})
		cmd := dnsCommand{Domain: "example.com", Kind: "A", Tests: []dnsServer{s}}
		row := cmd.probe()[0]
		if calls.Load() != 1 || row.Route != "direct" || row.Probe.Policy || row.Address != "192.0.2.12" {
			t.Errorf("%s replaced explicit target, queries=%d", id, calls.Load())
		}
	}
}

func TestDNSProtectedZoneOnPhysicalTUNExit(t *testing.T) {
	e, public := dnsFixture(t)
	c := e.cfg
	c.Network = dnsNetwork{
		Protected: []string{"zone.example.org"},
		Zones:     map[string][]string{"zone.example.org": {"203.0.113.10"}, "example.org": {"192.0.2.12"}},
		LAN:       []string{"192.0.2.12"},
	}
	const name = "db.zone.example.org"
	if ips, ok := c.private(name); !ok || len(ips) != 1 || ips[0] != "203.0.113.10" {
		t.Fatal("standalone resolver lost its zone")
	}
	c.egress = &dnsExit{index: 1, valid: func() bool { return true }}
	if ips, ok := c.private(name); !ok || len(ips) != 0 {
		t.Fatal("scoped DNS would be sent over physical interface")
	}
	c.bootstrapQuery = func(context.Context, *dns.Msg, string) (*dns.Msg, error) {
		t.Fatal("scoped bootstrap escaped")
		return nil, unavailable
	}
	if len(c.serverIPs(t.Context(), name, "", func() bool { return true })) != 0 {
		t.Fatal("scoped bootstrap accepted")
	}
	for _, role := range []string{"rule", "node", "direct", "system"} {
		r := e.answer(new(dns.Msg).SetQuestion(name+".", dns.TypeA), role)
		if r.Rcode != dns.RcodeServerFailure || public.Load() != 0 {
			t.Fatal("protected query escaped", role)
		}
	}
	for _, local := range []string{"printer.lan", "host.example.org"} {
		if ips, ok := c.private(local); !ok || len(ips) != 1 || ips[0] != "192.0.2.12" {
			t.Fatal("ordinary LAN resolver changed")
		}
	}
}

func TestDNSPrimaryChildOfProtectedZone(t *testing.T) {
	const parent, child = "zone.example.org", "lab.zone.example.org"
	const name = "db." + child
	c := dnsConfig{egress: &dnsExit{index: 1, valid: func() bool { return true }}, Network: dnsNetwork{
		Zones: map[string][]string{parent: {"203.0.113.10"}, child: {"192.0.2.12"}},
		LAN:   []string{"192.0.2.12"}, Protected: []string{parent},
	}}
	var calls int
	c.bootstrapQuery = func(_ context.Context, q *dns.Msg, address string) (*dns.Msg, error) {
		calls++
		if address != "192.0.2.12:53" {
			t.Fatal("wrong bootstrap resolver")
		}
		return fixedDNS(q, []string{"192.0.2.99"}, 30), nil
	}
	lookup := func() []string { return c.serverIPs(t.Context(), name, "", func() bool { return true }) }
	if ips, ok := c.private(name); !ok || len(ips) != 0 || len(lookup()) != 0 {
		t.Fatal("unconfirmed child used the physical exit")
	}
	c.Network.LANZones = []string{child}
	if ips, ok := c.private(name); !ok || len(ips) != 1 || ips[0] != "192.0.2.12" {
		t.Fatal("primary child lost longest match")
	}
	if ips := lookup(); len(ips) != 1 || ips[0] != "192.0.2.99" || calls != 1 {
		t.Fatal("primary child bootstrap failed")
	}
	c.Network.Protected = append(c.Network.Protected, child)
	if ips, ok := c.private(name); !ok || len(ips) != 0 || len(lookup()) != 0 || calls != 1 {
		t.Fatal("equal protected zone must win")
	}
}
