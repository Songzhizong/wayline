//go:build wayline_compare

package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
)

// Slot 0 of the second pool sorts first. The first pool still supplies
// the group's URL and the second pool's own check must fail its status.
func TestProviderCompareHealth(t *testing.T) {
	old := adapter.UnifiedDelay.Load()
	adapter.UnifiedDelay.Store(false)
	defer adapter.UnifiedDelay.Store(old)
	const count = 24
	var segments, pools []string
	for index, path := range []string{"first", "second"} {
		var nodes []string
		for i := range count {
			name := fmt.Sprintf("N%02d-%d", i, index)
			nodes = append(nodes, "{name: "+name+", type: direct}")
			if index == 0 {
				segments = append(segments, fmt.Sprintf("^N%02d-1$", i), fmt.Sprintf("^N%02d-0$", i))
			}
		}
		pools = append(pools, fmt.Sprintf("  P%d: {type: inline, payload: [%s], health-check: {enable: true, url: https://example.org/%s, expected-status: %d, interval: 60}}", index, strings.Join(nodes, ","), path, []int{204, 403}[index]))
	}
	raw := "mode: rule\nproxy-providers:\n" + strings.Join(pools, "\n") +
		"\nproxy-groups: [{name: Both, type: url-test, use: [P0,P1], filter: '" + strings.Join(segments, "\x60") + "'}]\nrules: ['MATCH,Both']"
	compiled := compileProviderFixture(t, raw)
	if d := check(compiled); d != nil {
		t.Fatal(d.Code)
	}
	for _, tc := range []struct{ name, text string }{{"original", raw}, {"compiled", string(compiled)}, {"retire", string(compiled)}} {
		t.Run(tc.name, func(t *testing.T) {
			var active, peak, first, second atomic.Int32
			drained := make(chan struct{})
			var retiring atomic.Bool
			gate := make(chan struct{})
			release := sync.OnceFunc(func() { close(gate) })
			full := make(chan struct{}, 1)
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodHead {
					t.Error("unexpected method")
				}
				switch r.URL.Path {
				case "/first":
					first.Add(1)
				case "/second":
					second.Add(1)
				default:
					t.Error("unexpected health URL")
				}
				n := active.Add(1)
				defer func() {
					if active.Add(-1) == 0 && retiring.Load() {
						close(drained)
					}
				}()
				for p := peak.Load(); n > p && !peak.CompareAndSwap(p, n); p = peak.Load() {
				}
				if n == 20 {
					select {
					case full <- struct{}{}:
					default:
					}
				}
				select {
				case <-gate:
					w.WriteHeader(http.StatusNoContent)
				case <-r.Context().Done():
				}
			}))
			defer upstream.Close()
			defer release()
			// Only the synthetic fixtures above may reach this parser. Check
			// every endpoint before allowing any native health task to run.
			if strings.Contains(strings.ReplaceAll(tc.text, "https://example.org", ""), "://") {
				t.Fatal("unexpected URL in fixture")
			}
			local := []byte(strings.ReplaceAll(tc.text, "https://example.org", upstream.URL))
			cfg, err := parseOffline(local)
			if err != nil {
				t.Fatal("could not parse health fixture")
			}
			retire := sync.OnceFunc(func() { closeProviders(&runtimePlan{Config: cfg}) })
			defer retire()
			var group *outboundgroup.URLTest
			for _, p := range cfg.Proxies {
				if g, ok := p.Adapter().(*outboundgroup.URLTest); ok {
					group = g
				}
			}
			if group == nil || len(group.Providers()) != 2 || len(group.Proxies()) != 2*count {
				t.Fatal("group or provider count changed")
			}
			for i, p := range group.Providers() {
				if p.HealthCheckURL() != upstream.URL+[]string{"/first", "/second"}[i] || p.Count() != count {
					t.Fatal("health URL or count changed")
				}
				for j, proxy := range p.Proxies() {
					if group.Proxies()[2*j+1-i] != proxy {
						t.Fatal("unexpected native member order")
					}
				}
			}
			// Public HealthCheck runs a single cycle without starting timers.
			var tasks sync.WaitGroup
			for _, p := range group.Providers() {
				tasks.Go(p.HealthCheck)
			}
			select {
			case <-full:
			case <-time.After(4 * time.Second):
				release()
				tasks.Wait()
				t.Fatal("both native pools did not reach the barrier")
			}
			if tc.name == "retire" {
				// Retire while both workers are blocked. The new graph must
				// own separate members with no history from the retired tasks.
				next, err := parseOffline(local)
				if err != nil {
					t.Fatal("replacement parse failed")
				}
				defer closeProviders(&runtimePlan{Config: next})
				retiring.Store(true)
				retire()
				tasks.Wait()
				select {
				case <-drained:
				case <-time.After(3 * time.Second):
					t.Fatal("retired health requests still active")
				}
				if first.Load()+second.Load() != 20 || active.Load() != 0 {
					t.Fatal("retired pool started more work")
				}
				for _, pool := range next.Providers {
					for _, proxy := range pool.Proxies() {
						if len(proxy.DelayHistory()) != 0 {
							t.Fatal("stale health history")
						}
					}
				}
				return
			}
			release()
			tasks.Wait()
			if first.Load() != count || second.Load() != count || peak.Load() != 20 || active.Load() != 0 {
				t.Fatalf("requests %d/%d, peak %d, active %d", first.Load(), second.Load(), peak.Load(), active.Load())
			}
			for i, p := range group.Providers() {
				for _, proxy := range p.Proxies() {
					if len(proxy.ExtraDelayHistories()[p.HealthCheckURL()].History) != 1 || proxy.AliveForTestUrl(p.HealthCheckURL()) != (i == 0) || len(proxy.ExtraDelayHistories()) != 1 {
						t.Fatal("health status or history crossed provider boundaries")
					}
				}
			}
			data, err := group.MarshalJSON()
			var state struct{ TestURL, Now string }
			if err != nil || json.Unmarshal(data, &state) != nil || state.TestURL != upstream.URL+"/first" {
				t.Fatal("group inherited wrong test URL")
			}
			for _, proxy := range group.Providers()[0].Proxies() {
				if proxy.Name() == state.Now {
					return
				}
			}
			t.Fatal("selected provider without a successful check")
		})
	}
}

