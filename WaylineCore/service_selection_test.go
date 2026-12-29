package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type comparisonResult struct {
	serviceResponse
	status int
}

func (rt *localRuntime) runComparison(ctx context.Context, s serviceRequest, payload []byte, decorate func(C.Proxy) C.Proxy) comparisonResult {
	if decorate != nil {
		path, err := rt.parsePath(ctx, s.Proxy, payload)
		if err != nil {
			return comparisonResult{status: 400}
		}
		defer path.close()
		path.nodes[s.Proxy] = decorate(path.nodes[s.Proxy])
		r, status := rt.compare(ctx, s, path)
		return comparisonResult{r, status}
	}
	data := string(payload)
	s.Adapters = &data
	return rt.compareControl(ctx, s)
}

func (rt *localRuntime) compareControl(ctx context.Context, s serviceRequest) comparisonResult {
	body, _ := json.Marshal(s)
	w := httptest.NewRecorder()
	rt.handle(nil, w, httptest.NewRequestWithContext(ctx, "POST", "/wayline/compare", bytes.NewReader(body)))
	result := comparisonResult{status: w.Code}
	_ = json.Unmarshal(w.Body.Bytes(), &result.serviceResponse)
	return result
}

type sim struct {
	def                    map[string]any
	calls, hits, open, bad atomic.Int32
	ready                  chan struct{}
	closed                 chan time.Time
}

func mockConnect(t *testing.T, id string, code int, stage string) *sim {
	p := &sim{ready: make(chan struct{}, 128), closed: make(chan time.Time, 128)}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "CONNECT" || !strings.HasPrefix(r.Host, "127.0.0.1:") {
			p.bad.Add(1)
			w.WriteHeader(400)
			return
		}
		n := p.calls.Add(1)
		if stage == "backoff" {
			w.WriteHeader(502)
			p.ready <- struct{}{}
			return
		}
		if stage == "retry" && n == 1 {
			w.WriteHeader(502)
			return
		}
		c, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			p.bad.Add(1)
			return
		}
		p.open.Add(1)
		defer p.open.Add(-1)
		defer c.Close()
		c.SetDeadline(time.Now().Add(6 * time.Second))
		stall := func() { p.ready <- struct{}{}; io.Copy(io.Discard, rw); p.closed <- time.Now() }
		if stage == "connect" {
			stall()
			return
		}
		fmt.Fprint(c, "HTTP/1.1 200 Connection Established\r\n\r\n")
		if stage == "tls" {
			if _, err := rw.ReadByte(); err == nil {
				stall()
			}
			return
		}
		q, e := http.ReadRequest(rw.Reader)
		if e != nil {
			return
		}
		p.hits.Add(1)
		if q.UserAgent() != "Wayline/1.0" || q.Header.Get("Cookie") != "" || (q.URL.Path == "/head" && q.Method != "HEAD") || (q.URL.Path != "/head" && q.Method != "GET") {
			p.bad.Add(1)
		}
		if stage == "headers" {
			stall()
			return
		}
		if q.URL.Path == "/start" {
			fmt.Fprint(c, "HTTP/1.1 302 Found\r\nLocation: /end\r\nSet-Cookie: sample=yes\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
			return
		}
		fmt.Fprintf(c, "HTTP/1.1 %d Test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", code)
	}))
	p.def = map[string]any{"name": id, "type": "http", "server": "127.0.0.1", "port": srv.Listener.Addr().(*net.TCPAddr).Port}
	t.Cleanup(func() {
		srv.Close()
		if p.bad.Load() != 0 {
			t.Error("bad request")
		}
		waitComparison(t, func() bool { return p.open.Load() == 0 })
	})
	return p
}

