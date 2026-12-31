package main

import (
	"crypto/x509"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/miekg/dns"
)

func TestDNSMeasurementOnlyUsesChosenRoute(t *testing.T) {
	engine, calls := dnsFixture(t)
	server := engine.cfg.Servers[0]
	server.ID = "policy"
	server.Route = "missing"
	cmd := dnsCommand{Op: "measure", Domain: "example.com", Kind: "A", Config: *engine.cfg, Tests: []dnsServer{server}}
	result := cmd.measure()
	if !result.OK || len(result.Records) != 1 || result.Records[0].Route != "missing" || result.Records[0].Probe.Attempts[0].Failure != "route" || calls.Load() != 0 {
		t.Fatal("unavailable route must never reach the default DNS server")
	}
	cmd.Tests[0].Route = "direct"
	result = cmd.measure()
	if !result.OK || len(result.Records) != 1 || result.Records[0].Status != "NOERROR" || calls.Load() != 1 {
		t.Fatal("explicit direct probe did not use the test server")
	}
	cmd.Config.Protected = "example.com"
	if cmd.measure().OK || calls.Load() != 1 {
		t.Fatal("protected name was queried")
	}
	cmd.Config.Protected = ""
	cmd.Tests = append(cmd.Tests, server)
	if cmd.measure().OK || calls.Load() != 1 {
		t.Fatal("worker accepted extra targets")
	}
}

// Match serveCore's two sibling sockets without ever consulting a real
// nameserver. Keep the Unix socket paths short even in a nested test.
func measurementSockets(t *testing.T, rt *localRuntime) {
	t.Helper()
	dir, err := os.MkdirTemp("", "wl-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	t.Setenv("WAYLINE_DNS_DIR", dir)
	var l *net.UnixListener
	if rt.delayOnly {
		l, err = serveLink("dial", rt.dnsDial)
	} else {
		main, node, direct := resolver.DefaultResolver, resolver.ProxyServerHostResolver, resolver.DirectHostResolver
		t.Cleanup(func() {
			resolver.DefaultResolver, resolver.ProxyServerHostResolver, resolver.DirectHostResolver = main, node, direct
		})
		l, err = linkDNS(rt)
	}
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close(); rt.dnsLinks.close() })
	if err := rt.dnsLinks.rotate(rt.active.Proxies); err != nil {
		t.Fatal(err)
	}
}

func measureDNSRoute(t *testing.T, rt *localRuntime, route, answer string, chain ...string) {
	t.Helper()
	cmd := dnsCommand{
		Op: "measure", Domain: "example.com", Kind: "A",
		Config: dnsConfig{Routes: map[string]string{"sample": route}, Version: rt.dnsLinks.version},
		Tests:  []dnsServer{{Transport: "TCP", Address: "127.0.0.1", Route: "sample"}},
	}
	result := cmd.measure()
	if !result.OK || len(result.Records) != 1 || len(result.Records[0].Probe.Attempts) != 1 {
		t.Fatal("expected a single DNS measurement")
	}
	row := result.Records[0]
	attempt := row.Probe.Attempts[0]
	if row.Address != answer || attempt.Connected != (answer != "") || !slices.Equal(attempt.Chain, chain) ||
		(answer == "" && attempt.Failure != "refused") || (answer != "" && row.Status != "NOERROR") {
		t.Fatalf("unexpected DNS response: chain=%v status=%s failure=%s", attempt.Chain, row.Status, attempt.Failure)
	}
}