// The compatible provider is built before group exclusions. Its DIRECT
// member must still be checked but must never reappear in the selector.
// The second and third segments see the previous override in the same row.
func TestProviderCompareExplicitHealth(t *testing.T) {
	old := adapter.UnifiedDelay.Load()
	adapter.UnifiedDelay.Store(false)
	defer adapter.UnifiedDelay.Store(old)
	for _, tc := range []struct {
		name, options, exclude string
		count                  int
	}{
		{"visible", "", "", 1},
		{"hidden", "", ", exclude-filter: '^DIRECT$'", 1},
		{"repeated", "filter: '^A\x60^X\x60^XX', override: {additional-prefix: X}, ", ", exclude-filter: '^DIRECT$'", 3},
	} {
		t.Run(tc.name, func(t *testing.T) {
			const base = "https://example.org/check"
			raw := fmt.Sprintf("mode: rule\nproxy-providers:\n  P: {type: inline, %spayload: [{name: A, type: direct}], health-check: {enable: true, url: %s, interval: 60, expected-status: 204}}\nproxy-groups: [{name: Pick, type: url-test, use: [P], proxies: [DIRECT], expected-status: 403%s}]\nrules: ['MATCH,Pick']", tc.options, base, tc.exclude)
			compiled := compileProviderFixture(t, raw)
			if d := check(compiled); d != nil {
				t.Fatal(d.Code)
			}
			for _, text := range []string{raw, string(compiled)} {
				var hits atomic.Int32
				upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if r.Method != http.MethodHead || r.URL.Path != "/check" {
						t.Error("wrong health request")
					}
					hits.Add(1)
					w.WriteHeader(204)
				}))
				defer upstream.Close()
				if strings.Contains(strings.ReplaceAll(text, base, ""), "://") {
					t.Fatal("unexpected URL")
				}
				local := upstream.URL + "/check"
				cfg, err := parseOffline([]byte(strings.ReplaceAll(text, base, local)))
				if err != nil {
					t.Fatal("parse failed")
				}
				defer closeProviders(&runtimePlan{Config: cfg})
				group := cfg.Proxies[cfg.Rules[len(cfg.Rules)-1].Adapter()].Adapter().(*outboundgroup.URLTest)
				for _, p := range group.Providers() {
					if p.HealthCheckURL() != local {
						t.Fatal("wrong inherited URL")
					}
					p.HealthCheck()
				}
				direct := cfg.Proxies["DIRECT"]
				visible := group.Proxies()
				offset := 0
				if tc.exclude == "" {
					offset = 1
				}
				if len(visible) != tc.count+offset || (offset == 1 && visible[0] != direct) {
					t.Fatal("incorrect visibility")
				}
				if len(group.Providers()) != 2 || int(hits.Load()) != 1+tc.count || len(direct.ExtraDelayHistories()[local].History) != 1 || direct.AliveForTestUrl(local) {
					t.Fatalf("providers=%d HEAD=%d DIRECT history=%d", len(group.Providers()), hits.Load(), len(direct.ExtraDelayHistories()[local].History))
				}
				pool := group.Providers()[1].Proxies()
				if len(pool) != tc.count || group.Providers()[0].Count() != 1 || group.Providers()[0].Proxies()[0] != direct {
					t.Fatal("provider membership changed")
				}
				var state struct{ TestURL, Now string }
				data, err := group.MarshalJSON()
				if err != nil || json.Unmarshal(data, &state) != nil || state.TestURL != local {
					t.Fatal("test URL changed")
				}
				selected := false
				for i, item := range pool {
					if visible[offset+i] != item || len(item.ExtraDelayHistories()[local].History) != 1 || !item.AliveForTestUrl(local) {
						t.Fatal("health history or order changed")
					}
					selected = selected || item.Name() == state.Now
				}
				if !selected {
					t.Fatal("selected member with failed status")
				}
			}
		})
	}
}