func waitComparison(t *testing.T, check func() bool) {
	t.Helper()
	until := time.Now().Add(2 * time.Second)
	for !check() {
		if time.Now().After(until) {
			t.Fatal("did not drain")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func rows(defs ...map[string]any) []byte { b, _ := json.Marshal(defs); return b }
func selectionRuntime(t *testing.T, defs ...map[string]any) *localRuntime {
	if defs == nil {
		defs = []map[string]any{}
	}
	b, _ := json.Marshal(map[string]any{"mode": "rule", "port": 7890, "proxies": defs, "rules": []string{"MATCH,REJECT"}})
	cfg, _, err := runtimeConfig(b)
	if err != "" {
		t.Fatal(err)
	}
	before := len(cfg.Proxies)
	rt := serviceTestRuntime(t, cfg)
	rt.services = make(chan struct{}, serviceCapacity)
	initial := map[string]C.Proxy{}
	for n, p := range tunnel.Proxies() {
		initial[n] = p
	}
	if len(initial) != before {
		t.Fatal("unexpected proxy map size")
	}
	t.Cleanup(func() {
		waitComparison(t, func() bool { return countTracker() == 0 })
		if len(rt.measurements) > 0 || len(rt.services) > 0 || len(tunnel.Proxies()) != len(initial) {
			t.Error("leaked state")
		}
		for k, p := range initial {
			if tunnel.Proxies()[k] != p || len(p.DelayHistory()) > 0 {
				t.Error("live graph/health changed")
			}
		}
		closeProviders(cfg)
		for _, d := range defs {
			cfg.Proxies[d["name"].(string)].Close()
		}
	})
	return rt
}

func countTracker() int {
	n := 0
	statistic.DefaultManager.Range(func(statistic.Tracker) bool { n++; return true })
	return n
}

func selectionSpec(id, url string) serviceRequest {
	return serviceRequest{Address: url, Method: "GET", Proxy: id, Timeout: 3, Follow: true}
}

func phases(r serviceResponse) string {
	a := []string{}
	for _, s := range r.Samples {
		b := []string{}
		for _, x := range s.Steps {
			b = append(b, x.Phase)
		}
		a = append(a, fmt.Sprintf("%d:%t:%t:%s", s.Hop, s.Retry, s.Failed, strings.Join(b, ",")))
	}
	return strings.Join(a, " | ")
}

func TestServiceSelectionNative(t *testing.T) {
	live := mockConnect(t, "wl_a", 204, "retry")
	rt := selectionRuntime(t, live.def)
	s := selectionSpec("wl_a", "http://127.0.0.1:9/start")
	base := rt.service(t.Context(), s)
	if base.Code != 204 || len(base.Samples) != 3 || !base.Samples[1].Retry || base.Samples[2].Hop != 1 || live.calls.Load() != 3 || live.hits.Load() != 2 {
		t.Fatalf("control %+v", base)
	}
	for _, id := range []string{"wl_a", "wl_b"} {
		p := mockConnect(t, id, 204, "retry")
		s.Proxy = id
		got := rt.runComparison(t.Context(), s, rows(p.def), nil)
		if got.status != 200 || got.Code != 204 || got.Exit != id || !slices.Equal(got.Chain, []string{id}) || got.Rule != "" || phases(base) != phases(got.serviceResponse) || p.calls.Load() != 3 || p.hits.Load() != 2 {
			t.Fatalf("base=%+v temp=%+v hits=%d calls=%d", base, got, p.hits.Load(), p.calls.Load())
		}
		t.Logf("%s native phases %s", id, phases(got.serviceResponse))
		head := selectionSpec(id, "http://127.0.0.1:9/head")
		head.Method = "HEAD"
		if g := rt.runComparison(t.Context(), head, rows(p.def), nil); g.Code != 204 {
			t.Fatal(g)
		}
		s.Follow = false
		if g := rt.runComparison(t.Context(), s, rows(p.def), nil); g.Code != 302 || len(g.Samples) != 1 {
			t.Fatal(g)
		}
		s.Follow = true
	}
	if live.hits.Load() != 2 {
		t.Fatal("leaked to live name")
	}
}

type lateConn struct {
	C.Conn
	first *atomic.Int32
}

func (c *lateConn) NeedHandshake() bool { return true }
func (c *lateConn) Write(b []byte) (int, error) {
	if c.first.Add(1) == 1 {
		return 0, errors.New("synthetic deferred handshake failure")
	}
	return c.Conn.Write(b)
}

type lateProxy struct {
	C.Proxy
	writes atomic.Int32
}

func (p *lateProxy) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	c, e := p.Proxy.DialContext(ctx, m)
	if e != nil {
		return nil, e
	}
	return &lateConn{c, &p.writes}, nil
}

func TestServiceSelectionDeferred(t *testing.T) {
	p := mockConnect(t, "wl_late", 200, "")
	rt := selectionRuntime(t, p.def)
	s := selectionSpec("wl_late", "http://127.0.0.1:9/")
	g := rt.runComparison(t.Context(), s, rows(p.def), func(a C.Proxy) C.Proxy { return &lateProxy{Proxy: a} })
	if g.Code != 200 || p.hits.Load() != 1 || p.calls.Load() != 2 || len(g.Samples) != 2 || !g.Samples[1].Retry {
		t.Fatalf("deferred %+v calls=%d", g, p.calls.Load())
	}
	t.Logf("deferred failure: dial=2 target=1 retry=true")
}

func TestServiceSelectionIsolation(t *testing.T) {
	var hits atomic.Int32
	trap := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { hits.Add(1); w.WriteHeader(500) }))
	defer trap.Close()
	live := mockConnect(t, "wl_collision", 202, "")
	rt := selectionRuntime(t, live.def)
	a, b := mockConnect(t, "wl_collision", 403, ""), mockConnect(t, "wl_collision", 429, "")
	s := selectionSpec("wl_collision", trap.URL)
	for i := 0; i < 15; i++ {
		ch := make(chan int, 3)
		for _, peer := range []*sim{a, b} {
			go func() { g := rt.runComparison(t.Context(), s, rows(peer.def), nil); ch <- g.Code }()
		}
		go func() { ch <- rt.service(t.Context(), s).Code }()
		x := []int{<-ch, <-ch, <-ch}
		slices.Sort(x)
		if !slices.Equal(x, []int{202, 403, 429}) {
			t.Fatal(x)
		}
	}
	bad := map[string]any{"name": s.Proxy, "type": "http", "server": "127.0.0.1", "port": 9, "dialer-proxy": "wl_missing"}
	if g := rt.runComparison(t.Context(), s, rows(bad), nil); g.status != 400 {
		t.Fatal(g)
	}
	s.Generation = 99
	if g := rt.runComparison(t.Context(), s, rows(a.def), nil); g.status != http.StatusConflict {
		t.Fatal(g)
	}
	if hits.Load() != 0 || live.hits.Load() != 15 || a.hits.Load() != 15 || b.hits.Load() != 15 {
		t.Fatal("wrong destination")
	}
	t.Logf("concurrent same ID live=15 A=15 B=15 direct=0")
}