// An automatic group is not a stateless adapter. Its real DialContext must
// remain authoritative even when a DNS measurement advances its strategy
// or activates native health checks. No Wayline selection is committed.
func TestDNSMeasurementAutomaticExit(t *testing.T) {
	for _, kind := range []string{"url-test", "fallback", "load-balance"} {
		t.Run(kind, func(t *testing.T) {
			a := newHealthExit(t, 204, "192.0.2.11")
			b := newHealthExit(t, 204, "192.0.2.12")
			rt := automaticRuntime(t, false, a, b, kind, "204")
			measurementSockets(t, rt)
			version := rt.dnsLinks.version
			p, q := rt.active.Proxies["A"], rt.active.Proxies["B"]
			measureDNSRoute(t, rt, "Pick", "192.0.2.11", "A", "Pick")
			if a.queries.Load() != 1 || b.queries.Load() != 0 || len(p.DelayHistory())+len(q.DelayHistory()) != 0 {
				t.Fatal("unexpected initial sample")
			}
			if kind != "load-balance" {
				checkNextExit(t, rt, "A", a)
				a.Close()
				measureDNSRoute(t, rt, "Pick", "")
				group := rt.active.Proxies["Pick"].Adapter().(outboundgroup.ProxyGroup)
				end := time.Now().Add(3 * time.Second)
				for len(p.ExtraDelayHistories()[healthURL].History) == 0 || len(q.ExtraDelayHistories()[healthURL].History) == 0 || group.Now() != "B" {
					if time.Now().After(end) {
						t.Fatal("native health task did not change exit")
					}
					time.Sleep(time.Millisecond)
				}
				if p.AliveForTestUrl(healthURL) || !q.AliveForTestUrl(healthURL) || b.heads.Load() != 1 ||
					len(p.DelayHistory()) != 1 || len(q.DelayHistory()) != 1 || b.queries.Load() != 0 {
					t.Fatal("unexpected health check or implicit fallback")
				}
				measureDNSRoute(t, rt, "Pick", "192.0.2.12", "B", "Pick")
			} else if a.heads.Load()+b.heads.Load() != 0 {
				t.Fatal("round robin unexpectedly tested health")
			}
			checkNextExit(t, rt, "B", b)
			if rt.generation != 1 || version != rt.dnsLinks.version || !currentDNSVersion(version) {
				t.Fatal("measurement changed the published graph")
			}
			t.Logf("DNS=%d/%d health HEAD=%d/%d history=%d/%d next=B", a.queries.Load(), b.queries.Load(), a.heads.Load(), b.heads.Load(), len(p.DelayHistory()), len(q.DelayHistory()))
		})
	}
}

// Both the node resolver and the simulated system resolver return only
// loopback. Count which one actually receives each hostname question.
func TestDNSMeasurementNodeResolver(t *testing.T) {
	for _, temporary := range []bool{false, true} {
		t.Run(fmt.Sprintf("temporary=%t", temporary), func(t *testing.T) {
			peer := newHealthExit(t, 204, "192.0.2.12")
			cfg := delayPlan(t, fmt.Sprintf(`
proxies:
  - {name: A, type: http, server: node.example.org, port: %d}
  - {name: B, type: http, server: 127.0.0.1, port: %d}
`, peer.port, peer.port))
			rt := delayRuntime(t, temporary, cfg)
			original, originalNode, ipv6 := resolver.SystemResolver, resolver.ProxyServerHostResolver, resolver.DisableIPv6
			t.Cleanup(func() {
				resolver.SystemResolver, resolver.ProxyServerHostResolver, resolver.DisableIPv6 = original, originalNode, ipv6
			})
			resolver.DisableIPv6 = true
			resolver.ProxyServerHostResolver = nil
			resolver.SystemResolver = linkedResolver{original, "system"}
			measurementSockets(t, rt)
			var node, system atomic.Int32
			for role, counter := range map[string]*atomic.Int32{"node": &node, "system": &system} {
				l, err := serveLink(role, func(c *net.UnixConn) {
					stream := &dns.Conn{Conn: c}
					q, err := stream.ReadMsg()
					if err != nil || len(q.Question) != 1 || q.Question[0].Name != "node.example.org." || q.Question[0].Qtype != dns.TypeA {
						t.Error("unexpected bootstrap question")
						return
					}
					counter.Add(1)
					stream.WriteMsg(fixedDNS(q, []string{"127.0.0.1"}, 30))
				})
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { l.Close() })
			}
			for _, name := range []string{"A", "B"} {
				if measureDelay(t.Context(), rt, name, healthURL) != 200 {
					t.Fatal("manual sample failed")
				}
				measureDNSRoute(t, rt, name, "192.0.2.12", name)
				if len(rt.active.Proxies[name].DelayHistory()) != 0 {
					t.Fatal("manual measurement changed health")
				}
			}
			t.Logf("node=%d simulated-system=%d HEAD=%d DNS=%d", node.Load(), system.Load(), peer.heads.Load(), peer.queries.Load())
			wantNode := int32(2)
			if temporary {
				wantNode = 0
			}
			if node.Load() != wantNode || system.Load() != 2-wantNode || peer.heads.Load() != 2 || peer.queries.Load() != 2 {
				t.Fatal("wrong resolver or unexpected extra request")
			}
		})
	}
}

