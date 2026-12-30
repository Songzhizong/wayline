package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/adapter/provider"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
)

// Feed raw display names only to the isolated upstream parser. Production
// candidates have already resolved filters and overrides to scoped identities.
func TestServiceProviderNativeOrdering(t *testing.T) {
	cfg, err := parseOffline([]byte(`
mode: rule
proxies: [{name: Local, type: http, server: 127.0.0.1, port: 8080}]
proxy-providers:
  Z:
    type: inline
    filter: '^raw'
    exclude-type: socks5
    dialer-proxy: Local
    override: {dialer-proxy: "", proxy-name: [{pattern: '^raw', target: ''}], additional-prefix: 'N-'}
    payload:
      - {name: rawB1, type: http, server: 127.0.0.1, port: 81}
      - {name: rawA1, type: http, server: 127.0.0.1, port: 82}
      - {name: rawA1, type: http, server: 127.0.0.1, port: 83}
      - {name: rawA3, type: socks5, server: 127.0.0.1, port: 84}
      - {name: ignored, type: http, server: 127.0.0.1, port: 85}
  A:
    type: inline
    payload:
      - {name: N-B2, type: http, server: 127.0.0.1, port: 86}
      - {name: N-A2, type: http, server: 127.0.0.1, port: 87}
proxy-groups:
  - {name: Explicit, type: select, proxies: [Local,DIRECT], filter: '^DIRECT$` + "\x60" + `^Local$'}
  - {name: Child, type: select, proxies: [DIRECT]}
  - {name: Parent, type: select, proxies: [Child,Local], exclude-type: Selector}
  - {name: Both, type: select, use: [Z,A], filter: '^N-A` + "\x60" + `^N-B', default-selected: N-A2}
  - {name: Mixed, type: select, proxies: [Local], use: [Z,A], filter: '^N-A` + "\x60" + `^N-B'}
  - {name: All, type: select, include-all-providers: true}
rules: ['MATCH,REJECT']
`))
	if err != nil {
		t.Fatal(err)
	}
	defer closeProviders(&runtimePlan{Config: cfg})
	members := cfg.Providers["Z"].Proxies()
	if len(members) != 2 || members[1].Addr() != "127.0.0.1:82" || members[1].ProxyInfo().DialerProxy != "" {
		t.Fatal("raw-name filtering, duplicate selection or dialer clearing changed")
	}
	for _, tc := range []struct {
		name, selected string
		want           []string
	}{
		{"Explicit", "Local", []string{"Local", "DIRECT"}},
		{"Parent", "Local", []string{"Local"}},
		{"Both", "N-A2", []string{"N-A1", "N-A2", "N-B1", "N-B2"}},
		{"Mixed", "N-A1", []string{"N-A1", "N-A2", "N-B1", "N-B2", "Local"}},
		{"All", "N-B2", []string{"N-B2", "N-A2", "N-B1", "N-A1"}},
	} {
		group := cfg.Proxies[tc.name].Adapter().(*outboundgroup.Selector)
		var got []string
		for _, p := range group.Proxies() {
			got = append(got, p.Name())
		}
		if !slices.Equal(got, tc.want) || group.Now() != tc.selected {
			t.Errorf("%s: got %v, selected %s", tc.name, got, group.Now())
		}
	}
}

func TestServiceProviderHealthIsolation(t *testing.T) {
	old := adapter.UnifiedDelay.Load()
	adapter.UnifiedDelay.Store(false)
	defer adapter.UnifiedDelay.Store(old)
	for _, shared := range []bool{true, false} {
		t.Run(fmt.Sprintf("shared=%t", shared), func(t *testing.T) {
			var heads atomic.Int32
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodHead {
					t.Error("unexpected method")
				}
				heads.Add(1)
				w.WriteHeader(http.StatusNoContent)
			}))
			defer upstream.Close()
			providers := map[string]P.ProxyProvider{}
			proxies := map[string]C.Proxy{"REJECT": adapter.NewProxy(outbound.NewReject())}
			var members []C.Proxy
			for i, expected := range []string{"204", "403"} {
				key := "one"
				if !shared && i == 1 {
					key = "two"
				}
				if providers[key] == nil {
					pd, err := provider.ParseProxyProvider(key, map[string]any{
						"type": "inline", "payload": []map[string]any{{"name": key, "type": "direct"}},
					}, nil)
					if err != nil {
						t.Fatal(err)
					}
					providers[key] = pd
				}
				group, err := outboundgroup.ParseProxyGroup(map[string]any{
					"name": "group" + expected, "type": "url-test", "use": []string{key},
					"empty-fallback": "REJECT",
					"interval":       60 + i, "url": upstream.URL, "expected-status": expected,
				}, proxies, providers, nil, nil)
				if err != nil {
					t.Fatal(err)
				}
				members = append(members, group.Proxies()[0])
			}
			// Invoke the public health task once per provider. Never start a timer.
			for _, pd := range providers {
				pd.HealthCheck()
			}
			if heads.Load() != int32(len(providers)) || !members[0].AliveForTestUrl(upstream.URL) ||
				members[1].AliveForTestUrl(upstream.URL) != shared || (members[0] == members[1]) != shared {
				t.Fatalf("unexpected task isolation (shared %t, HEADs %d)", shared, heads.Load())
			}
		})
	}
}