func TestServiceSelectionCancel(t *testing.T) {
	for _, stage := range []string{"connect", "tls", "headers", "change", "timeout", "timeoutConnect"} {
		t.Run(stage, func(t *testing.T) {
			mode := stage
			timeout := strings.HasPrefix(stage, "timeout")
			if stage == "timeoutConnect" {
				mode = "connect"
			}
			if stage == "change" || stage == "timeout" {
				mode = "headers"
			}
			p := mockConnect(t, "wl_cancel", 204, mode)
			rt := selectionRuntime(t)
			s := selectionSpec("wl_cancel", "http://127.0.0.1:9/start")
			if stage == "tls" {
				s.Address = "https://127.0.0.1:9/"
			}
			if timeout {
				s.Timeout = 1
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			ch := make(chan comparisonResult, 1)
			go func() { ch <- rt.runComparison(ctx, s, rows(p.def), nil) }()
			select {
			case <-p.ready:
			case <-time.After(3 * time.Second):
				t.Fatal("did not arrive")
			}
			start := time.Now()
			switch stage {
			case "change":
				rt.gate.Lock()
				for _, fn := range rt.measurements {
					fn()
				}
				rt.generation++
				rt.gate.Unlock()
			case "timeout", "timeoutConnect":
			default:
				cancel()
			}
			var peer time.Duration
			select {
			case tm := <-p.closed:
				peer = tm.Sub(start)
			case <-time.After(3 * time.Second):
				t.Fatal("peer still connected")
			}
			g := <-ch
			waitComparison(t, func() bool { return p.open.Load() == 0 && countTracker() == 0 })
			if !timeout && time.Since(start) > 500*time.Millisecond {
				t.Fatal("slow drain")
			}
			if p.calls.Load() != 1 || g.Code != 0 || !timeout && g.status != http.StatusConflict || timeout && g.Failure != "timeout" {
				t.Fatal(g)
			}
			t.Logf("%s peer=%v return+closed=%v dials=%d phases=%s", stage, peer, time.Since(start), p.calls.Load(), phases(g.serviceResponse))
		})
	}
}

func fds() int { v, _ := os.ReadDir("/dev/fd"); return len(v) }
func TestServiceSelectionSSH(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { hits.Add(1); w.WriteHeader(204) }))
	defer srv.Close()
	a := testSSHServer(t, "wl_live", srv.Listener.Addr().String(), "password")
	b := testSSHServer(t, "wl_extra", srv.Listener.Addr().String(), "password")
	rt := selectionRuntime(t, a.proxy)
	s := selectionSpec("wl_live", srv.URL)
	live := func() {
		g := rt.service(t.Context(), s)
		if g.Code != 204 || g.Exit != "wl_live" {
			t.Fatal(g)
		}
	}
	live()
	live()
	if a.sessions.Load() != 1 || a.channels.Load() != 2 {
		t.Fatal("no reuse")
	}
	round := func(p *sshFixture) int64 {
		q := s
		q.Proxy = p.proxy["name"].(string)
		g := rt.runComparison(t.Context(), q, rows(p.proxy), nil)
		if g.Code != 204 || g.Exit != q.Proxy {
			t.Fatal(g)
		}
		return g.Milliseconds
	}
	round(a)
	round(b)
	waitComparison(t, func() bool { return countTracker() == 0 })
	time.Sleep(80 * time.Millisecond)
	g0, f0 := runtime.NumGoroutine(), fds()
	var x, y []int64
	for i := 0; i < 20; i++ {
		if i%2 == 0 {
			x = append(x, round(a))
			y = append(y, round(b))
		} else {
			y = append(y, round(b))
			x = append(x, round(a))
		}
	}
	live()
	if a.sessions.Load() != 22 || b.sessions.Load() != 21 || a.channels.Load() != 24 || b.channels.Load() != 21 || hits.Load() != 45 {
		t.Fatalf("a=%d/%d b=%d/%d hits=%d", a.sessions.Load(), a.channels.Load(), b.sessions.Load(), b.channels.Load(), hits.Load())
	}
	waitComparison(t, func() bool { return countTracker() == 0 })
	time.Sleep(150 * time.Millisecond)
	slices.Sort(x)
	slices.Sort(y)
	t.Logf("ssh warm=1/3 fresh=21/21+21/21 p50ms=%d,%d fd=%d->%d go=%d->%d trackers=%d", x[10], y[10], f0, fds(), g0, runtime.NumGoroutine(), countTracker())
	if a.active.Load() != 1 || b.active.Load() != 0 {
		t.Fatalf("live sessions %d,%d", a.active.Load(), b.active.Load())
	}
	if fds() > f0+1 || runtime.NumGoroutine() > g0+3 {
		t.Error("retained resources")
	}
}