func TestDNSMeasurementPrivateGroup(t *testing.T) {
	a := newHealthExit(t, 204, "192.0.2.11")
	b := newHealthExit(t, 204, "192.0.2.12")
	rt := automaticRuntime(t, false, a, b, "url-test", "204")
	measurementSockets(t, rt)
	version := rt.dnsLinks.version
	for _, chosen := range []string{"wl_auto", "wl_b"} {
		payload := fmt.Sprintf(`
- {name: wl_a, type: http, server: 127.0.0.1, port: %d}
- {name: wl_b, type: http, server: 127.0.0.1, port: %d}
- {name: wl_auto, type: url-test, proxies: [wl_a, wl_b], url: '%s', empty-fallback: REJECT}
- {name: wl_pick, type: select, proxies: [wl_auto, wl_b], default-selected: %s, empty-fallback: REJECT}
`, a.port, b.port, healthURL, chosen)
		path, proxy, err := rt.parseDNSPath(t.Context(), []byte(payload))
		if err != nil {
			t.Fatal(err)
		}
		cmd := dnsCommand{Op: "measure", Domain: "example.com", Kind: "A",
			Config: dnsConfig{Routes: map[string]string{"sample": proxy.Name()}, Version: version, proxies: path.nodes},
			Tests:  []dnsServer{{Transport: "TCP", Address: "127.0.0.1", Route: "sample"}}}
		result := cmd.measure()
		path.close()
		want := "192.0.2.11"
		if chosen == "wl_b" {
			want = "192.0.2.12"
		}
		if !result.OK || len(result.Records) != 1 || result.Records[0].Address != want {
			t.Fatalf("private route %s: %+v", chosen, result)
		}
	}
	if a.queries.Load() != 1 || b.queries.Load() != 1 || rt.active.Proxies["wl_pick"] != nil || version != rt.dnsLinks.version {
		t.Fatal("unexpected route or live change")
	}
	for _, bad := range []string{
		"- {name: wl_pick, type: select, proxies: [A], empty-fallback: REJECT}",
		"- {name: wl_exit, type: http, server: 127.0.0.1, port: 1234, dialer-proxy: B}",
	} {
		if path, _, err := rt.parseDNSPath(t.Context(), []byte(bad)); err == nil {
			path.close()
			t.Fatal("used a live dependency")
		}
	}
}

// A DoH POST must cross the selected CONNECT relay in both measurement modes.
// Only the test server can receive the forwarded bytes.
func TestDNSMeasurementPersonalDoH(t *testing.T) {
	var posts, connects atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, err := io.ReadAll(r.Body)
		q := new(dns.Msg)
		if err != nil || q.Unpack(b) != nil || r.Method != "POST" {
			t.Error("invalid DoH request")
			return
		}
		posts.Add(1)
		wire, _ := fixedDNS(q, []string{"192.0.2.35"}, 60).Pack()
		w.Header().Set("Content-Type", "application/dns-message")
		w.Write(wire)
	}))
	defer server.Close()
	addr := server.Listener.Addr().String()
	relay := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect || r.Host != addr {
			t.Error("unexpected CONNECT")
			return
		}
		peer, err := net.DialTimeout("tcp", addr, time.Second)
		if err != nil {
			t.Error(err)
			return
		}
		defer peer.Close()
		conn, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.Close()
		connects.Add(1)
		conn.SetDeadline(time.Now().Add(5 * time.Second))
		peer.SetDeadline(time.Now().Add(5 * time.Second))
		rw.WriteString("HTTP/1.1 200 OK\r\n\r\n")
		rw.Flush()
		go func() { io.Copy(peer, rw); peer.Close() }()
		io.Copy(conn, peer)
	}))
	defer relay.Close()
	port := relay.Listener.Addr().(*net.TCPAddr).Port
	nodes := fmt.Sprintf("- {name: wl_server, type: http, server: 127.0.0.1, port: %d}\n", port)
	group := "- {name: wl_group, type: select, proxies: [REJECT, wl_server], default-selected: wl_server, empty-fallback: REJECT}\n"
	rt := delayRuntime(t, true, delayPlan(t, "proxies:\n"+nodes+"proxy-groups:\n"+group))
	if code := rt.active.applyChoices(); code != "" {
		t.Fatal(code)
	}
	measurementSockets(t, rt)
	roots := x509.NewCertPool()
	roots.AddCert(server.Certificate())
	const route = "group:personal:sample"
	cmd := dnsCommand{Op: "measure", Domain: "example.com", Kind: "A",
		Config: dnsConfig{Routes: map[string]string{route: "wl_group"}, Version: rt.dnsLinks.version},
		Tests:  []dnsServer{{Transport: "DoH", Address: server.URL + "/dns-query", Route: route, roots: roots}}}
	check := func() {
		result := cmd.measure()
		if !result.OK || len(result.Records) != 1 || result.Records[0].Address != "192.0.2.35" {
			t.Fatalf("DoH failed: %+v connects %d posts %d", result, connects.Load(), posts.Load())
		}
	}
	check()
	path, _, err := rt.parseDNSPath(t.Context(), []byte(nodes+group))
	if err != nil {
		t.Fatal(err)
	}
	defer path.close()
	cmd.Config.proxies = path.nodes
	check()
	if connects.Load() != 2 || posts.Load() != 2 {
		t.Fatal("DoH did not follow personal group")
	}
}
