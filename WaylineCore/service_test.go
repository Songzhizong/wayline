package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

func serviceTestRuntime(t *testing.T, cfg *runtimePlan) *localRuntime {
	t.Helper()
	cfg.observeServices()
	prev, providers := tunnel.UpdateProxies(cfg.Proxies, cfg.Providers)
	r, s, p := tunnel.UpdateRules(cfg.Rules, cfg.SubRules, cfg.RuleProviders)
	t.Cleanup(func() {
		tunnel.UpdateRules(r, s, p)
		tunnel.UpdateProxies(prev, providers)
	})
	tunnel.OnRunning()
	rt := &localRuntime{Tunnel: tunnel.Tunnel, active: cfg, delays: make(chan struct{}, 1)}
	rt.ready.Store(true)
	return rt
}

func TestServiceHTTP(t *testing.T) {
	rt := serviceTestRuntime(t, &runtimePlan{Config: &config.Config{Proxies: map[string]C.Proxy{"DIRECT": adapter.NewProxy(outbound.NewDirect())}}})
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/start":
			http.Redirect(w, r, "/end", 302)
		case "/loop":
			http.Redirect(w, r, "/loop", 301)
		case "/wait":
			<-r.Context().Done()
		default:
			w.WriteHeader(403)
		}
	})
	server := httptest.NewServer(handler)
	defer server.Close()
	secure := httptest.NewTLSServer(handler)
	defer secure.Close()
	for _, tc := range []struct {
		url     string
		follow  bool
		code    int
		failure string
	}{
		{server.URL + "/start", false, 302, ""},
		{server.URL + "/start", true, 403, ""},
		{server.URL + "/loop", true, 0, "redirect"},
		{secure.URL, true, 0, "tls"},
		{server.URL + "/wait", true, 0, "timeout"},
	} {
		report := rt.service(context.Background(), serviceRequest{Address: tc.url, Method: "GET", Follow: tc.follow, Timeout: 1, Proxy: "DIRECT"})
		if len(report.Samples) == 0 {
			t.Fatal("missing service diagnostics")
		}
		last := report.Samples[len(report.Samples)-1]
		if len(last.Steps) == 0 || last.Hop != len(report.Samples)-1 {
			t.Fatalf("missing hop timing: %+v", report.Samples)
		}
		phase := last.Steps[len(last.Steps)-1].Phase
		if (tc.failure == "timeout" && (!last.Failed || phase != "headers")) ||
			(tc.failure == "tls" && (!last.Failed || phase != "tls")) ||
			(tc.failure == "" && (last.Failed || phase != "headers")) {
			t.Fatalf("wrong terminal phase: %+v", last)
		}
		if report.Code != tc.code || report.Failure != tc.failure {
			t.Errorf("expected %d %s, got %+v", tc.code, tc.failure, report)
		}
	}

	rt.delayOnly = true
	rt.delays = make(chan struct{}, 1)
	rt.active.Proxies["wl_n_test"] = rt.active.Proxies["DIRECT"]
	for _, tc := range []struct {
		proxy, method string
		follow        bool
		status        int
	}{
		{"", "HEAD", false, 403},
		{"DIRECT", "HEAD", false, 403},
		{"wl_n_test", "GET", false, 403},
		{"wl_n_test", "HEAD", true, 403},
		{"wl_n_test", "HEAD", false, 200},
	} {
		body, _ := json.Marshal(serviceRequest{Address: server.URL + "/start", Method: tc.method, Proxy: tc.proxy, Timeout: 1, Follow: tc.follow})
		w := httptest.NewRecorder()
		rt.handle(nil, w, httptest.NewRequest("POST", "/wayline/probe", bytes.NewReader(body)))
		if w.Code != tc.status {
			t.Fatalf("unexpected status: %d", w.Code)
		}
		var result serviceResponse
		if tc.status == 200 && (json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Code != 302 || result.Milliseconds < 1 || len(result.Samples) != 0) {
			t.Fatal("expected one proxied HEAD response without redirect")
		}
	}
}

func TestStandaloneServiceComparison(t *testing.T) {
	rt := serviceTestRuntime(t, &runtimePlan{Config: &config.Config{Proxies: map[string]C.Proxy{"wl_node": adapter.NewProxy(outbound.NewDirect())}}})
	rt.delayOnly = true
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.UserAgent() != "Wayline/1.0" || r.Method != r.URL.Query().Get("method") {
			t.Error("service method or user agent changed")
		}
		if r.URL.Path == "/start" {
			http.Redirect(w, r, "/end?method="+r.Method, 302)
			return
		}
		w.WriteHeader(403)
	}))
	defer server.Close()
	for _, tc := range []struct {
		proxy, method     string
		follow, reference bool
		status, code      int
	}{
		{"wl_node", "GET", true, false, 200, 403},
		{"wl_node", "HEAD", false, false, 200, 302},
		{"DIRECT", "GET", true, false, 403, 0},
		{"", "GET", true, false, 403, 0},
		{"wl_node", "GET", true, true, 403, 0},
	} {
		body, _ := json.Marshal(serviceRequest{Address: server.URL + "/start?method=" + tc.method, Method: tc.method,
			Proxy: tc.proxy, Timeout: 2, Follow: tc.follow, Reference: tc.reference})
		w := httptest.NewRecorder()
		rt.handle(nil, w, httptest.NewRequest("POST", "/wayline/compare", bytes.NewReader(body)))
		var result serviceResponse
		if w.Code != tc.status || (w.Code == 200 && (json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Code != tc.code)) {
			t.Fatalf("unexpected result for %+v: %d %+v", tc, w.Code, result)
		}
	}
}