func TestServiceSelectionChain(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/start" {
			http.Redirect(w, r, "/finish", 302)
			return
		}
		w.WriteHeader(204)
	}))
	defer srv.Close()
	b := testSSHServer(t, "wl_b", srv.Listener.Addr().String(), "password")
	a := testSSHServer(t, "wl_a", b.address, "password")
	b.proxy["dialer-proxy"] = "wl_a"
	rt := selectionRuntime(t)
	g := rt.runComparison(t.Context(), selectionSpec("wl_b", srv.URL+"/start"), rows(b.proxy, a.proxy), nil)
	if g.Code != 204 || g.Exit != "wl_b" || a.sessions.Load() != 1 || a.channels.Load() != 1 || b.sessions.Load() != 1 || b.channels.Load() != 2 {
		t.Fatal(g)
	}
	t.Logf("double SSH sessions=1+1 channels=1+2 exit=%s", g.Exit)
}

func TestServiceSelectionGeneration(t *testing.T) {
	t.Setenv("WAYLINE_DNS_DIR", "")
	a := mockConnect(t, "wl_a", 204, "")
	b := mockConnect(t, "wl_b", 200, "")
	extra := mockConnect(t, "wl_extra", 400, "headers")
	data, _ := json.Marshal(map[string]any{"mode": "rule", "port": 7890, "proxies": []map[string]any{a.def, b.def}, "proxy-groups": []any{map[string]any{"name": "wl_group", "type": "select", "proxies": []string{"wl_a", "wl_b"}, "default-selected": "wl_a", "empty-fallback": "REJECT"}}, "rules": []string{"NETWORK,UDP,wl_group", "NETWORK,UDP,REJECT", "MATCH,wl_group"}})
	cfg, _, err := runtimeConfig(data)
	if err != "" {
		t.Fatal(err)
	}
	defer closeProviders(cfg)
	rt := serviceTestRuntime(t, cfg)
	rt.services = make(chan struct{}, serviceCapacity)
	s := selectionSpec("", "http://127.0.0.1:9/")
	s.Reference = true
	if r := rt.compareControl(t.Context(), s); r.Exit != "wl_a" || len(r.Hops) != 1 {
		t.Fatal(r)
	}
	s.Proxy = "wl_group"
	if r := rt.compareControl(t.Context(), s); r.Exit != "wl_a" || len(r.Hops) != 1 || !slices.Contains(r.Hops[0].Chain, "wl_group") {
		t.Fatal(r)
	}
	s.Proxy = ""
	s.Reference = false
	if g := rt.service(t.Context(), s); g.Code != 204 || g.Exit != "wl_a" {
		t.Fatal(g)
	}
	ch := make(chan comparisonResult, 1)
	go func() {
		ch <- rt.runComparison(t.Context(), selectionSpec("wl_extra", s.Address), rows(extra.def), nil)
	}()
	select {
	case <-extra.ready:
	case <-time.After(2 * time.Second):
		t.Fatal("not begun")
	}
	if g := rt.service(t.Context(), s); g.Code != 204 || g.Exit != "wl_a" {
		t.Fatal(g)
	}
	rt.gate.Lock()
	code := rt.selectMember(t.Context(), "wl_group", "wl_b")
	rt.gate.Unlock()
	if code != 204 {
		t.Fatal(code)
	}
	if g := <-ch; g.status != http.StatusConflict || g.Code != 0 {
		t.Fatal(g)
	}
	s.Generation = rt.generation
	if g := rt.service(t.Context(), s); g.Exit != "wl_b" || g.Code != 200 {
		t.Fatal(g)
	}
	if g := rt.runComparison(t.Context(), selectionSpec("wl_extra", s.Address), rows(extra.def), nil); g.status != http.StatusConflict {
		t.Fatal(g)
	}
	if a.hits.Load() != 4 || b.hits.Load() != 1 || extra.calls.Load() != 1 || len(rt.measurements) != 0 {
		t.Fatal("wrong hits")
	}
	t.Logf("normal traffic A before+during, explicit switch B, stale rejected")
}

