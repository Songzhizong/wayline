package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

// Count actual TCP accepts, the proxy handshake and each HEAD separately.
// The loopback peer serves the target on the tunnel, without forwarding traffic.
func TestDelayUsesSingleServerDial(t *testing.T) {
	old := adapter.UnifiedDelay.Load()
	defer adapter.UnifiedDelay.Store(old)
	for _, test := range []struct {
		status  int
		unified bool
		stall   bool
	}{
		{401, false, false}, {403, false, false}, {405, false, false},
		{403, true, false}, {204, true, true},
	} {
		t.Run(fmt.Sprintf("%d/unified=%t/stall=%t", test.status, test.unified, test.stall), func(t *testing.T) {
			adapter.UnifiedDelay.Store(test.unified)
			var accepts, tunnels, heads atomic.Int32
			closed := make(chan struct{}, 2)
			peer := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodConnect || r.Host != "127.0.0.1:34567" {
					t.Error("unexpected CONNECT")
					return
				}
				tunnels.Add(1)
				conn, rw, err := w.(http.Hijacker).Hijack()
				if err != nil {
					t.Error(err)
					return
				}
				defer func() { conn.Close(); closed <- struct{}{} }()
				conn.SetDeadline(time.Now().Add(3 * time.Second))
				rw.WriteString("HTTP/1.1 200 OK\r\n\r\n")
				rw.Flush()
				for {
					req, err := http.ReadRequest(rw.Reader)
					if err != nil {
						return
					}
					if req.Method != http.MethodHead || req.RequestURI != "/health?check=1" {
						t.Error("unexpected target request")
						return
					}
					if heads.Add(1) == 2 && test.stall {
						continue // wait for the shared deadline to close this connection
					}
					fmt.Fprintf(rw, "HTTP/1.1 %d %s\r\nContent-Length: 0\r\n\r\n", test.status, http.StatusText(test.status))
					rw.Flush()
				}
			}))
			peer.Config.ConnState = func(_ net.Conn, state http.ConnState) {
				if state == http.StateNew {
					accepts.Add(1)
				}
			}
			peer.Start()
			defer peer.Close()
			proxy, err := adapter.ParseProxy(map[string]any{
				"name": "wl_server", "server": "127.0.0.1", "type": "http",
				"port": peer.Listener.Addr().(*net.TCPAddr).Port,
			})
			if err != nil {
				t.Fatal(err)
			}
			prev, providers := tunnel.UpdateProxies(map[string]C.Proxy{"wl_server": proxy}, nil)
			defer tunnel.UpdateProxies(prev, providers)
			rt := &localRuntime{delays: make(chan struct{}, 1)}
			rt.ready.Store(true)
			const target = "http://127.0.0.1:34567/health?check=1"
			w := httptest.NewRecorder()
			path := "/proxies/wl_server/delay?generation=0&timeout=500&url=" + url.QueryEscape(target)
			rt.delay(w, httptest.NewRequest("GET", path, nil), "wl_server")
			select {
			case <-closed:
			case <-time.After(time.Second):
				t.Fatal("tunnel left open after measurement")
			}
			expected := int32(1)
			if test.unified {
				expected++
			}
			if accepts.Load() != 1 || tunnels.Load() != 1 || heads.Load() != expected || len(proxy.DelayHistory()) != 0 || len(proxy.ExtraDelayHistories()) != 0 {
				t.Fatal("unexpected manual counts or health state")
			}
			t.Logf("manual dial=%d CONNECT=%d HEAD=%d history=0 controller=%d", accepts.Load(), tunnels.Load(), heads.Load(), w.Code)

			// Independent reference on the loaded adapter, same peer and budget.
			accepts.Store(0)
			tunnels.Store(0)
			heads.Store(0)
			ctx, cancel := context.WithTimeout(t.Context(), 500*time.Millisecond)
			defer cancel()
			native, err := proxy.URLTest(ctx, target, nil)
			select {
			case <-closed:
			case <-time.After(time.Second):
				t.Fatal("native control left tunnel open")
			}
			history := proxy.DelayHistory()
			t.Logf("native dial=%d CONNECT=%d HEAD=%d history=%d", accepts.Load(), tunnels.Load(), heads.Load(), len(history))
			if accepts.Load() != 1 || tunnels.Load() != 1 || heads.Load() != expected || len(history) != 1 {
				t.Fatal("unexpected native URLTest counts")
			}
			// Even when the second HEAD times out, v1.19.35 can keep a positive
			// history entry. The caller still needs the outer timeout.
			if err != nil || native == 0 || history[0].Delay != native || proxy.LastDelayForTestUrl(target) != history[0].Delay {
				t.Fatal("missing native history")
			}
			if test.stall {
				if w.Code != http.StatusGatewayTimeout {
					t.Fatal("native sample masked caller deadline")
				}
				return
			}
			var result struct{ Delay uint16 }
			if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Delay == 0 {
				t.Fatal("received response did not produce the native delay")
			}
		})
	}
}
