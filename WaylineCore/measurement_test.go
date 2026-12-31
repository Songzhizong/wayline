package main

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/tunnel"
)

func isolatedDelay(ctx context.Context, rt *localRuntime, target, payload string) int {
	w := httptest.NewRecorder()
	path := "/proxies/wl_exit/delay?generation=1&timeout=3000&url=" + url.QueryEscape(target)
	rt.handle(nil, w, httptest.NewRequestWithContext(ctx, "POST", path, strings.NewReader(payload)))
	return w.Code
}

func TestDelayUsesPrivatePath(t *testing.T) {
	peer := newHealthExit(t, 204, "")
	cfg := delayPlan(t, "proxies: [{name: wl_exit, type: reject}, {name: wl_relay, type: reject}]\n")
	rt := delayRuntime(t, false, cfg)
	exit := fmt.Sprintf("- {name: wl_exit, type: http, server: 127.0.0.1, port: %d, dialer-proxy: wl_relay}\n", peer.port)
	relay := "- {name: wl_relay, type: direct}\n"
	for _, payload := range []string{"", exit, relay, exit + relay + relay,
		exit + strings.Replace(relay, "direct", "http, server: 127.0.0.1, port: 23456, dialer-proxy: wl_exit", 1),
		exit + strings.Replace(relay, "direct", "ssh, private-key: example.pem", 1)} {
		if status := isolatedDelay(t.Context(), rt, healthURL, payload); status != 400 {
			t.Fatalf("invalid path received %d", status)
		}
	}
	if peer.heads.Load() != 0 {
		t.Fatal("rejected request dialed")
	}
	if status := isolatedDelay(t.Context(), rt, healthURL, exit+strings.Replace(relay, "direct", "direct, ca-file: example", 1)); status != 200 || peer.heads.Load() != 1 {
		t.Fatalf("did not use private relay: %d", status)
	}
	for _, key := range []string{"wl_exit", "wl_relay"} {
		if tunnel.Proxies()[key] != cfg.Proxies[key] || len(cfg.Proxies[key].DelayHistory()) != 0 {
			t.Fatal("probe changed the installed graph")
		}
	}
	if len(rt.measurements) != 0 || len(rt.delays) != 0 {
		t.Fatal("leaked measurement")
	}
}

func TestDelayUsesIsolatedCancellation(t *testing.T) {
	rt := delayRuntime(t, false, delayPlan(t, ""))
	arrived := make(chan struct{})
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(arrived)
		<-r.Context().Done()
	}))
	defer target.Close()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan int, 1)
	go func() { done <- isolatedDelay(ctx, rt, target.URL, "- {name: wl_exit, type: direct}") }()
	select {
	case <-arrived:
	case <-time.After(2 * time.Second):
		t.Fatal("missing isolated request")
	}
	rt.gate.Lock()
	for _, stop := range rt.measurements {
		stop()
	}
	rt.generation++
	rt.gate.Unlock()
	select {
	case status := <-done:
		if status != 503 || len(rt.delays) != 0 || len(rt.measurements) != 0 {
			t.Fatal("stale result or retained probe")
		}
	case <-time.After(time.Second):
		t.Fatal("measurement not cancelled")
	}
}

func TestDelayUsesPrivateRelayGroup(t *testing.T) {
	peer := newHealthExit(t, 204, "")
	rt := delayRuntime(t, false, delayPlan(t, ""))
	exit := fmt.Sprintf("- {name: wl_exit, type: http, server: 127.0.0.1, port: %d, dialer-proxy: wl_group}\n", peer.port)
	group := "- {name: wl_group, type: select, proxies: [REJECT, DIRECT], default-selected: DIRECT, empty-fallback: REJECT}\n"
	if status := isolatedDelay(t.Context(), rt, healthURL, group+exit); status != 200 || peer.heads.Load() != 1 {
		t.Fatalf("group relay failed: %d", status)
	}
	if status := isolatedDelay(t.Context(), rt, healthURL, strings.Replace(group, "selected: DIRECT", "selected: REJECT", 1)+exit); status == 200 || peer.heads.Load() != 1 {
		t.Fatalf("group choice ignored: %d", status)
	}
}

func TestDraftChainBorrowsInstalledSelection(t *testing.T) {
	peer := newHealthExit(t, 204, "")
	cfg := delayPlan(t, "proxy-groups: [{name: wl_group, type: select, proxies: [REJECT, DIRECT], empty-fallback: REJECT}]\n")
	rt := delayRuntime(t, false, cfg)
	group := cfg.Proxies["wl_group"]
	selector := group.Adapter().(*outboundgroup.Selector)
	payload := fmt.Sprintf("- {name: wl_group, wayline-live-group: true}\n- {name: wl_exit, type: http, server: 127.0.0.1, port: %d, dialer-proxy: wl_group}\n", peer.port)
	for _, choice := range []string{"DIRECT", "REJECT", "DIRECT"} {
		if err := selector.Set(choice); err != nil {
			t.Fatal(err)
		}
		status := isolatedDelay(t.Context(), rt, healthURL, payload)
		if (status == 200) != (choice == "DIRECT") || selector.Now() != choice || group != tunnel.Proxies()["wl_group"] || len(group.DelayHistory()) != 0 {
			t.Fatalf("choice %s returned %d", choice, status)
		}
	}
	rt.generation++
	if isolatedDelay(t.Context(), rt, healthURL, payload) != 503 || peer.heads.Load() != 2 {
		t.Fatal("stale generation dialed")
	}
}