func TestServiceSelectionCancelStress(t *testing.T) {
	p := mockConnect(t, "wl_busy", 204, "headers")
	rt := selectionRuntime(t)
	s := selectionSpec("wl_busy", "http://127.0.0.1:9/")
	g0, f0 := runtime.NumGoroutine(), fds()
	var max time.Duration
	for i := 0; i < 24; i++ {
		ctx, cancel := context.WithCancel(t.Context())
		ch := make(chan comparisonResult, 2)
		for j := 0; j < 2; j++ {
			go func() { ch <- rt.runComparison(ctx, s, rows(p.def), nil) }()
		}
		for j := 0; j < 2; j++ {
			select {
			case <-p.ready:
			case <-time.After(3 * time.Second):
				cancel()
				t.Fatal("not ready")
			}
		}
		start := time.Now()
		cancel()
		for j := 0; j < 2; j++ {
			if g := <-ch; g.status != http.StatusConflict || g.Code != 0 {
				t.Fatal(g)
			}
		}
		waitComparison(t, func() bool { return p.open.Load() == 0 && countTracker() == 0 })
		if d := time.Since(start); d > max {
			max = d
		}
	}
	time.Sleep(120 * time.Millisecond)
	t.Logf("cancel stress n=48 max=%s fd=%d->%d go=%d->%d open=%d tracks=%d leases=%d slots=%d", max, f0, fds(), g0, runtime.NumGoroutine(), p.open.Load(), countTracker(), len(rt.measurements), len(rt.services))
	if p.calls.Load() != 48 || fds() > f0+1 || runtime.NumGoroutine() > g0+3 {
		t.Fatal("residual or repeat")
	}
}

func TestServiceSelectionSSHCancel(t *testing.T) {
	ready := make(chan struct{}, 20)
	var finished atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/warm" {
			w.WriteHeader(204)
			return
		}
		ready <- struct{}{}
		select {
		case <-r.Context().Done():
			finished.Add(1)
		case <-time.After(3 * time.Second):
			w.WriteHeader(504)
		}
	}))
	defer srv.Close()
	a := testSSHServer(t, "wl_a", srv.Listener.Addr().String(), "password")
	b := testSSHServer(t, "wl_b", srv.Listener.Addr().String(), "password")
	rt := selectionRuntime(t, a.proxy)
	live := func() {
		if g := rt.service(t.Context(), selectionSpec("wl_a", srv.URL+"/warm")); g.Code != 204 {
			t.Fatal(g)
		}
	}
	live()
	var max time.Duration
	for i := range 10 {
		ctx, cancel := context.WithCancel(t.Context())
		ch := make(chan comparisonResult, 2)
		for _, p := range []*sshFixture{a, b} {
			go func() {
				ch <- rt.runComparison(ctx, selectionSpec(p.proxy["name"].(string), srv.URL), rows(p.proxy), nil)
			}()
		}
		for range 2 {
			select {
			case <-ready:
			case <-time.After(2 * time.Second):
				cancel()
				t.Fatal("did not arrive")
			}
		}
		start := time.Now()
		cancel()
		for range 2 {
			if g := <-ch; g.status != http.StatusConflict || g.Code != 0 {
				t.Fatal(g)
			}
		}
		waitComparison(t, func() bool {
			return a.active.Load() == 1 && b.active.Load() == 0 && countTracker() == 0 && finished.Load() == int32((i+1)*2)
		})
		if d := time.Since(start); d > max {
			max = d
		}
	}
	live()
	if a.sessions.Load() != 11 || b.sessions.Load() != 10 || a.channels.Load() != 12 || b.channels.Load() != 10 {
		t.Fatal("changed live connection")
	}
	t.Logf("SSH cancel n=20 max=%s live session reused, extra sessions=0 finished=%d", max, finished.Load())
}

type slowWriteConn struct {
	C.Conn
	writing, closed chan struct{}
	once            sync.Once
}

func (*slowWriteConn) NeedHandshake() bool { return true }
func (c *slowWriteConn) Write([]byte) (int, error) {
	close(c.writing)
	select {
	case <-c.closed:
		return 0, net.ErrClosed
	case <-time.After(16 * time.Second):
		return 0, errors.New("synthetic Write timeout")
	}
}

func (c *slowWriteConn) Close() error {
	c.once.Do(func() { close(c.closed) })
	return c.Conn.Close()
}

