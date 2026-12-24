package main

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/component/ca"
	"github.com/metacubex/mihomo/tunnel"
)

func TestDelayAddress(t *testing.T) {
	for _, address := range []string{
		"http://cp.cloudflare.com/generate_204", "https://speed.example.org/check",
		"http://example.org/?q=1", "https://example.org/?", "HTTP://example.org:8080/204", "https://[2001:db8::1]:8443/a%20b",
	} {
		if !allowedDelay(address) {
			t.Errorf("valid delay address rejected: %s", address)
		}
	}
	for i, address := range []string{
		"", "file:///test", "http:///204", "http://user@example.org/",
		"http://example.org:0/", "https://example.org:65536/", "http://example.org:bad/",
		"https://example.org/#",
		"https://example.org/#test", "http://example.org/" + strings.Repeat("a", 4096),
	} {
		if allowedDelay(address) {
			t.Errorf("invalid delay address accepted at index %d", i)
		}
	}
}

func TestDelayCustomHTTPS(t *testing.T) {
	target := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodHead || r.URL.Path != "/probe" {
			t.Error("unexpected probe request")
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer target.Close()
	if err := ca.AddCertificate(string(target.Certificate().Raw)); err != nil {
		t.Fatal(err)
	}
	defer ca.ResetCertificate()
	cfg, _, code := runtimeConfig([]byte("mode: rule\nport: 7890\nrules: ['MATCH,DIRECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	prev, providers := tunnel.UpdateProxies(cfg.Proxies, cfg.Providers)
	defer tunnel.UpdateProxies(prev, providers)
	rt := &localRuntime{active: cfg, delays: make(chan struct{}, 1)}
	rt.ready.Store(true)
	path := "/proxies/DIRECT/delay?generation=0&timeout=3000&url=" + url.QueryEscape(target.URL+"/probe")
	for _, delayOnly := range []bool{false, true} {
		rt.delayOnly = delayOnly
		w := httptest.NewRecorder()
		rt.handle(nil, w, httptest.NewRequest("GET", path, nil))
		if w.Code != 200 {
			t.Errorf("delayOnly=%t, status=%d", rt.delayOnly, w.Code)
		}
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
	rt := serviceTestRuntime(t, cfg)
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
	r := <-result
	if r.Failure == "timeout" {
		t.Error("caller cancellation reported as timeout")
	}
	if len(r.Samples) != 1 || !r.Samples[0].Failed || len(r.Samples[0].Steps) == 0 || r.Samples[0].Steps[len(r.Samples[0].Steps)-1].Phase != "tlsReply" {
		t.Fatalf("missing stalled TLS reply: %+v", r.Samples)
	}
	// The peer withholds its TLS response. Cancelling the check must also
	// close the handshake socket, without waiting for a reply from the peer.
	peer.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := io.Copy(io.Discard, peer); err != nil {
		t.Fatalf("stalled handshake still open after cancellation: %v", err)
	}
}

// The native proxy updates delay history for the actual target, keeps
// redirects disabled and treats a received non-2xx response as reachable.
func TestDelayUsesNativeHistory(t *testing.T) {
	old := adapter.UnifiedDelay.Load()
	adapter.UnifiedDelay.Store(true)
	defer adapter.UnifiedDelay.Store(old)
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.Method != "HEAD" || r.URL.Path != "/check" {
			t.Error("unexpected measurement request")
		}
		w.Header().Set("Location", "/other")
		w.WriteHeader(302)
	}))
	defer server.Close()
	cfg, _, code := runtimeConfig([]byte("mode: rule\nport: 7890\nrules: ['MATCH,DIRECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	rt := serviceTestRuntime(t, cfg)
	target := server.URL + "/check"
	proxy := cfg.Proxies["DIRECT"]
	// Keep a native control sample and verify that the controller performs
	// two new HEADs without replacing that sample or following the redirect.
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	native, err := proxy.URLTest(ctx, target, nil)
	before := proxy.DelayHistory()
	if err != nil || native == 0 || calls.Load() != 2 || len(before) != 1 || before[0].Delay != native || proxy.LastDelayForTestUrl(target) != native {
		t.Fatal("missing native control sample")
	}
	w := httptest.NewRecorder()
	rt.delay(w, httptest.NewRequest("GET", "/proxies/DIRECT/delay?generation=0&timeout=60000&url="+url.QueryEscape(target), nil), "DIRECT")
	var result struct{ Delay uint16 }
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Delay == 0 || calls.Load() != 4 ||
		!slices.Equal(proxy.DelayHistory(), before) || !slices.Equal(proxy.ExtraDelayHistories()[target].History, before) {
		t.Fatalf("native URLTest not reflected: status=%d calls=%d", w.Code, calls.Load())
	}
}

func TestDelayRespectsNativeTimeout(t *testing.T) {
	old := adapter.UnifiedDelay.Load()
	adapter.UnifiedDelay.Store(true)
	defer adapter.UnifiedDelay.Store(old)
	var count atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if count.Add(1) == 1 {
			w.WriteHeader(204)
			return
		}
		<-r.Context().Done()
	}))
	defer server.Close()
	cfg, _, code := runtimeConfig([]byte("mode: rule\nport: 7890\nrules: ['MATCH,DIRECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	rt := serviceTestRuntime(t, cfg)
	w := httptest.NewRecorder()
	rt.delay(w, httptest.NewRequest("GET", "/proxies/DIRECT/delay?generation=0&timeout=400&url="+url.QueryEscape(server.URL), nil), "DIRECT")
	if w.Code != 504 || count.Load() != 2 {
		t.Fatalf("unexpected timeout status=%d calls=%d", w.Code, count.Load())
	}
}
