package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/common/queue"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/miekg/dns"
)

func delayPlan(t *testing.T, source string) *runtimePlan {
	t.Helper()
	cfg, _, code := runtimeConfig([]byte("mode: rule\nport: 7890\nrules: ['MATCH,REJECT']\n" + source))
	if code != "" {
		t.Fatal(code)
	}
	t.Cleanup(func() { closeProviders(cfg) })
	return cfg
}

// Install the same proxy decorators as serveCore. Trigger health tasks via
// the provider API so timers cannot change the sample count during a test.
func delayRuntime(t *testing.T, temporary bool, cfg *runtimePlan) *localRuntime {
	t.Helper()
	if temporary {
		instrumentRelays(cfg.Proxies)
	} else {
		cfg.observeServices()
	}
	prev, providers := tunnel.UpdateProxies(cfg.Proxies, cfg.Providers)
	t.Cleanup(func() { tunnel.UpdateProxies(prev, providers) })
	rt := &localRuntime{delayOnly: temporary, active: cfg, generation: 1, delays: make(chan struct{}, 4)}
	rt.ready.Store(true)
	old := adapter.UnifiedDelay.Load()
	adapter.UnifiedDelay.Store(false)
	t.Cleanup(func() { adapter.UnifiedDelay.Store(old) })
	return rt
}

func measureDelay(ctx context.Context, rt *localRuntime, name, target string) int {
	w := httptest.NewRecorder()
	path := "/proxies/" + name + "/delay?generation=1&timeout=3000&url=" + url.QueryEscape(target)
	rt.handle(nil, w, httptest.NewRequestWithContext(ctx, "GET", path, nil))
	return w.Code
}

// Answer the tunneled HEAD or DNS question in place. No CONNECT is forwarded.
// A separate port identifies ordinary traffic after a measurement.
type healthExit struct {
	*httptest.Server
	port                    int
	heads, queries, traffic atomic.Int32
}

func newHealthExit(t *testing.T, status int, answer string) *healthExit {
	t.Helper()
	e := new(healthExit)
	e.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect {
			t.Error("unexpected proxy request")
			return
		}
		if r.Host == "127.0.0.1:443" {
			e.traffic.Add(1)
			w.WriteHeader(http.StatusOK)
			return
		}
		conn, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.Close()
		conn.SetDeadline(time.Now().Add(3 * time.Second))
		rw.WriteString("HTTP/1.1 200 OK\r\n\r\n")
		rw.Flush()
		switch r.Host {
		case "127.0.0.1:80":
			req, err := http.ReadRequest(rw.Reader)
			if err != nil || req.Method != http.MethodHead {
				t.Error("missing HEAD")
				return
			}
			e.heads.Add(1)
			fmt.Fprintf(conn, "HTTP/1.1 %d %s\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", status, http.StatusText(status))
		case "127.0.0.1:53":
			stream := &dns.Conn{Conn: conn}
			q, err := stream.ReadMsg()
			if err != nil || len(q.Question) != 1 || q.Question[0].Name != "example.com." || q.Question[0].Qtype != dns.TypeA {
				t.Error("unexpected DNS question")
				return
			}
			e.queries.Add(1)
			if err := stream.WriteMsg(fixedDNS(q, []string{answer}, 60)); err != nil {
				t.Error(err)
			}
		default:
			t.Error("unexpected CONNECT destination")
		}
	}))
	e.port = e.Listener.Addr().(*net.TCPAddr).Port
	t.Cleanup(e.Close)
	return e
}

const healthURL = "http://127.0.0.1/check?test=1"

