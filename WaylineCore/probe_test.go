package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/component/ca"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/component/trie"
	mdns "github.com/metacubex/mihomo/dns"
	"github.com/metacubex/mihomo/tunnel"
	D "github.com/miekg/dns"
)

func TestWarmSampleTimeout(t *testing.T) {
	old := adapter.UnifiedDelay.Load()
	adapter.UnifiedDelay.Store(true)
	defer adapter.UnifiedDelay.Store(old)
	var n atomic.Int32
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if n.Add(1) == 2 {
			<-r.Context().Done()
			return
		}
		time.Sleep(30 * time.Millisecond)
		w.WriteHeader(204)
	}))
	defer target.Close()
	cfg, _, _ := runtimeConfig([]byte("mode: rule\nport: 7890\nrules: ['MATCH,DIRECT']\n"))
	ctx, cancel := context.WithTimeout(context.Background(), 400*time.Millisecond)
	defer cancel()
	ms, err := measureDelay(&probeAttempt{ctx: ctx, cfg: cfg}, cfg.Proxies["DIRECT"], target.URL)
	if err != nil || n.Load() != 2 || ms < 25 || ms >= 300 || ctx.Err() == nil {
		t.Fatalf("delay=%d, samples=%d, err=%v", ms, n.Load(), err)
	}
}

// Both addresses are loopback. They share a port and node identity, but
// respond independently to CONNECT and the HTTP request inside the tunnel.
func TestProbeEntryRetry(t *testing.T) {
	first, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	defer first.Close()
	port := first.Addr().(*net.TCPAddr).Port
	second, e := net.Listen("tcp6", net.JoinHostPort("::1", strconv.Itoa(port)))
	if e != nil {
		t.Fatal(e)
	}
	defer second.Close()
	var reject, failedHandshake atomic.Bool
	var hits [2]atomic.Int32
	serve := func(i int, l net.Listener) {
		s := http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != "CONNECT" {
				t.Error("expected CONNECT")
				return
			}
			c, rw, _ := w.(http.Hijacker).Hijack()
			defer c.Close()
			c.SetDeadline(time.Now().Add(4 * time.Second))
			if failedHandshake.Load() && i == 0 {
				hits[i].Add(1)
				fmt.Fprint(rw, "HTTP/1.1 502 Unavailable\r\nContent-Length: 0\r\n\r\n")
				rw.Flush()
				return
			}
			fmt.Fprint(rw, "HTTP/1.1 200 OK\r\n\r\n")
			rw.Flush()
			request, err := http.ReadRequest(rw.Reader)
			if err != nil {
				return
			}
			hits[i].Add(1)
			if i == 0 && !reject.Load() {
				_, _ = io.Copy(io.Discard, c)
				return
			}
			if request.URL.Path == "/redirect" || request.URL.Path == "/blocked" {
				location := "/204"
				if request.URL.Path == "/blocked" {
					location = "http://127.0.0.1:1/"
				}
				fmt.Fprintf(c, "HTTP/1.1 302 Found\r\nLocation: %s\r\nContent-Length: 0\r\n\r\n", location)
				return
			}
			status := 204
			if reject.Load() {
				status = 403
			}
			fmt.Fprintf(c, "HTTP/1.1 %d Test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", status)
		})}
		go s.Serve(l)
		t.Cleanup(func() { s.Close() })
	}
	serve(0, first)
	serve(1, second)
	oldIPv6 := resolver.DisableIPv6
	resolver.DisableIPv6 = false
	defer func() { resolver.DisableIPv6 = oldIPv6 }()
	oldHosts := resolver.DefaultHosts
	resolver.DefaultHosts = resolver.NewHosts(trie.New[resolver.HostValue]())
	defer func() { resolver.DefaultHosts = oldHosts }()
	value := resolver.HostValue{IPs: []netip.Addr{netip.MustParseAddr("127.0.0.1"), netip.IPv6Loopback()}}
	if e := resolver.DefaultHosts.Insert("entry.example.org", value); e != nil {
		t.Fatal(e)
	}
	config := fmt.Sprintf("mode: rule\nport: 7890\nproxies: [{name: wl_node, type: http, server: entry.example.org, port: %d}]\nproxy-groups: [{name: wl_group, type: select, proxies: [wl_node], empty-fallback: REJECT}]\nrules: ['DST-PORT,9,wl_group','MATCH,REJECT']\n", port)
	cfg, _, code := runtimeConfig([]byte(config))
	if code != "" {
		t.Fatal(code)
	}
	cfg.installProbeRoutes()
	prev, providers := tunnel.UpdateProxies(cfg.Proxies, cfg.Providers)
	defer tunnel.UpdateProxies(prev, providers)
	r, s, p := tunnel.UpdateRules(cfg.Rules, nil, nil)
	defer tunnel.UpdateRules(r, s, p)
	tunnel.OnRunning()
	rt := &localRuntime{Tunnel: tunnel.Tunnel, active: cfg, delays: make(chan struct{}, 1)}
	rt.ready.Store(true)
	target := "http://127.0.0.1:9/204"
	for _, outlet := range []string{"", "wl_group"} {
		before := hits[1].Load()
		res := rt.service(context.Background(), serviceRequest{Method: "GET", Address: target, Timeout: 1, Proxy: outlet})
		if res.Code != 204 || res.Exit != "wl_node" || hits[1].Load() != before+1 || (outlet == "" && res.Rule == "") {
			t.Fatalf("route %q response %+v attempts %d/%d", outlet, res, hits[0].Load(), hits[1].Load())
		}
	}
	before := hits[1].Load()
	w := httptest.NewRecorder()
	rt.delay(w, httptest.NewRequest("GET", "/proxies/wl_node/delay?timeout=200&url="+target, nil), "wl_node")
	var result struct{ Delay int }
	if w.Code != 200 || json.NewDecoder(w.Body).Decode(&result) != nil || result.Delay < 1 || hits[1].Load() != before+1 {
		t.Fatalf("delay status %d attempts %d/%d", w.Code, hits[0].Load(), hits[1].Load())
	}
	failedHandshake.Store(true)
	for _, outlet := range []string{"wl_node", ""} {
		start := time.Now()
		result := rt.service(context.Background(), serviceRequest{Method: "GET", Address: target, Timeout: 3, Proxy: outlet})
		if result.Code != 204 || hits[1].Load() != before+2 || time.Since(start) >= 2*time.Second {
			t.Fatalf("proxy handshake did not trigger immediate retry: %+v", result)
		}
		before++
	}
	failedHandshake.Store(false)
	for _, outlet := range []string{"", "wl_group"} {
		before := hits[1].Load()
		res := rt.service(context.Background(), serviceRequest{Method: "GET", Address: "http://127.0.0.1:9/redirect", Follow: true, Timeout: 1, Proxy: outlet})
		if res.Code != 204 || hits[1].Load() != before+2 {
			t.Errorf("redirect lost working entry: status %d failure %q", res.Code, res.Failure)
		}
	}
	blocked := rt.service(context.Background(), serviceRequest{Method: "GET", Address: "http://127.0.0.1:9/blocked", Follow: true, Timeout: 1})
	if blocked.Code != 0 || blocked.Failure == "" {
		t.Fatal("redirect bypassed the destination rule")
	}
	reject.Store(true)
	before = hits[1].Load()
	res := rt.service(context.Background(), serviceRequest{Method: "GET", Address: target, Timeout: 1})
	if res.Code != 403 || hits[1].Load() != before {
		t.Fatalf("unexpected retry for HTTP response %+v", res)
	}
	denied := rt.service(context.Background(), serviceRequest{Method: "GET", Address: "http://127.0.0.1:1/", Timeout: 1})
	if denied.Code != 0 || hits[1].Load() != before {
		t.Fatal("reject route changed")
	}
}