type slowWriteProxy struct {
	C.Proxy
	writing chan struct{}
}

func (p slowWriteProxy) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	c, e := p.Proxy.DialContext(ctx, m)
	if e != nil {
		return nil, e
	}
	return &slowWriteConn{Conn: c, writing: p.writing, closed: make(chan struct{})}, nil
}

func TestServiceSelectionWriteStall(t *testing.T) {
	p := mockConnect(t, "wl_late", 204, "")
	rt := selectionRuntime(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	ch := make(chan comparisonResult, 1)
	ready := make(chan struct{})
	go func() {
		ch <- rt.runComparison(ctx, selectionSpec("wl_late", "http://127.0.0.1:9/"), rows(p.def), func(x C.Proxy) C.Proxy { return slowWriteProxy{x, ready} })
	}()
	select {
	case <-ready:
	case <-time.After(2 * time.Second):
		t.Fatal("write not reached")
	}
	start := time.Now()
	cancel()
	waitComparison(t, func() bool { return p.open.Load() == 0 })
	peer := time.Since(start)
	g := <-ch
	elapsed := time.Since(start)
	if g.status != http.StatusConflict || p.calls.Load() != 1 || p.hits.Load() != 0 || peer > 250*time.Millisecond || elapsed > 300*time.Millisecond {
		t.Fatal(g, peer, elapsed)
	}
}

func TestServiceSelectionAvailable(t *testing.T) {
	p := mockConnect(t, "wl_slow", 204, "connect")
	q := mockConnect(t, "wl_ok", 200, "")
	rt := selectionRuntime(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	n := cap(rt.services)
	if n < 64+64 {
		t.Fatal("insufficient capacity for selection and overview")
	}
	ch := make(chan comparisonResult, n)
	for range n {
		go func() { ch <- rt.runComparison(ctx, selectionSpec("wl_slow", "http://127.0.0.1:9/"), rows(p.def), nil) }()
	}
	for range n {
		select {
		case <-p.ready:
		case <-time.After(2 * time.Second):
			t.Fatal("not underway")
		}
	}
	if busy := rt.runComparison(ctx, selectionSpec("wl_ok", "http://127.0.0.1:9/"), rows(q.def), nil); busy.status != 503 || busy.Code != 0 || q.calls.Load() != 0 {
		t.Fatal(busy)
	}
	start := time.Now()
	cancel()
	time.Sleep(100 * time.Millisecond)

	open := p.open.Load()
	used := len(rt.services)
	retry := func() comparisonResult {
		return rt.runComparison(t.Context(), selectionSpec("wl_ok", "http://127.0.0.1:9/"), rows(q.def), nil)
	}
	r := retry()
	for range n {
		if g := <-ch; g.status != http.StatusConflict {
			t.Fatal(g)
		}
	}
	last := time.Since(start)
	if open != 0 || p.calls.Load() != int32(n) || len(rt.services) != 0 || used != 0 || r.Code != 200 || retry().Code != 200 {
		t.Fatal(r, used, open)
	}
	t.Logf("after 100ms open=%d slots=%d/%d nextStatus=%d allDone=%s", open, used, n, r.status, last)
}

func TestServiceSelectionNoPath(t *testing.T) {
	var direct atomic.Int32
	trap := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { direct.Add(1); w.WriteHeader(200) }))
	defer trap.Close()
	live := mockConnect(t, "wl_missing", 200, "")
	rt := selectionRuntime(t, live.def)
	bad := map[string]any{"name": "wl_missing", "type": "http", "server": "127.0.0.1", "port": 9, "dialer-proxy": "wl_missing"}
	for _, data := range [][]byte{nil, rows(), rows(bad), rows(live.def, live.def)} {
		if g := rt.runComparison(t.Context(), selectionSpec("wl_missing", trap.URL), data, nil); g.status != 400 {
			t.Fatal(g)
		}
	}
	for range 30 {
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		if g := rt.runComparison(ctx, selectionSpec("wl_missing", trap.URL), rows(live.def), nil); g.Code > 0 {
			t.Fatal(g)
		}
	}
	if direct.Load() != 0 || live.calls.Load() != 0 {
		t.Fatal("direct or same-name fallback")
	}
	t.Logf("pre-cancelled/invalid path: direct=0 live=0")
}