func TestServiceUserAgent(t *testing.T) {
	rt := serviceTestRuntime(t, &runtimePlan{Config: &config.Config{Proxies: map[string]C.Proxy{"DIRECT": adapter.NewProxy(outbound.NewDirect())}}})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.UserAgent() != "Wayline/1.0" {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		if r.URL.Path == "/start" {
			http.Redirect(w, r, "/end", http.StatusTemporaryRedirect)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	for _, method := range []string{"GET", "HEAD"} {
		report := rt.service(context.Background(), serviceRequest{
			Address: server.URL + "/start", Method: method, Follow: true, Timeout: 2, Proxy: "DIRECT",
		})
		if report.Code != http.StatusNoContent || len(report.Samples) != 2 {
			t.Errorf("%s: missing Wayline identity on initial request or redirect: %+v", method, report)
		}
	}
}

// Two real HTTP CONNECT handshakes followed by a HEAD on the same socket.
// No Internet access, direct fallback, or independent single-hop probes.
func TestChainTiming(t *testing.T) {
	var failExit atomic.Bool
	relay := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "CONNECT" || r.Host != "127.0.0.1:23456" {
			t.Error("missing relay")
			return
		}
		c, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(3 * time.Second))
		respond := func(status string) {
			rw.WriteString("HTTP/1.1 " + status + "\r\n\r\n")
			rw.Flush()
		}
		time.Sleep(15 * time.Millisecond)
		respond("200 OK")
		exit, err := http.ReadRequest(rw.Reader)
		if err != nil || exit.Method != "CONNECT" || exit.Host != "127.0.0.1:34567" {
			t.Error("missing exit")
			return
		}
		if failExit.Load() {
			respond("403 Forbidden")
			return
		}
		time.Sleep(30 * time.Millisecond)
		respond("200 OK")
		req, err := http.ReadRequest(rw.Reader)
		if err != nil || req.Method != "HEAD" || req.URL.Path != "/health" {
			t.Error("missing target")
			return
		}
		respond("204 No Content")
	}))
	defer relay.Close()
	proxies := map[string]C.Proxy{}
	for _, x := range []struct {
		name string
		port int
		via  string
	}{
		{"wl_relay", relay.Listener.Addr().(*net.TCPAddr).Port, ""},
		{"wl_chain", 23456, "wl_relay"},
	} {
		p, err := adapter.ParseProxy(map[string]any{"name": x.name, "server": "127.0.0.1", "type": "http", "port": x.port, "dialer-proxy": x.via}, adapter.WithTunnelForAPI(tunnel.Tunnel))
		if err != nil {
			t.Fatal(err)
		}
		proxies[x.name] = p
	}
	cfg := &runtimePlan{Config: &config.Config{Proxies: proxies}}
	instrumentRelays(proxies)
	rt := serviceTestRuntime(t, cfg)
	spec := serviceRequest{Address: "http://127.0.0.1:34567/health", Method: "HEAD", Proxy: "wl_chain", Timeout: 60}
	probe := func(request serviceRequest, status int) serviceResponse {
		t.Helper()
		body, err := json.Marshal(request)
		if err != nil {
			t.Fatal(err)
		}
		w := httptest.NewRecorder()
		rt.handle(nil, w, httptest.NewRequest("POST", "/wayline/probe", bytes.NewReader(body)))
		if w.Code != status || len(rt.measurements) != 0 {
			t.Fatalf("unexpected probe status %d or leaked measurement", w.Code)
		}
		var result serviceResponse
		if status == 200 && json.Unmarshal(w.Body.Bytes(), &result) != nil {
			t.Fatal("invalid diagnostic response")
		}
		return result
	}
	bad := spec
	bad.Generation++
	probe(bad, 503)
	bad = spec
	bad.Proxy = "wl_relay"
	probe(bad, 403)
	bad.Proxy = "DIRECT"
	probe(bad, 403)
	bad = spec
	bad.Follow = true
	probe(bad, 403)
	for _, temporary := range []bool{false, true} {
		rt.delayOnly = temporary
		failExit.Store(false)
		result := probe(spec, 200)
		if result.Code != 204 || result.RelayMS < 15 || result.ExitMS < 30 || result.Milliseconds < result.RelayMS+result.ExitMS {
			t.Fatalf("missing stages %+v", result)
		}
		failExit.Store(true)
		result = probe(spec, 200)
		if result.Failure == "" || result.RelayMS < 15 || result.ExitMS != 0 {
			t.Fatalf("bad partial result %+v", result)
		}
		if len(proxies["wl_chain"].DelayHistory()) != 0 || len(proxies["wl_relay"].DelayHistory()) != 0 {
			t.Fatal("diagnosis changed health history")
		}
	}
}

func TestServiceOtherTrafficRematch(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) }))
	defer server.Close()
	const text = `mode: rule
wayline-other-traffic: 2
rules:
 - IP-CIDR,127.0.0.1/32,wl_follow_0,no-resolve
 - NETWORK,TCP,REJECT
 - NETWORK,TCP,DIRECT
 - MATCH,REJECT
`
	var live *runtimePlan
	for _, stage := range []string{"startup", "reload"} {
		cfg := new(runtimePlan)
		if d := checkedConfig([]byte(text), cfg, live); d != nil {
			t.Fatalf("%s: %+v", stage, d)
		}
		rt := serviceTestRuntime(t, cfg)
		result := rt.service(t.Context(), serviceRequest{Address: server.URL, Method: "GET", Timeout: 3})
		if result.Code != 204 || result.Exit != "DIRECT" || result.Rule != "Network" {
			t.Fatalf("%s: %+v", stage, result)
		}
		live = cfg
	}
}
