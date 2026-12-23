package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	C "github.com/metacubex/mihomo/constant"
)

// The fixture listener is reachable only through the live adapter.
type liveServiceProxy struct {
	C.Proxy
	address string
	calls   atomic.Int32
}

func (p *liveServiceProxy) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	p.calls.Add(1)
	c, err := (&net.Dialer{}).DialContext(ctx, "tcp", p.address)
	if err != nil {
		return nil, err
	}
	time.Sleep(25 * time.Millisecond)
	return outbound.NewConn(c, p), nil
}

func TestServiceUsesLiveAdapter(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		time.Sleep(30 * time.Millisecond)
		w.WriteHeader(204)
	}))
	defer server.Close()
	_, port, _ := net.SplitHostPort(server.Listener.Addr().String())
	cfg, _, code := runtimeConfig([]byte("mode: rule\nport: 7890\nproxies: [{name: wl_node, type: http, server: entry.example.org, port: " + port + "}]\nrules: ['MATCH,DIRECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	live := &liveServiceProxy{Proxy: cfg.Proxies["wl_node"], address: server.Listener.Addr().String()}
	cfg.Proxies["wl_node"] = live
	rt := serviceTestRuntime(t, cfg)
	report := rt.service(context.Background(), serviceRequest{Address: "http://example.org/check", Method: "GET", Timeout: 1, Proxy: "wl_node"})
	if live.calls.Load() != 1 || report.Code != 204 || len(report.Samples) != 1 {
		t.Fatalf("live adapter skipped: %+v", report)
	}
	steps := report.Samples[0].Steps
	if len(steps) != 5 || steps[1].Phase != "tcp" || steps[2].Phase != "tunnel" || steps[2].MS < 20 || steps[4].Phase != "headers" || steps[4].MS < 25 {
		t.Fatalf("unexpected timings: %+v", steps)
	}
	data, err := json.Marshal(report.Samples)
	if err != nil || strings.Contains(string(data), "example.org") || strings.Contains(string(data), "127.0.0.1") || strings.Contains(string(data), "wl_node") {
		t.Fatal("diagnostics exposed endpoint")
	}
}

type transientServiceProxy struct {
	C.Proxy
	calls atomic.Int32
}

func (p *transientServiceProxy) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	if p.calls.Add(1) == 1 {
		return nil, errors.New("temporary fixture failure")
	}
	return p.Proxy.DialContext(ctx, m)
}

func TestServiceNativeRetry(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/start" {
			http.Redirect(w, r, "/finish", 302)
			return
		}
		if r.URL.Path == "/blocked" {
			http.Redirect(w, r, "http://127.0.0.1:1/", 302)
			return
		}
		w.WriteHeader(204)
	}))
	defer server.Close()
	cfg, _, code := runtimeConfig([]byte("mode: rule\nport: 7890\nproxies: [{name: wl_node, type: http, server: 127.0.0.1, port: 9}]\nrules: ['DST-PORT,9,wl_node','MATCH,REJECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	live := &liveServiceProxy{Proxy: cfg.Proxies["wl_node"], address: server.Listener.Addr().String()}
	adapter := &transientServiceProxy{Proxy: live}
	cfg.Proxies["wl_node"] = adapter
	rt := serviceTestRuntime(t, cfg)
	for _, proxy := range []string{"", "wl_node"} {
		adapter.calls.Store(0)
		got := rt.service(context.Background(), serviceRequest{Address: "http://127.0.0.1:9/start", Method: "GET", Timeout: 2, Proxy: proxy, Follow: true})
		if got.Code != 204 || got.Exit != "wl_node" || adapter.calls.Load() != 3 || len(got.Samples) != 3 ||
			!got.Samples[0].Failed || got.Samples[0].Retry || !got.Samples[1].Retry || got.Samples[1].Failed ||
			got.Samples[2].Hop != 1 || got.Samples[2].Retry || (proxy == "" && got.Rule == "") {
			t.Fatalf("native retry and redirect not preserved: calls=%d report=%+v", adapter.calls.Load(), got)
		}
	}
	blocked := rt.service(context.Background(), serviceRequest{Address: "http://127.0.0.1:9/blocked", Method: "GET", Timeout: 2, Follow: true})
	if blocked.Failure == "" || adapter.calls.Load() != 4 {
		t.Fatal("redirect bypassed rule matching")
	}
}