func TestServiceSelectionReferences(t *testing.T) {
	var requests atomic.Int32
	var redirect string
	dest := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if r.URL.Path == "/start" {
			http.Redirect(w, r, redirect, 302)
			return
		}
		w.WriteHeader(204)
	}))
	defer dest.Close()
	proxy := mockConnect(t, "wl_exit", 200, "")
	redirect = "http://127.0.0.1:9/end"
	body, _ := json.Marshal(map[string]any{
		"mode": "rule", "port": 7890, "proxies": []map[string]any{proxy.def},
		"proxy-groups": []any{map[string]any{"name": "wl_group", "type": "select", "proxies": []string{"DIRECT", "wl_exit"}, "default-selected": "DIRECT", "empty-fallback": "REJECT"}},
		"rules":        []string{"DST-PORT,9,wl_exit", "MATCH,DIRECT"},
	})
	cfg, _, issue := runtimeConfig(body)
	if issue != "" {
		t.Fatal(issue)
	}
	defer closeProviders(cfg)
	rt := serviceTestRuntime(t, cfg)
	rt.services = make(chan struct{}, 1)
	s := selectionSpec("", dest.URL+"/start")
	s.Reference = true
	if got := rt.compareControl(t.Context(), s); got.Code != 200 || len(got.Hops) != 2 || got.Hops[0].Code != 302 || !slices.Equal(got.Hops[0].Chain, []string{"DIRECT"}) || !slices.Equal(got.Hops[1].Chain, []string{"wl_exit"}) {
		t.Fatal(got)
	}
	s.Proxy = "DIRECT"
	s.Address = dest.URL
	if got := rt.compareControl(t.Context(), s); got.Code != 204 {
		t.Fatal(got)
	}
	for _, url := range []string{"http://127.0.0.1:65536", "http://bad..host", "http://a:", "https://bad:password@localhost/", dest.URL + "#", "http://123.999.0.1"} {
		s.Address = url
		if got := rt.compareControl(t.Context(), s); got.status != 400 {
			t.Fatal(got)
		}
	}
	s.Address = dest.URL
	for _, key := range []string{"wl_group", "wl_exit", "@wayline:service"} {
		s.Proxy = key
		if got := rt.compareControl(t.Context(), s); got.status != 403 && !(key == "@wayline:service" && got.status == 400) {
			t.Fatal(got)
		}
	}
	for _, kind := range []C.Type{C.INNER, C.HTTP} {
		client, server := net.Pipe()
		m := &C.Metadata{NetWork: C.TCP, Type: kind, SpecialProxy: "@wayline:service"}
		if err := m.SetRemoteAddress(dest.Listener.Addr().String()); err != nil {
			t.Fatal(err)
		}
		if kind != C.INNER {
			m.RawSrcAddr = &serviceTrace{ctx: t.Context(), comparison: &comparison{exit: cfg.Proxies["DIRECT"]}, reference: true}
		}
		go rt.HandleTCPConn(server, m)
		client.SetDeadline(time.Now().Add(time.Second))
		fmt.Fprint(client, "GET / HTTP/1.0\r\n\r\n")
		if n, _ := client.Read(make([]byte, 1)); n > 0 {
			t.Fatal("private marker accepted")
		}
		client.Close()
	}
	if requests.Load() != 2 || proxy.calls.Load() != 1 {
		t.Fatal("unexpected route")
	}
}

func TestServiceSelectionBackoff(t *testing.T) {
	p := mockConnect(t, "wl_backoff", 0, "backoff")
	rt := selectionRuntime(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan comparisonResult, 1)
	go func() {
		done <- rt.runComparison(ctx, selectionSpec("wl_backoff", "http://127.0.0.1:9/"), rows(p.def), nil)
	}()
	for range 5 {
		select {
		case <-p.ready:
		case <-time.After(time.Second):
			t.Fatal("retry not reached")
		}
	}
	time.Sleep(3 * time.Millisecond)
	cancel()
	select {
	case r := <-done:
		if r.status != http.StatusConflict || p.calls.Load() != 5 {
			t.Fatal(r, p.calls.Load())
		}
	case <-time.After(300 * time.Millisecond):
		t.Fatal("native retry did not stop")
	}
}

type dynamicTrap struct{ C.Proxy }

func (dynamicTrap) Type() C.AdapterType              { return C.URLTest }
func (dynamicTrap) Unwrap(*C.Metadata, bool) C.Proxy { panic("dynamic group touched") }

func TestServiceSelectionDynamicGuard(t *testing.T) {
	p := mockConnect(t, "wl_dynamic", 200, "")
	cfg, _, issue := runtimeConfig([]byte(fmt.Sprintf("mode: rule\nport: 7890\nproxies: %s\nrules: ['DST-PORT,9,wl_dynamic','MATCH,REJECT']\n", rows(p.def))))
	if issue != "" {
		t.Fatal(issue)
	}
	defer closeProviders(cfg)
	cfg.Proxies["wl_dynamic"] = dynamicTrap{cfg.Proxies["wl_dynamic"]}
	rt := serviceTestRuntime(t, cfg)
	rt.services = make(chan struct{}, 1)
	s := selectionSpec("", "http://127.0.0.1:9/")
	s.Reference = true
	for _, key := range []string{"", "wl_dynamic"} {
		s.Proxy = key
		if got := rt.compareControl(t.Context(), s); got.status != 403 || p.calls.Load() != 0 {
			t.Fatal(got)
		}
	}
}