func TestServiceCancelsStalledTLS(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	cfg, _, code := runtimeConfig([]byte("mode: rule\nport: 7890\nrules: ['MATCH,DIRECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	cfg.installProbeRoutes()
	prev, providers := tunnel.UpdateProxies(cfg.Proxies, cfg.Providers)
	defer tunnel.UpdateProxies(prev, providers)
	rules, sub, ruleProviders := tunnel.UpdateRules(cfg.Rules, nil, nil)
	defer tunnel.UpdateRules(rules, sub, ruleProviders)
	tunnel.OnRunning()
	rt := &localRuntime{Tunnel: tunnel.Tunnel, active: cfg}
	rt.ready.Store(true)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	result := make(chan serviceResponse, 1)
	go func() {
		result <- rt.service(ctx, serviceRequest{Address: "https://" + listener.Addr().String(), Method: "GET", Timeout: 5})
	}()
	listener.(*net.TCPListener).SetDeadline(time.Now().Add(3 * time.Second))
	peer, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer peer.Close()
	peer.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, err := io.ReadFull(peer, make([]byte, 1)); err != nil {
		t.Fatal(err)
	}
	cancel()
	if r := <-result; r.Failure == "timeout" {
		t.Error("caller cancellation reported as timeout")
	}
	// The peer withholds its TLS response. Cancelling the check must also
	// close the handshake socket, without waiting for a reply from the peer.
	peer.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := io.Copy(io.Discard, peer); err != nil {
		t.Fatalf("stalled handshake still open after cancellation: %v", err)
	}
}

// A reachable TLS peer may finish after the old ten-second transport cap.
func TestDelayHonorsHandshakeBudget(t *testing.T) {
	if testing.Short() {
		t.Skip("requires a slow TLS handshake")
	}
	target := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(204) }))
	target.TLS = &tls.Config{GetConfigForClient: func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
		select {
		case <-time.After(10200 * time.Millisecond):
			return nil, nil
		case <-hello.Context().Done():
			return nil, hello.Context().Err()
		}
	}}
	target.StartTLS()
	defer target.Close()
	if err := ca.AddCertificate(string(target.Certificate().Raw)); err != nil {
		t.Fatal(err)
	}
	defer ca.ResetCertificate()
	cfg, _, _ := runtimeConfig([]byte("mode: rule\nport: 7890\nrules: ['MATCH,DIRECT']\n"))
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if _, err := measureDelay(&probeAttempt{ctx: ctx, cfg: cfg}, cfg.Proxies["DIRECT"], target.URL); err != nil {
		t.Fatal(err)
	}
}