func automaticRuntime(t *testing.T, temporary bool, first, second *healthExit, kind, expected string) *localRuntime {
	t.Helper()
	cfg := delayPlan(t, fmt.Sprintf(`
proxies:
  - {name: A, type: http, server: 127.0.0.1, port: %d}
  - {name: B, type: http, server: 127.0.0.1, port: %d}
`, first.port, second.port))
	// Production rejects subscription-supplied loopback health URLs. Attach
	// the native group directly for this isolated, non-forwarding fixture.
	args := map[string]any{
		"name": "Pick", "type": kind, "proxies": []string{"A", "B"},
		"url": healthURL, "expected-status": expected, "interval": 60,
		"empty-fallback": "REJECT",
	}
	if kind == "load-balance" {
		args["strategy"] = "round-robin"
	}
	group, err := outboundgroup.ParseProxyGroup(args, cfg.Proxies, cfg.Providers, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	cfg.Proxies["Pick"] = adapter.NewProxy(group)
	return delayRuntime(t, temporary, cfg)
}

func checkNextExit(t *testing.T, rt *localRuntime, want string, exit *healthExit) {
	t.Helper()
	before := exit.traffic.Load()
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	conn, err := rt.active.Proxies["Pick"].DialContext(ctx, &C.Metadata{
		NetWork: C.TCP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: 443,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if exit.traffic.Load() != before+1 || !slices.Equal(conn.Chains(), C.Chain{want, "Pick"}) {
		t.Fatalf("unexpected subsequent exit: %v", conn.Chains())
	}
}

func TestDelayUsesIndependentHealth(t *testing.T) {
	for _, temporary := range []bool{false, true} {
		for _, tc := range []struct{ expected, target, want string }{
			{"204", healthURL, "B"},
			{"*", healthURL, "A"},
			{"204", "http://127.0.0.1/check?test=2", "B"},
		} {
			t.Run(fmt.Sprintf("temporary=%t/status=%s/same=%t", temporary, tc.expected, tc.target == healthURL), func(t *testing.T) {
				a := newHealthExit(t, 403, "")
				b := newHealthExit(t, 204, "")
				rt := automaticRuntime(t, temporary, a, b, "fallback", tc.expected)
				group := rt.active.Proxies["Pick"].Adapter().(outboundgroup.ProxyGroup)
				p := rt.active.Proxies["A"]
				rt.active.Providers["Pick"].HealthCheck()
				before, byURL := p.DelayHistory(), p.ExtraDelayHistories()[healthURL].History
				if len(before) != 1 || before[0].Delay == 0 || len(byURL) != 1 || (byURL[0].Delay == 0) != (tc.want == "B") || group.Now() != tc.want {
					t.Fatal("unexpected health baseline")
				}
				for range 2 {
					if code := measureDelay(t.Context(), rt, "A", tc.target); code != http.StatusOK {
						t.Fatalf("manual 403: %d", code)
					}
				}
				t.Logf("HEAD=%d/%d history=%d url=%d selected=%s", a.heads.Load(), b.heads.Load(), len(p.DelayHistory()), len(p.ExtraDelayHistories()[healthURL].History), group.Now())
				if a.heads.Load() != 3 || b.heads.Load() != 1 || group.Now() != tc.want || len(p.ExtraDelayHistories()) != 1 ||
					!slices.Equal(p.DelayHistory(), before) || !slices.Equal(p.ExtraDelayHistories()[healthURL].History, byURL) {
					t.Error("manual sample affected health or reused history")
				}
				if tc.want == "A" {
					checkNextExit(t, rt, "A", a)
				} else {
					checkNextExit(t, rt, "B", b)
				}
			})
		}
	}
}

// Hold the manual request while a provider tests the same live adapter,
// the caller cancels, or the runtime publishes a replacement graph.
func TestDelayUsesCurrentRequestOnly(t *testing.T) {
	for _, temporary := range []bool{false, true} {
		for _, scenario := range []string{"health", "cancel", "cancelSecond", "replace"} {
			t.Run(fmt.Sprintf("temporary=%t/%s", temporary, scenario), func(t *testing.T) {
				var heads atomic.Int32
				wait := int32(1)
				if scenario == "cancelSecond" {
					wait++
				}
				arrived, release, closed := make(chan struct{}), make(chan struct{}), make(chan struct{})
				target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if heads.Add(1) == wait {
						close(arrived)
						defer close(closed)
						select {
						case <-release:
						case <-r.Context().Done():
							return
						}
					}
					w.WriteHeader(http.StatusForbidden)
				}))
				defer target.Close()
				cfg := delayPlan(t, "")
				// With no sample for its own URL, fallback reads overall liveness.
				checkURL := target.URL + "/other"
				if scenario == "health" {
					checkURL = target.URL
				}
				group, err := outboundgroup.ParseProxyGroup(map[string]any{
					"name": "Pick", "type": "fallback", "proxies": []string{"DIRECT", "REJECT"},
					"url": checkURL, "expected-status": "204", "empty-fallback": "REJECT",
				}, cfg.Proxies, cfg.Providers, nil, nil)
				if err != nil {
					t.Fatal(err)
				}
				cfg.Proxies["Pick"] = adapter.NewProxy(group)
				rt := delayRuntime(t, temporary, cfg)
				adapter.UnifiedDelay.Store(scenario == "cancelSecond")
				p := cfg.Proxies["DIRECT"]
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				done := make(chan int, 1)
				go func() { done <- measureDelay(ctx, rt, "DIRECT", target.URL) }()
				select {
				case <-arrived:
				case <-time.After(time.Second):
					t.Fatal("missing manual sample")
				}
				if len(p.DelayHistory()) != 0 {
					t.Fatal("history before completion")
				}
				status, history, expected := http.StatusOK, 0, wait
				start := time.Now()
				switch scenario {
				case "health":
					group.Providers()[0].HealthCheck()
					if p.AliveForTestUrl(target.URL) {
						t.Fatal("missing concurrent native failure")
					}
					history = 1
					expected++
					close(release)
				case "cancel", "cancelSecond":
					cancel()
					status = http.StatusServiceUnavailable
				case "replace":
					rt.gate.Lock()
					rt.generation++
					rt.gate.Unlock()
					close(release)
					status = http.StatusServiceUnavailable
				}
				got := <-done
				select {
				case <-closed:
				case <-time.After(time.Second):
					t.Fatal("request left open")
				}
				t.Logf("HEAD=%d history=%d status=%d drain=%s", heads.Load(), len(p.DelayHistory()), got, time.Since(start))
				if got != status || heads.Load() != expected || len(rt.delays) != 0 || len(p.DelayHistory()) != history ||
					len(p.ExtraDelayHistories()) != history || p.AliveForTestUrl(target.URL) != (history == 0) || !p.AliveForTestUrl(target.URL+"/other") {
					t.Fatal("stale sample or manual history leaked")
				}
				if scenario == "cancel" || scenario == "cancelSecond" {
					if group.Now() != "DIRECT" || measureDelay(t.Context(), rt, "Pick", target.URL) != 200 ||
						heads.Load() != 2*expected || len(p.DelayHistory()) != 0 || len(cfg.Proxies["Pick"].DelayHistory()) != 0 {
						t.Fatal("retry after cancellation did not issue fresh requests")
					}
				}
			})
		}
	}
}

