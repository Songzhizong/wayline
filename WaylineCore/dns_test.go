package main

import (
	"context"
	"crypto/x509"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	mdns "github.com/metacubex/mihomo/dns"
	"github.com/miekg/dns"
)

func dnsFixture(t *testing.T) (*dnsEngine, *atomic.Int32) {
	t.Helper()
	pc, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	calls := new(atomic.Int32)
	server := &dns.Server{PacketConn: pc, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, m *dns.Msg) {
		calls.Add(1)
		w.WriteMsg(fixedDNS(m, []string{"192.0.2.42"}, 300))
	})}
	go server.ActivateAndServe()
	t.Cleanup(func() { server.Shutdown(); pc.Close() })
	e := newDNS()
	e.cfg = &dnsConfig{Primary: []string{"a"}, Plaintext: true, Cache: true, Capacity: 10, TTL: 60,
		Servers: []dnsServer{{ID: "a", Transport: "UDP", Address: pc.LocalAddr().String(), Route: "direct", Enabled: true}}}
	return e, calls
}

func TestDNSPrivateNeverFallsBack(t *testing.T) {
	e, calls := dnsFixture(t)
	c := e.cfg
	c.Protected = "corp.example"
	c.VPNDNS = "127.0.0.1"
	c.Learned = []string{"remembered.example"}
	c.Network.Zones = map[string][]string{"office.example": {}, "dev.office.example": {"10.8.0.2"}}
	c.Rules = []dnsRule{{Enabled: true, Kind: "suffix", Domains: "example", Server: "a"}}
	c.Hosts = []dnsHost{{Enabled: true, Name: "www.corp.example", Addresses: "192.0.2.9"}}
	if ips, ok := c.private("db.dev.office.example"); !ok || len(ips) != 1 || ips[0] != "10.8.0.2" {
		t.Fatal("wrong supplemental resolver")
	}
	for _, name := range []string{"www.corp.example", "office.example", "private.remembered.example", "printer.local", "printer", "home.arpa"} {
		for _, role := range []string{"system", "node", "direct", "rule"} {
			m := new(dns.Msg).SetQuestion(dns.Fqdn(name), dns.TypeA)
			if r := e.answer(m, role); r.Rcode != dns.RcodeServerFailure {
				t.Fatal("private query escaped", name, role)
			}
		}
		cmd := dnsCommand{Config: *c, Domain: name, Kind: "A", Tests: c.Servers}
		if rows := cmd.probe(); len(rows) != 1 || rows[0].Rule != "内网保护" {
			t.Fatal("private probe escaped")
		}
	}
	if calls.Load() != 0 {
		t.Fatal("leak to public upstream")
	}
	if r := e.answer(new(dns.Msg).SetQuestion("notcorp.example.", dns.TypeA), "system"); r.Rcode != 0 || calls.Load() != 1 {
		t.Fatal("suffix boundary")
	}
}
func TestDNSPolicyCacheAndHosts(t *testing.T) {
	e, calls := dnsFixture(t)
	q := new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA)
	for i := 0; i < 2; i++ {
		q.Id++
		r := e.answer(q, "system")
		if !validReply(q, r) || ttlOf(r) > 60 || len(answerIPs(r)) != 1 {
			t.Fatal("bad reply")
		}
	}
	if e.hits != 1 || calls.Load() != 1 || len(e.entries) != 0 {
		t.Fatal("cache or privacy")
	}
	e.recordLocked(true)
	e.answer(q, "system")
	if len(e.entries) != 1 || !e.entries[0].Hit {
		t.Fatal("enabling recording cleared cache")
	}
	e.recordLocked(false)
	e.answer(q, "system")
	if len(e.entries) != 0 || e.hits != 3 || calls.Load() != 1 {
		t.Fatal("recording changed cache or retained history")
	}
	e.recordLocked(true)
	e.cfg.Hosts = []dnsHost{{Name: "test.example.org", Enabled: true, Addresses: "192.0.2.5", Expiry: float64(time.Now().Unix() + 30)}}
	q.SetQuestion("test.example.org.", dns.TypeA)
	if got := answerIPs(e.answer(q, "system")); len(got) != 1 || got[0] != "192.0.2.5" {
		t.Fatal("hosts")
	}
	e.cfg.Hosts[0].Expiry = 1
	if got := answerIPs(e.answer(q, "system")); len(got) != 1 || got[0] != "192.0.2.42" || len(e.entries) != 2 {
		t.Fatal("expired")
	}
}
func TestDNSNoSilentDirect(t *testing.T) {
	e, calls := dnsFixture(t)
	e.cfg.Servers[0].Route = "missing"
	q := new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA)
	if e.answer(q, "system").Rcode != dns.RcodeServerFailure {
		t.Fatal("missing route")
	}
	e.cfg.Servers[0].Route = "direct"
	e.cfg.Strategy = "secure"
	if e.answer(q, "system").Rcode != dns.RcodeServerFailure || calls.Load() != 0 {
		t.Fatal("plaintext fallback")
	}
	e.cfg.Servers[0].Transport = "DoH"
	e.cfg.Rules = []dnsRule{{Enabled: true, Kind: "glob", Name: "first", Domains: "*.example.org", Server: "a", Route: "missing"}, {Enabled: true, Kind: "suffix", Name: "second", Domains: "example.org", Server: "a"}}
	if plan := e.cfg.plan("www.example.org", "system"); plan.rule != "first" || plan.route != "missing" {
		t.Fatal("rule order")
	}
	if s, ok := e.cfg.pick("a", "missing"); ok || s.Route == "direct" {
		t.Fatal("missing outlet")
	}
}
func TestDNSLoopbackTCPUDPAndCore(t *testing.T) {
	dir, err := os.MkdirTemp("/private/tmp", "wld-test-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	t.Setenv("WAYLINE_DNS_DIR", dir)
	e, _ := dnsFixture(t)
	e.canary = "check.example"
	e.cfg.Canary = e.canary
	port, stop, err := e.start()
	defer stop()
	if err != nil || port < 1024 {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	l := linkedResolver{role: "rule"}
	if !l.Invalid() {
		t.Fatal("not active")
	}
	ips, err := l.LookupIPv4(ctx, "www.example.org")
	if err != nil || len(ips) != 1 || ips[0].String() != "192.0.2.42" {
		t.Fatal("core link", err)
	}
}

func TestDNSSmartPolicyUsesLivePrimary(t *testing.T) {
	c := dnsConfig{Strategy: "smart", Primary: []string{"local"}, Domestic: []string{"cn"}, Foreign: "foreign", ForeignWhenConnected: true}
	if p := c.plan("www.example.org", "system"); p.ids[0] != "local" {
		t.Fatal("missing standalone policy")
	}
	c.Routes = map[string]string{"main": "live"}
	if p := c.plan("www.example.org", "system"); p.ids[0] != "foreign" || p.customRule {
		t.Fatal("missing foreign resolver")
	}
	if p := c.plan("example.cn", "system"); p.ids[0] != "cn" {
		t.Fatal("domestic pool bypassed")
	}
	c.Rules = []dnsRule{{Name: "其他域名", Enabled: true, Server: "special", Kind: "suffix", Domains: "example.org"}}
	c.Routes = nil
	if p := c.plan("www.example.org", "system"); p.ids[0] != "special" || !p.customRule {
		t.Fatal("explicit rule overridden")
	}
}

func TestDNSNumericProxyNeedsNoResolver(t *testing.T) {
	t.Setenv("WAYLINE_DNS_DIR", t.TempDir())
	l := linkedResolver{role: "node"}
	ctx := context.Background()
	ips, err := l.LookupIP(ctx, "127.0.0.1")
	if err != nil || len(ips) != 1 || ips[0].String() != "127.0.0.1" {
		t.Fatal("numeric proxy sent to DNS", err)
	}
	ips, err = l.LookupIPv6(ctx, "2001:db8::1")
	if err != nil || len(ips) != 1 || ips[0].String() != "2001:db8::1" {
		t.Fatal("IPv6 proxy sent to DNS", err)
	}
	if _, err = l.LookupIPv6(ctx, "::ffff:192.0.2.1"); err == nil {
		t.Fatal("wrong address family")
	}
}

func TestDNSDoHReuseAndConcurrentIDs(t *testing.T) {
	var requests, connections atomic.Int32
	release := make(chan struct{})
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 {
			t.Error("HTTP/2 disabled")
		}
		data, err := io.ReadAll(r.Body)
		m := new(dns.Msg)
		if err != nil || m.Unpack(data) != nil {
			t.Error("invalid query")
			return
		}
		if requests.Add(1) == 1 {
			select {
			case <-release:
			case <-r.Context().Done():
				return
			}
		}
		wire, err := fixedDNS(m, []string{"192.0.2.7"}, 60).Pack()
		if err != nil {
			t.Error(err)
			return
		}
		w.Header().Set("Content-Type", "application/dns-message")
		w.Write(wire)
	}))
	srv.Config.ConnState = func(_ net.Conn, state http.ConnState) {
		if state == http.StateNew {
			connections.Add(1)
		}
	}
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()
	p := &dohPool{}
	defer p.close()
	key := dohKey{"127.0.0.1", strings.TrimPrefix(srv.URL, "https://"), "direct"}
	roots := x509.NewCertPool()
	roots.AddCert(srv.Certificate())
	e := newDNS()
	e.cfg = &dnsConfig{pool: p, Cache: true, Capacity: 20, Primary: []string{"a"}, Servers: []dnsServer{{roots: roots, ID: "a", Address: srv.URL + "/dns-query", Route: "direct", Enabled: true, Transport: "DoH"}}}
	const count = 12
	done := make(chan bool, count)
	for i := range count {
		go func() {
			q := new(dns.Msg).SetQuestion("www.example.org.", dns.TypeA)
			q.Id = uint16(i)
			r := e.answer(q, "system")
			done <- validReply(q, r) && len(answerIPs(r)) == 1
		}()
	}
	deadline := time.Now().Add(time.Second)
	for len(e.gate) < count && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	close(release)
	for range count {
		if !<-done {
			t.Fatal("shared response corrupted")
		}
	}
	tr := p.transport(key, roots, nil)
	if p.transport(dohKey{key.host, key.address, "second"}, nil, nil) == tr {
		t.Fatal("route boundary")
	}
	if p.transport(dohKey{key.host, "127.0.0.1:1", key.route}, nil, nil) == tr {
		t.Fatal("pin boundary")
	}
	if requests.Load() != 1 {
		t.Fatal("duplicate upstream queries", requests.Load())
	}
	q := new(dns.Msg).SetQuestion("other.example.org.", dns.TypeA)
	if len(answerIPs(e.answer(q, "system"))) != 1 || requests.Load() != 2 || connections.Load() != 1 {
		t.Fatal("DoH connection not reused")
	}
}