type stalledEntryResolver struct {
	resolver.Resolver
}

func (stalledEntryResolver) Invalid() bool { return true }

func (stalledEntryResolver) LookupIPv4(ctx context.Context, _ string) ([]netip.Addr, error) {
	<-ctx.Done()
	return nil, ctx.Err()
}

func TestAlternateDuringSlowDNSRefresh(t *testing.T) {
	system, bootstrap, hosts, useHosts := resolver.SystemResolver, resolver.ProxyServerHostResolver, resolver.DefaultHosts, resolver.UseSystemHosts
	defer func() {
		resolver.SystemResolver, resolver.ProxyServerHostResolver, resolver.DefaultHosts, resolver.UseSystemHosts = system, bootstrap, hosts, useHosts
	}()
	resolver.SystemResolver = stalledEntryResolver{}
	resolver.ProxyServerHostResolver = nil
	resolver.UseSystemHosts = false
	resolver.DefaultHosts = resolver.NewHosts(trie.New[resolver.HostValue]())
	path := &probePath{host: "localhost", hops: []probeHop{{fields: map[string]any{"ip-version": "ipv4"}}}}
	r := probeRetry{path: path, first: netip.MustParseAddr("192.0.2.12")}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if ip := r.alternate(ctx); !ip.IsLoopback() || ctx.Err() != nil {
		t.Fatal("slow refresh exhausted the retry while the native resolver had an alternate")
	}
	resolver.ProxyServerHostResolver = stalledEntryResolver{}
	restricted, stop := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer stop()
	if r.alternate(restricted).IsValid() {
		t.Fatal("custom node DNS used a native answer")
	}

}

// The real core resolver serves an expired A record once and refreshes it in
// the background. The native lookup of localhost still returns the first IP.
type rotatingEntryDNS struct{ calls atomic.Int32 }

func (*rotatingEntryDNS) ResetConnection() {}
func (*rotatingEntryDNS) Address() string  { return "loopback" }
func (d *rotatingEntryDNS) ExchangeContext(ctx context.Context, q *D.Msg) (*D.Msg, error) {
	ip := net.IPv4(127, 0, 0, 1)
	if d.calls.Add(1) > 1 {
		select {
		case <-time.After(35 * time.Millisecond):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
		ip = net.IPv4(127, 0, 0, 2)
	}
	answer := new(D.Msg).SetReply(q)
	answer.Answer = []D.RR{&D.A{Hdr: D.RR_Header{Name: q.Question[0].Name, Rrtype: D.TypeA, Class: D.ClassINET, Ttl: 1}, A: ip}}
	return answer, nil
}

func TestAlternateAfterCachedEntryExpires(t *testing.T) {
	system, bootstrap, hosts, useHosts := resolver.SystemResolver, resolver.ProxyServerHostResolver, resolver.DefaultHosts, resolver.UseSystemHosts
	defer func() {
		resolver.SystemResolver, resolver.ProxyServerHostResolver, resolver.DefaultHosts, resolver.UseSystemHosts = system, bootstrap, hosts, useHosts
	}()
	resolver.DefaultHosts = resolver.NewHosts(trie.New[resolver.HostValue]())
	resolver.UseSystemHosts = false
	upstream := &rotatingEntryDNS{}
	resolver.SystemResolver = mdns.NewResolverFromClient(upstream)
	resolver.ProxyServerHostResolver = nil
	path := &probePath{host: "localhost", hops: []probeHop{{fields: map[string]any{"ip-version": "ipv4"}}}}
	ips, err := path.addresses(context.Background())
	if err != nil || len(ips) != 1 || ips[0] != netip.MustParseAddr("127.0.0.1") {
		t.Fatal("first DNS answer missing")
	}
	time.Sleep(1100 * time.Millisecond)
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	retry := probeRetry{path: path, first: ips[0]}
	queried := false
	alternate := retry.resolveAlternate(ctx, func(ctx context.Context) ([]netip.Addr, error) {
		queried = true
		return path.lookupAddresses(ctx, mdns.NewResolverFromClient(upstream))
	})
	if !queried || alternate != netip.MustParseAddr("127.0.0.2") {
		t.Fatal("missed refreshed ingress during retry budget")
	}
}