type countedDelayAdapter struct {
	C.ProxyAdapter
	dials, closes atomic.Int32
}

func (a *countedDelayAdapter) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	a.dials.Add(1)
	return a.ProxyAdapter.DialContext(ctx, m)
}

func (a *countedDelayAdapter) Close() error {
	a.closes.Add(1)
	return a.ProxyAdapter.Close()
}

func TestDelayUsesLoadedDialer(t *testing.T) {
	for _, temporary := range []bool{false, true} {
		t.Run(fmt.Sprintf("temporary=%t", temporary), func(t *testing.T) {
			peer := newHealthExit(t, 204, "")
			cfg := delayPlan(t, fmt.Sprintf(`
proxies:
  - {name: Relay, type: direct}
  - {name: Exit, type: http, server: 127.0.0.1, port: %d, dialer-proxy: Relay}
`, peer.port))
			for _, name := range []string{"Relay", "Exit"} {
				cfg.Proxies[name] = adapter.NewProxy(&countedDelayAdapter{ProxyAdapter: cfg.Proxies[name].Adapter()})
			}
			rt := delayRuntime(t, temporary, cfg)
			stopped, stop := context.WithCancel(t.Context())
			stop()
			expired, finish := context.WithDeadline(t.Context(), time.Now().Add(-time.Second))
			defer finish()
			if measureDelay(stopped, rt, "Exit", healthURL) != http.StatusServiceUnavailable ||
				measureDelay(expired, rt, "Exit", healthURL) != http.StatusGatewayTimeout {
				t.Fatal("inactive request accepted")
			}
			for range 2 {
				if measureDelay(t.Context(), rt, "Exit", healthURL) != 200 {
					t.Fatal("missing chained sample")
				}
			}
			for _, name := range []string{"Relay", "Exit"} {
				a := cfg.Proxies[name].Adapter().(*countedDelayAdapter)
				if a.dials.Load() != 2 || a.closes.Load() != 0 || peer.heads.Load() != 2 || len(cfg.Proxies[name].DelayHistory()) != 0 {
					t.Fatal("adapter replaced, closed, or skipped")
				}
			}
		})
	}
}