// The admitted snapshot contains only scoped names and explicit use order.
// Confirm the CONNECT reaches the selected member, not just the selector map.
func TestServiceProviderSelectedExit(t *testing.T) {
	var calls [2]atomic.Int32
	port := func(i int) int {
		proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodConnect || r.Host != "127.0.0.1:80" {
				t.Error("unexpected proxy target")
			}
			calls[i].Add(1)
			w.WriteHeader(http.StatusOK)
		}))
		t.Cleanup(proxy.Close)
		return proxy.Listener.Addr().(*net.TCPAddr).Port
	}
	yaml := fmt.Sprintf(`
mode: rule
proxy-providers:
  wl_pp_one: {type: inline, payload: [{name: wl_n_one, type: http, server: 127.0.0.1, port: %d}]}
  wl_pp_two: {type: inline, payload: [{name: wl_n_two, type: http, server: 127.0.0.1, port: %d}]}
proxy-groups:
  - {name: wl_g_group, type: select, use: [wl_pp_one, wl_pp_two], default-selected: wl_n_two, empty-fallback: REJECT}
rules: ['MATCH,REJECT']
`, port(0), port(1))
	var plan runtimePlan
	if issue := checkedConfig([]byte(yaml), &plan, nil); issue != nil {
		t.Fatal(issue.Code)
	}
	defer closeProviders(&plan)
	if !plan.restartOnly {
		t.Fatal("provider graph must require restart")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	conn, err := plan.Proxies["wl_g_group"].DialContext(ctx, &C.Metadata{
		NetWork: C.TCP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: 80,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if calls[0].Load() != 0 || calls[1].Load() != 1 || !slices.Equal(conn.Chains(), C.Chain{"wl_n_two", "wl_g_group"}) {
		t.Fatal("wrong provider exit")
	}
}

func TestServiceProviderManifest(t *testing.T) {
	const a = "wl_n_11111111111111111111111111111111"
	const b = "wl_n_22222222222222222222222222222222"
	const outside = "wl_n_33333333333333333333333333333333"
	for _, tc := range []struct{ pattern, exclude, selected, code string }{
		{"^" + b + "$\x60^" + a + "$", "", b, ""},
		{"^" + b + "$\x60^" + a + "$", "^" + b + "$", a, ""},
		{"^$", "", "REJECT", ""},
		{"^" + a + "$", "^" + a + "$", "REJECT", ""},
		{"^" + a + "$", "", b, "invalid_selection"},
		{"^" + a + "$|^" + a + "$", "", a, "group_content"},
		{"^" + outside + "$", "", outside, "group_content"},
		{"^" + a + "$", "^" + outside + "$", a, "group_content"},
		{"^.*$", "", a, "offline_unsupported"},
		{"^" + a + "$|", "", a, "offline_unsupported"},
		{"^" + a + "$", "^.*$", a, "offline_unsupported"},
	} {
		exclusion := ""
		if tc.exclude != "" {
			exclusion = ", exclude-filter: '" + tc.exclude + "'"
		}
		input := fmt.Sprintf("mode: rule\nproxy-providers: {P: {type: inline, payload: [{name: %s, type: direct}, {name: %s, type: direct}]}}\nproxy-groups: [{name: Main, type: select, use: [P], filter: '%s'%s, default-selected: %s, empty-fallback: REJECT}]\nrules: ['MATCH,REJECT']", a, b, tc.pattern, exclusion, tc.selected)
		d := check([]byte(input))
		if d == nil && tc.code != "" || d != nil && d.Code != tc.code {
			t.Errorf("manifest result %v, expected %s", d, tc.code)
		}
	}
}

// Only adapter options may remain after identity and dialer resolution.
func TestServiceProviderScopedOverrides(t *testing.T) {
	for _, option := range []string{"additional-prefix: X", "dialer-proxy: DIRECT", "proxy-name: []"} {
		data := "mode: rule\nproxy-providers: {P: {type: inline, override: {" + option + "}, payload: [{name: A, type: direct}]}}\nrules: ['MATCH,REJECT']"
		if d := check([]byte(data)); d == nil || d.Code != "offline_unsupported" || d.Section != "proxy-providers" {
			t.Fatal("scoped identity or transport could change after compilation", d)
		}
	}
}

// A compatible provider still runs health checks on its excluded members.
// Only identities declared in this group may be removed by a manifest.
func TestServiceProviderHiddenExplicit(t *testing.T) {
	const node = "wl_n_11111111111111111111111111111111"
	for _, tc := range []struct{ fields, code string }{
		{"exclude-filter: '^DIRECT$'", ""},
		{"exclude-filter: '^DIRECT$|^" + node + "$'", ""},
		{"exclude-filter: '^REJECT-DROP$'", "group_content"},
		{"exclude-filter: '^DIRECT$|^DIRECT$'", "group_content"},
		{"exclude-filter: 'DIRECT'", "offline_unsupported"},
		{"filter: '^DIRECT$'", "offline_unsupported"},
	} {
		text := fmt.Sprintf("mode: rule\nproxies: [{name: %s, type: direct}]\nproxy-groups: [{name: Main, type: url-test, url: https://example.org/check, proxies: [DIRECT, %s], %s, empty-fallback: REJECT}]\nrules: ['MATCH,REJECT']", node, node, tc.fields)
		d := check([]byte(text))
		if d == nil && tc.code != "" || d != nil && d.Code != tc.code {
			t.Errorf("manifest result %v, expected %s", d, tc.code)
		}
	}
	for _, hidden := range []bool{false, true} {
		exclude := ""
		if hidden {
			exclude = ", exclude-filter: '^" + node + "$'"
		}
		text := fmt.Sprintf("mode: rule\nproxies: [{name: %s, type: direct}]\nproxy-providers: {P: {type: inline, payload: [{name: A, type: direct}]}}\nproxy-groups: [{name: Main, type: url-test, url: https://example.org/check, proxies: [%s, %s], use: [P], empty-fallback: REJECT%s}]\nrules: ['MATCH,REJECT']", node, node, node, exclude)
		d := check([]byte(text))
		if d != nil {
			t.Errorf("unexpected repeated member result hidden=%t: %v", hidden, d)
		}
	}
}

// GroupBase deduplicates compatible members only when multiple providers
// and multiple filter segments are both present. The compatible provider
// must still see the original repetitions for health checks.
func TestServiceProviderRepeatedCompatibleManifest(t *testing.T) {
	const a = "wl_n_11111111111111111111111111111111"
	const b = "wl_n_22222222222222222222222222222222"
	const c = "wl_n_33333333333333333333333333333333"
	const prefix = "^" + a + "$\x60^" + a + "$|^" + b + "$|^DIRECT$"
	const single = "^" + a + "$|^" + a + "$|^" + b + "$|^DIRECT$"
	for _, tc := range []struct {
		label, pattern string
		want           []string
	}{
		{"all-filtered", prefix, []string{a, b}},
		{"partial", prefix + "|^" + c + "$", []string{a, b, c}},
		{"single-all-filtered", single, []string{a, a, b}},
		{"single-partial", single + "|^" + c + "$", []string{a, a, b, c}},
		{"missing-repeat", "^" + a + "$\x60^" + b + "$|^DIRECT$", nil},
		{"single-pool-only", "^" + c + "$", []string{a, a, b, c}},
		{"single-empty", "^$", []string{a, a, b}},
		{"single-broken-prefix", "^" + a + "$|^" + c + "$", nil},
		{"foreign", prefix + "|^REJECT$", nil},
		{"repeated-pool", prefix + "|^" + c + "$|^" + c + "$", nil},
	} {
		t.Run(tc.label, func(t *testing.T) {
			input := fmt.Sprintf("mode: rule\nproxies: [{name: %s, type: direct}, {name: %s, type: direct}]\nproxy-providers: {P: {type: inline, payload: [{name: %s, type: direct}]}}\nproxy-groups: [{name: Pick, type: load-balance, strategy: round-robin, proxies: [%s,%s,%s,DIRECT], use: [P], filter: '%s', exclude-filter: '^DIRECT$', empty-fallback: REJECT}]\nrules: ['MATCH,REJECT']", a, b, c, a, a, b, tc.pattern)
			var plan runtimePlan
			d := checkedConfig([]byte(input), &plan, nil)
			if tc.want == nil {
				if d == nil || d.Code != "group_content" {
					t.Fatal("invalid manifest accepted or unrelated rejection", d)
				}
				return
			}
			if d != nil {
				t.Fatal(d.Code)
			}
			defer closeProviders(&plan)
			group := plan.Proxies["Pick"].Adapter().(outboundgroup.ProxyGroup)
			var list []string
			for _, member := range group.Proxies() {
				list = append(list, member.Name())
			}
			if !slices.Equal(list, tc.want) {
				t.Fatal("incorrect selectable list")
			}
			if members := plan.Providers["Pick"].Proxies(); len(members) != 4 || members[0] != members[1] {
				t.Fatal("lost native health repetition")
			}
		})
	}
}
