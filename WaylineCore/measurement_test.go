package main

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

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