// Retiring the graph must abort the first sample without waiting for its
// response. Otherwise unified delay can send a second HEAD via a stale path.
func TestDelayUsesOnlyInstalledGeneration(t *testing.T) {
	cfg := delayPlan(t, "")
	rt := delayRuntime(t, false, cfg)
	next, code := rt.prepare([]byte("mode: rule\nport: 7890\nrules: ['MATCH,REJECT']\n"))
	if code != 0 {
		t.Fatalf("prepare: %d", code)
	}
	defer closeProviders(next)
	adapter.UnifiedDelay.Store(true)
	var heads atomic.Int32
	arrived, release := make(chan struct{}), make(chan struct{})
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if heads.Add(1) == 1 {
			close(arrived)
			select {
			case <-release:
			case <-r.Context().Done():
				return
			}
		}
		w.WriteHeader(204)
	}))
	defer target.Close()
	done := make(chan int, 1)
	go func() { done <- measureDelay(t.Context(), rt, "DIRECT", target.URL) }()
	select {
	case <-arrived:
	case <-time.After(time.Second):
		t.Fatal("missing sample")
	}
	start := time.Now()
	rt.gate.Lock()
	status := rt.replace(next)
	rt.gate.Unlock()
	var reply int
	select {
	case reply = <-done:
	case <-time.After(time.Second):
		t.Error("retired sample still running")
		close(release)
		reply = <-done
	}
	t.Logf("replace=%d status=%d HEAD=%d pending=%d drain=%s", status, reply, heads.Load(), len(rt.delays), time.Since(start))
	if status != 204 || reply != 503 || heads.Load() != 1 || len(rt.delays) != 0 {
		t.Error("retired sample was not cancelled")
	}
	if measureDelay(t.Context(), rt, "DIRECT", target.URL) != 503 || heads.Load() != 1 {
		t.Error("queued old generation reached replacement")
	}
}

// Native health checks can update, inspect and trim the same delay history.
func TestHealthHistoryConcurrentAccess(t *testing.T) {
	history := queue.New[int](1)
	start := make(chan struct{})
	var workers sync.WaitGroup
	var popped atomic.Int64
	for range 4 {
		workers.Go(func() {
			<-start
			for range 1000 {
				history.Put(1)
				_ = history.Last()
				popped.Add(int64(history.Pop()))
			}
		})
	}
	close(start)
	workers.Wait()
	if popped.Load() != 4000 || history.Len() != 0 || history.Pop() != 0 || history.Last() != 0 {
		t.Fatal("lost history entry or unexpected empty queue result")
	}
}