func TestDNSSubscriptionNode(t *testing.T) {
	previous := resolver.ProxyServerHostResolver
	defer func() { resolver.ProxyServerHostResolver = previous }()
	resolver.ProxyServerHostResolver = nil
	serve := func(answer string) (string, *atomic.Int32) {
		l, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		count := new(atomic.Int32)
		srv := &dns.Server{Listener: l, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
			if q.Question[0].Name != "entry.example.org." {
				t.Error("non-entry query")
			}
			count.Add(1)
			w.WriteMsg(fixedDNS(q, []string{answer}, 60))
		})}
		go srv.ActivateAndServe()
		t.Cleanup(func() { srv.Shutdown(); l.Close() })
		return l.Addr().String(), count
	}
	good, calls := serve("127.0.0.1")
	empty, other := serve("")
	peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "CONNECT" || r.Host != "target.example.org:443" {
			t.Error("unexpected destination")
		}
		w.WriteHeader(200)
	}))
	defer peer.Close()
	item := func(server string) string {
		return fmt.Sprintf("- {name: wl_node, type: http, server: entry.example.org, port: %d, wayline-node-dns: {host: entry.example.org, servers: ['tcp://%s']}}\n", peer.Listener.Addr().(*net.TCPAddr).Port, server)
	}
	cfg, err := parseOffline([]byte("proxies:\n" + item(good) + "rules: ['MATCH,wl_node']\n"))
	if err != nil {
		t.Fatal(err)
	}
	proxy := cfg.Proxies["wl_node"]
	defer proxy.Close()
	dial := func(p C.Proxy) bool {
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		defer cancel()
		c, err := p.DialContext(ctx, &C.Metadata{Host: "target.example.org", DstPort: 443, NetWork: C.TCP})
		if err != nil {
			t.Log(err)
			return false
		}
		c.Close()
		return true
	}
	if calls.Load() != 0 || !dial(proxy) || calls.Load() == 0 {
		t.Fatal("expected lazy node resolution")
	}
	dir := poolDirectory(t, "Providers")
	for _, key := range []string{"server", "SERVER"} {
		data := fmt.Sprintf("proxies: [{name: A, type: http, %s: entry.example.org, port: %d}]", key, peer.Listener.Addr().(*net.TCPAddr).Port)
		if err := os.WriteFile(filepath.Join(dir, "entry.yaml"), []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		pool, ok := loadPool(t, fmt.Sprintf("type: file, wayline-directory: %q, path: entry.yaml, wayline-node-policy: {'*.example.org': ['tcp://%s']}", dir, good), true)
		before := calls.Load()
		if !ok || !dial(pool.Proxies["Main"]) || calls.Load() == before {
			t.Fatal(key, "provider node did not use the subscription resolver")
		}
	}
	t.Run("HTTP fallback response cache and update", func(t *testing.T) {
		var hits atomic.Int32
		row := fmt.Sprintf("{name: A, type: http, server: entry.example.org, port: %d}", peer.Listener.Addr().(*net.TCPAddr).Port)
		feed := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			n := hits.Add(1)
			if n == 1 {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
			fmt.Fprintf(w, "proxies: [%s] # %d", row, n)
		}))
		defer feed.Close()
		fields := fmt.Sprintf("type: http, url: %q, wayline-directory: %q, payload: [%s], wayline-node-policy: {'*.example.org': ['tcp://%s']}", feed.URL, poolDirectory(t, "ProviderCache"), row, good)
		check := func(pool *runtimePlan, want int32) {
			t.Helper()
			before := calls.Load()
			if hits.Load() != want || !dial(pool.Proxies["Main"]) || calls.Load() <= before {
				t.Fatal("missing subscription DNS or unexpected HTTP requests", want, hits.Load())
			}
		}
		pool, _ := loadPool(t, fields, true)
		check(pool, 1)
		if err := pool.Providers[testPool].Update(); err != nil {
			t.Fatal(err)
		}
		check(pool, 2)
		cached, _ := loadPool(t, fields, false)
		check(cached, 2)
		if err := cached.Providers[testPool].Update(); err != nil {
			t.Fatal(err)
		}
		check(cached, 3)
	})
	rt := new(localRuntime)
	for _, addr := range []string{empty, good} {
		path, err := rt.parsePath(t.Context(), "wl_node", []byte(item(addr)))
		if err != nil {
			t.Fatal(err)
		}
		ok := dial(path.nodes["wl_node"])
		path.close()
		if ok != (addr == good) {
			t.Fatal("measurement crossed resolver scopes")
		}
	}
	t.Run("service selection keeps each source resolver", func(t *testing.T) {
		peer := mockConnect(t, "wl_node", 204, "")
		peer.def["server"] = "entry.example.org"
		runtime := selectionRuntime(t)
		spec := selectionSpec("wl_node", "http://127.0.0.1:9/")
		for _, server := range []string{good, empty, good} {
			first, second := calls.Load(), other.Load()
			peer.def["wayline-node-dns"] = map[string]any{"host": "entry.example.org", "servers": []string{"tcp://" + server}}
			answer := runtime.runComparison(t.Context(), spec, rows(peer.def), nil)
			if server == good {
				if answer.Code != 204 || calls.Load() <= first || other.Load() != second {
					t.Fatal("missing source DNS or unexpected fallback")
				}
			} else if answer.Code != 0 || other.Load() <= second || calls.Load() != first {
				t.Fatal("cross-source DNS fallback")
			}
		}
		if peer.hits.Load() != 2 {
			t.Fatal("incorrect service request count")
		}
	})
	ss := strings.Replace(item(good), "type: http", "type: ss, cipher: aes-128-gcm, password: fixture, udp: true", 1)
	path, err := rt.parsePath(t.Context(), "wl_node", []byte(ss))
	if err != nil {
		t.Fatal(err)
	}
	defer path.close()
	beforeUDP := calls.Load()
	pc, err := path.nodes["wl_node"].ListenPacketContext(t.Context(), &C.Metadata{NetWork: C.UDP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: 1234})
	if err != nil {
		t.Fatal(err)
	}
	pc.Close()
	if calls.Load() == beforeUDP {
		t.Fatal("Shadowsocks UDP bypassed node resolver")
	}
	before := other.Load()
	resolver.ProxyServerHostResolver = mdns.NewResolver(mdns.Config{Main: []mdns.NameServer{{Net: "tcp", Addr: empty}}}).Resolver
	if dial(proxy) || other.Load() == before {
		t.Fatal("cached answer bypassed user DNS")
	}
	resolver.ProxyServerHostResolver = nil
	if !dial(proxy) {
		t.Fatal("subscription policy not restored")
	}
}