type selectionProvider struct {
	P.ProxyProvider
	touches atomic.Int32
}

func (p *selectionProvider) Touch() {
	p.touches.Add(1)
	p.ProxyProvider.Touch()
}

func TestServiceSelectionLazySelector(t *testing.T) {
	p := mockConnect(t, "wl_node", 204, "")
	cfg, _, issue := runtimeConfig([]byte(fmt.Sprintf("mode: rule\nport: 7890\nproxies: %s\nproxy-groups: [{name: wl_select, type: select, proxies: [wl_node], lazy: true, interval: 60, empty-fallback: REJECT}]\nrules: ['DST-PORT,9,wl_select','MATCH,REJECT']\n", rows(p.def))))
	if issue != "" {
		t.Fatal(issue)
	}
	defer closeProviders(cfg)
	pd := &selectionProvider{ProxyProvider: cfg.Providers["wl_select"]}
	group, err := outboundgroup.NewSelector(outboundgroup.GroupCommonOption{Name: "wl_select"}, outboundgroup.SelectorOption{DefaultSelected: "wl_node"}, cfg.Proxies["REJECT"], []P.ProxyProvider{pd})
	if err != nil {
		t.Fatal(err)
	}
	cfg.Proxies["wl_select"] = adapter.NewProxy(group)
	rt := serviceTestRuntime(t, cfg)
	rt.services = make(chan struct{}, 1)
	s := selectionSpec("", "http://127.0.0.1:9/")
	s.Reference = true
	for _, key := range []string{"", "wl_select"} {
		s.Proxy = key
		if g := rt.compareControl(t.Context(), s); g.Code != 204 || !slices.Equal(g.Chain, []string{"wl_node", "wl_select"}) {
			t.Fatal(g)
		}
	}
	if pd.touches.Load() != 0 {
		t.Fatal("comparison activated lazy health checks")
	}
	s.Reference = false
	if g := rt.service(t.Context(), s); g.Code != 204 || pd.touches.Load() != 1 || p.calls.Load() != 3 {
		t.Fatal("regular selector did not touch provider", g)
	}
}

type waitingSelectionDNS struct {
	resolver.Resolver
	ready chan struct{}
}

func (d waitingSelectionDNS) Invalid() bool { return true }
func (d waitingSelectionDNS) LookupIP(ctx context.Context, _ string) ([]netip.Addr, error) {
	close(d.ready)
	<-ctx.Done()
	return nil, ctx.Err()
}
func (d waitingSelectionDNS) LookupIPv4(ctx context.Context, h string) ([]netip.Addr, error) {
	return d.LookupIP(ctx, h)
}

func TestServiceSelectionCancelRuleDNS(t *testing.T) {
	cfg, _, issue := runtimeConfig([]byte("mode: rule\nport: 7890\nrules: ['IP-CIDR,192.0.2.0/24,REJECT','MATCH,REJECT']\n"))
	if issue != "" {
		t.Fatal(issue)
	}
	defer closeProviders(cfg)
	rt := serviceTestRuntime(t, cfg)
	rt.services = make(chan struct{}, 1)
	old := resolver.DefaultResolver
	defer func() { resolver.DefaultResolver = old }()
	dns := waitingSelectionDNS{old, make(chan struct{})}
	resolver.DefaultResolver = dns
	s := selectionSpec("", "http://slow.example.org/")
	s.Reference = true
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan comparisonResult, 1)
	go func() { done <- rt.compareControl(ctx, s) }()
	select {
	case <-dns.ready:
	case g := <-done:
		t.Fatal("no DNS", g)
	case <-time.After(2 * time.Second):
		cancel()
		<-done
		t.Fatal("no DNS")
	}
	start := time.Now()
	cancel()
	g := <-done
	if time.Since(start) > 500*time.Millisecond || len(rt.services) != 0 || g.Code != 0 {
		t.Fatal("rule DNS did not drain", time.Since(start), g)
	}
}

func TestServiceSelectionWriteBudget(t *testing.T) {
	if testing.Short() {
		t.Skip("native ten second budget")
	}
	p := mockConnect(t, "wl_stall", 204, "")
	rt := selectionRuntime(t)
	s := selectionSpec("wl_stall", "http://127.0.0.1:9/")
	s.Timeout = 30
	start := time.Now()
	g := rt.runComparison(t.Context(), s, rows(p.def), func(x C.Proxy) C.Proxy { return slowWriteProxy{x, make(chan struct{})} })
	if elapsed := time.Since(start); elapsed < 9*time.Second || elapsed > 12*time.Second || g.Code != 0 || p.calls.Load() != 1 {
		t.Fatal("unexpected handshake budget", elapsed, g)
	}
}