// The compatible provider checks DIRECT, A, A, B. With multiple providers
// and segments only A, B are selectable. Neither fact implies the other.
func TestProviderCompareHealthWeights(t *testing.T) {
	old := adapter.UnifiedDelay.Swap(false)
	defer adapter.UnifiedDelay.Store(old)
	for _, mode := range []string{"url-test", "fallback", "load-balance"} {
		t.Run(mode, func(t *testing.T) {
			const url = "https://example.org/check"
			raw := "proxies: [{name: A, type: direct}, {name: B, type: direct}]\nproxy-providers: {P: {type: inline, payload: [{name: C, type: direct}]}}\nproxy-groups: [{name: Pick, type: " + mode + ", proxies: [DIRECT], exclude-filter: '^DIRECT$', include-all-proxies: true, use: [P], filter: '^A\x60^(A|B)$', url: " + url + "}]\nrules: ['MATCH,Pick']"
			compiled := compileProviderFixture(t, raw)
			if d := check(compiled); d != nil {
				t.Error(d.Code)
				return
			}
			for _, input := range []string{raw, string(compiled)} {
				var heads atomic.Int32
				s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if r.Method != http.MethodHead || r.URL.Path != "/check" {
						t.Error("unexpected health check")
					}
					heads.Add(1)
					w.WriteHeader(204)
				}))
				defer s.Close()
				if strings.Contains(strings.ReplaceAll(input, url, ""), "://") {
					t.Fatal("unexpected URL")
				}
				local := s.URL + "/check"
				cfg, err := parseOffline([]byte(strings.ReplaceAll(input, url, local)))
				if err != nil {
					t.Fatal("parse failed")
				}
				defer closeProviders(&runtimePlan{Config: cfg})
				group := cfg.Proxies[cfg.Rules[len(cfg.Rules)-1].Adapter()].Adapter().(outboundgroup.ProxyGroup)
				providers, visible := group.Providers(), group.Proxies()
				if len(providers) != 2 || len(visible) != 2 {
					t.Fatal("provider or slot count changed")
				}
				for _, p := range providers {
					p.HealthCheck()
				}
				if heads.Load() != 4 || len(cfg.Proxies["DIRECT"].ExtraDelayHistories()[local].History) != 1 ||
					len(visible[0].ExtraDelayHistories()[local].History) != 2 || len(visible[1].ExtraDelayHistories()[local].History) != 1 {
					t.Fatal("health multiplicity changed", heads.Load())
				}
			}
		})
	}
}

// The default provider URL ignores extra task filters. A different URL
// trims each segment and would probe A despite the literal leading space.
func TestProviderCompareHealthFilterSpace(t *testing.T) {
	old := adapter.UnifiedDelay.Swap(false)
	defer adapter.UnifiedDelay.Store(old)
	const base = "https://example.org"
	raw := "proxy-providers: {P: {type: inline, payload: [{name: A, type: direct}], health-check: {enable: true, url: " + base + "/main}}}\nproxy-groups: [{name: Pick, type: select, use: [P], filter: ' ^A', empty-fallback: REJECT, url: " + base + "/main}]\nrules: ['MATCH,Pick']"
	extra := strings.Replace(raw, "REJECT, url: "+base+"/main", "REJECT, url: "+base+"/extra", 1)
	if string(compileProviderFixture(t, extra)) != "unsupported_filter" {
		t.Fatal("extra task lost its distinct filter")
	}
	compiled := compileProviderFixture(t, raw)
	if issue := check(compiled); issue != nil {
		t.Fatal(issue.Code)
	}
	for _, tc := range []struct {
		text       string
		extraHeads int32
	}{{raw, 0}, {string(compiled), 0}, {extra, 1}} {
		text := tc.text
		var main, other atomic.Int32
		s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != "HEAD" {
				t.Error("wrong method")
			}
			switch r.URL.Path {
			case "/main":
				main.Add(1)
			case "/extra":
				other.Add(1)
			default:
				t.Error("unexpected path")
			}
			w.WriteHeader(204)
		}))
		defer s.Close()
		if strings.Contains(strings.ReplaceAll(text, base, ""), "://") {
			t.Fatal("unexpected URL")
		}
		cfg, err := parseOffline([]byte(strings.ReplaceAll(text, base, s.URL)))
		if err != nil {
			t.Fatal(err)
		}
		defer closeProviders(&runtimePlan{Config: cfg})
		g := cfg.Proxies[cfg.Rules[len(cfg.Rules)-1].Adapter()].Adapter().(*outboundgroup.Selector)
		if g.Now() != "REJECT" || len(g.Providers()) != 1 {
			t.Fatal("wrong fallback")
		}
		g.Providers()[0].HealthCheck()
		if main.Load() != 1 || other.Load() != tc.extraHeads {
			t.Fatal("wrong health targets", main.Load(), other.Load())
		}
	}
}