func TestDraftChainLoadsProvider(t *testing.T) {
	peer := newHealthExit(t, 204, "")
	rt := delayRuntime(t, false, delayPlan(t, ""))
	dir := poolDirectory(t, "Providers")
	members := "[{name: Sample, type: direct}]"
	content := "proxies: " + members
	if err := os.WriteFile(filepath.Join(dir, "pool.yaml"), []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, content) }))
	defer server.Close()
	for _, tc := range []struct{ name, fields string }{
		{"wl_pp_sample", "type: inline, payload: " + members},
		{testPool, "type: file, path: pool.yaml, wayline-directory: " + dir},
		{testPool, "type: http, url: " + server.URL + ", wayline-directory: " + poolDirectory(t, "ProviderCache")},
	} {
		payload := fmt.Sprintf("- wayline-provider: {%s: {%s}}\n- {name: wl_group, type: select, use: [%s], filter: ^Sample, empty-fallback: REJECT}\n- {name: wl_exit, type: http, server: 127.0.0.1, port: %d, dialer-proxy: wl_group}\n", tc.name, tc.fields, tc.name, peer.port)
		if status := isolatedDelay(t.Context(), rt, healthURL, payload); status != 200 {
			t.Errorf("%s: status %d", tc.fields[:12], status)
		}
		if tunnel.Proxies()["wl_group"] != nil || rt.active.Providers[tc.name] != nil {
			t.Fatal("published temporary resource")
		}
	}
	if peer.heads.Load() != 3 {
		t.Fatal("missing full path requests")
	}
}

func TestDraftChainFollowsProviderRefresh(t *testing.T) {
	peer := newHealthExit(t, 204, "")
	dir := poolDirectory(t, "Providers")
	cfg := delayPlan(t, fmt.Sprintf("proxy-providers: {%s: {type: file, path: pool.yaml, wayline-directory: %s}}\nproxy-groups: [{name: wl_group, type: select, use: [%s], empty-fallback: REJECT}]\n", testPool, dir, testPool))
	rt := delayRuntime(t, false, cfg)
	pool := cfg.Providers[testPool]
	payload := fmt.Sprintf("- {name: wl_group, wayline-live-group: true}\n- {name: wl_exit, type: http, server: 127.0.0.1, port: %d, dialer-proxy: wl_group}\n", peer.port)
	for i, kind := range []string{"direct", "reject", "direct"} {
		content := "proxies: [{name: Sample, type: " + kind + "}]"
		if err := os.WriteFile(filepath.Join(dir, "pool.yaml"), []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
		if i == 0 {
			cfg.preview = true
			if code := cfg.startProviders(); code != "" {
				t.Fatal(code)
			}
		} else if err := pool.Update(); err != nil {
			t.Fatal(err)
		}
		if status := isolatedDelay(t.Context(), rt, healthURL, payload); (status == 200) != (kind == "direct") {
			t.Fatalf("refresh %d: %d", i, status)
		}
	}
	if peer.heads.Load() != 2 {
		t.Fatal("stale choice")
	}
}

func TestDraftChainCancelsPoolLoad(t *testing.T) {
	rt := delayRuntime(t, false, delayPlan(t, ""))
	arrived := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(arrived)
		select {
		case <-r.Context().Done():
		case <-time.After(5 * time.Second):
		}
	}))
	defer server.Close()
	payload := fmt.Sprintf("- wayline-provider: {%s: {type: http, url: %s, wayline-directory: %s}}\n- {name: wl_group, type: select, use: [%s], empty-fallback: REJECT}\n- {name: wl_exit, type: http, server: 127.0.0.1, port: 80, dialer-proxy: wl_group}\n", testPool, server.URL, poolDirectory(t, "ProviderCache"), testPool)
	done := make(chan int, 1)
	go func() { done <- isolatedDelay(t.Context(), rt, healthURL, payload) }()
	select {
	case <-arrived:
	case <-time.After(2 * time.Second):
		t.Fatal("no provider read")
	}
	rt.gate.Lock()
	for _, stop := range rt.measurements {
		stop()
	}
	rt.generation++
	rt.gate.Unlock()
	select {
	case status := <-done:
		if status != 503 || len(rt.measurements) != 0 {
			t.Fatal(status)
		}
	case <-time.After(time.Second):
		t.Fatal("pool load not cancelled")
	}
}
