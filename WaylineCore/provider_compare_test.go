//go:build wayline_compare

package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	C "github.com/metacubex/mihomo/constant"
)

func compileProviderFixture(t *testing.T, source string) []byte {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Getenv("WAYLINE_PROVIDER_FIXTURE"), "--provider")
	cmd.Stdin = strings.NewReader(source)
	data, err := cmd.Output()
	if err != nil || len(data) == 0 {
		t.Fatal("Swift fixture failed", err)
	}
	return data
}

func TestProviderCompareSelection(t *testing.T) {
	exits := make(chan string, 4)
	proxy := func(name string) int {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodConnect {
				t.Error("missing CONNECT")
			}
			exits <- name
			w.WriteHeader(200)
		}))
		t.Cleanup(server.Close)
		return server.Listener.Addr().(*net.TCPAddr).Port
	}
	a, b := proxy("A"), proxy("B")
	direct, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer direct.Close()
	target := uint16(direct.Addr().(*net.TCPAddr).Port)
	const opts = "filter: '^A\x60^B', exclude-type: Socks5"
	pair := fmt.Sprintf("proxy-providers:\n  P: {type: inline, payload: [{name: Alpha, type: socks5, server: 127.0.0.1, port: %d}, {name: Beta, type: http, server: 127.0.0.1, port: %d}]}\n  Q: {type: inline, payload: [{name: Alpha, type: direct}]}\n", a, b)
	plain := fmt.Sprintf("proxies: [{name: Beta, type: http, server: 127.0.0.1, port: %d}, {name: Alpha, type: http, server: 127.0.0.1, port: %d}]\n", b, a)
	sameType := strings.Replace(strings.Replace(pair, "socks5", "http", 1), "type: direct", fmt.Sprintf("type: http, server: 127.0.0.1, port: %d", b), 1)
	rename := func(title, pattern string) string {
		return fmt.Sprintf("proxy-providers:\n  P: {type: inline, override: {proxy-name: [{pattern: '%s', target: 'Chosen'}]}, payload: [{name: %s, type: http, server: 127.0.0.1, port: %d}]}\n", pattern, title, a)
	}
	// The strings in these fixtures intentionally differ at the scalar level.
	const boundary = `^A\b.A$`
	const zeroWidth = "A\u200bA"
	one := func(title, extra string) string {
		return fmt.Sprintf("proxy-providers:\n  P: {type: inline, %spayload: [{name: '%s', type: http, server: 127.0.0.1, port: %d}]}\n", extra, title, a)
	}
	prefix := func(filter string) string {
		return one("A", "filter: '"+filter+"', override: {additional-prefix: X}, ")
	}
	overlap := func(filter string) string {
		return strings.Replace(prefix(filter), "}]}", fmt.Sprintf("}, {name: XA, type: http, server: 127.0.0.1, port: %d}]}", b), 1)
	}
	utf := fmt.Sprintf("proxies: [{name: Alpha, type: http, server: 127.0.0.1, port: %d}]\nproxy-providers:\n  P: {type: inline, payload: [{name: '\u00e9', type: direct}]}\n", a)
	const utfGroup = "proxies: [Alpha], use: [P], default-selected: "
	const follow = "proxies: [DIRECT], use: [P], filter: '" + boundary + "', default-selected: "
	const use = "proxies: [DIRECT], use: [P], default-selected: Chosen"
	for _, tc := range []struct {
		name, src, group, want string
		reject                 string
	}{
		{"cleared-alias", strings.Replace(one("A", "override: {dialer-proxy: ''}, "), "type: http", "type: http, dialer_proxy: Missing", 1), "use: [P]", "A", ""},
		{"exclude", pair, "use: [P,Q], " + opts, "B", ""},
		{"reverse", pair, "use: [Q,P], " + opts, "direct", ""},
		{"same-type", sameType, "use: [P,Q], " + opts, "A", ""},
		{"same-type-reverse", sameType, "use: [Q,P], " + opts, "B", ""},
		{"pin", pair, "use: [Q,P], " + opts + ", default-selected: Beta", "B", ""},
		{"exclude-name", pair, "use: [Q,P], filter: '^A\x60^B', exclude-filter: '^Alpha$'", "B", ""},
		{"compatible", plain, "include-all-proxies: true, filter: '^B\x60^A'", "A", ""},
		{"overlap", plain, "include-all-proxies: true, filter: '^A\x60.*'", "A", ""},
		{"renamed", rename("ABB", "^ABB$"), use, "A", ""},
		{"boundary-rename", rename(zeroWidth, boundary), use, "A", "unsupported_pool"},
		{"boundary-filter", one(zeroWidth, ""), follow + zeroWidth, "A", "unsupported_filter"},
		{"boundary-pool", one(zeroWidth, "filter: '"+boundary+"', "), "proxies: [DIRECT], use: [P], default-selected: " + zeroWidth, "A", "unsupported_pool"},
		{"boundary-exclude", one(zeroWidth, ""), "proxies: [DIRECT], use: [P], exclude-filter: '^A\\B.A$', default-selected: " + zeroWidth, "A", "unsupported_filter"},
		{"boundary-ordinary", rename("A-A", boundary), use, "A", ""},
		{"boundary-ordinary-filter", one("A-A", ""), follow + "A-A", "A", ""},
		{"case-prefix", one("US-Montréal", ""), "use: [P], filter: '(?i)^us'", "A", ""},
		{"rematch", prefix("^A\x60^X"), "proxies: [DIRECT], use: [P], default-selected: XXA", "A", ""},
		{"rematch-all", prefix("^A\x60.*"), "proxies: [DIRECT], use: [P], default-selected: XXA", "A", ""},
		{"rematch-three", prefix("^A\x60^X\x60^XX"), "proxies: [DIRECT], use: [P], default-selected: XXXA", "A", ""},
		{"rematch-skip-original", overlap("^A\x60^X"), "proxies: [DIRECT], use: [P], default-selected: XXA", "A", ""},
		{"rematch-skip-renamed", overlap(".*\x60^X"), "proxies: [DIRECT], use: [P], default-selected: XXXA", "B", ""},
		{"rematch-none", prefix("^A\x60^Z"), "proxies: [DIRECT], use: [P], default-selected: XA", "A", ""},
		{"rematch-once", prefix("^A"), "proxies: [DIRECT], use: [P], default-selected: XA", "A", ""},
		{"byte-default", utf, utfGroup + "e\u0301", "A", ""},
		{"byte-inverse", strings.Replace(utf, "\u00e9", "e\u0301", 1), utfGroup + "\u00e9", "A", ""},
		{"byte-explicit", strings.Replace(plain, "Beta", "\u00e9", 1), "proxies: [Alpha, '\u00e9'], default-selected: 'e\u0301'", "A", ""},
		{"byte-pair", strings.Replace(utf, "payload: [", fmt.Sprintf("payload: [{name: 'e\u0301', type: http, server: 127.0.0.1, port: %d}, ", b), 1), utfGroup + "e\u0301", "B", ""},
		{"byte-equal", utf, utfGroup + "\u00e9", "direct", ""},
		{"byte-missing", utf, utfGroup + "missing", "A", ""},
		{"mixed", rename("ABB", "^(?<x>A)(B)\\1$"), use, "A", "unsupported_pool"},
		{"unicode", rename("Straße", "(?i)^strasse$"), use, "direct", "unsupported_pool"},
		{"letter-number", rename("Ⅳ", "^\\w$"), use, "direct", "unsupported_pool"},
		{"non-word", rename("Ⅳ", "^\\W$"), use, "A", "unsupported_pool"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			source := tc.src + "proxy-groups: [{name: Pick, type: select, " + tc.group + "}]\nrules: ['MATCH,Pick']\n"
			var original []string
			for _, compiled := range []bool{false, true} {
				data := []byte(source)
				if compiled {
					data = compileProviderFixture(t, source)
					if tc.reject != "" {
						if string(data) != tc.reject {
							t.Fatal("unproven conversion accepted")
						}
						return
					}
					if issue := checkedConfig(data, nil, nil); issue != nil {
						t.Fatal("compiled manifest", issue.Code)
					}
				}
				cfg, err := parseOffline(data)
				if err != nil {
					t.Fatal("parser failed")
				}
				defer closeProviders(&runtimePlan{Config: cfg})
				pick, ok := cfg.Proxies[cfg.Rules[len(cfg.Rules)-1].Adapter()].Adapter().(*outboundgroup.Selector)
				if !ok {
					t.Fatal("missing selector")
				}
				var members []string
				var selected string
				for index, item := range pick.Proxies() {
					if compiled && !runtimeLiteral.MatchString("^"+item.Name()+"$") {
						t.Fatal("not a runtime identity")
					}
					key := item.Type().String() + "@" + item.Addr()
					members = append(members, key)
					if item.Name() == pick.Now() {
						selected = fmt.Sprintf("%d/%s", index, key)
					}
				}
				if selected == "" {
					t.Fatal("no default")
				}
				members = append(members, selected)
				if !compiled {
					original = members
				} else if !slices.Equal(original, members) {
					t.Error("order or default changed", original, members)
				}
				ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
				defer cancel()
				conn, err := pick.DialContext(ctx, &C.Metadata{NetWork: C.TCP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: target})
				if err != nil {
					t.Fatal("dial failed")
				}
				conn.Close()
				if tc.want == "direct" {
					direct.SetDeadline(time.Now().Add(time.Second))
					c, err := direct.Accept()
					if err != nil {
						t.Fatal("missing direct connection")
					}
					c.Close()
				} else {
					select {
					case got := <-exits:
						if got != tc.want {
							t.Fatal("wrong proxy", got)
						}
					case <-ctx.Done():
						t.Fatal("missing CONNECT")
					}
				}
			}
		})
	}
}

// Use a real CONNECT tunnel and count the independent target requests. Both
// paths must deliver the request, including when a selection changes to DIRECT.
func TestProviderCompareRoutes(t *testing.T) {
	var hits, connects atomic.Int32
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/route" {
			t.Error("unexpected target request")
		}
		hits.Add(1)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer target.Close()
	addr := target.Listener.Addr().String()
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect || r.Host != addr {
			t.Error("unexpected tunnel")
			return
		}
		up, err := net.DialTimeout("tcp4", addr, 2*time.Second)
		if err != nil {
			t.Error(err)
			return
		}
		defer up.Close()
		conn, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.Close()
		connects.Add(1)
		conn.SetDeadline(time.Now().Add(3 * time.Second))
		up.SetDeadline(time.Now().Add(3 * time.Second))
		fmt.Fprint(conn, "HTTP/1.1 200 OK\r\n\r\n")
		req, err := http.ReadRequest(rw.Reader)
		if err != nil || req.Write(up) != nil {
			t.Error("tunnel request")
			return
		}
		io.Copy(conn, up)
	}))
	defer proxy.Close()
	port := proxy.Listener.Addr().(*net.TCPAddr).Port
	node := fmt.Sprintf("{name: A, type: http, server: 127.0.0.1, port: %d}", port)
	observe := func(t *testing.T, data []byte, n int, selection ...string) (string, string) {
		t.Helper()
		cfg, err := parseOffline(data)
		if err != nil {
			t.Fatal("invalid native input")
		}
		defer closeProviders(&runtimePlan{Config: cfg})
		group := cfg.Proxies[cfg.Rules[len(cfg.Rules)-1].Adapter()].Adapter().(outboundgroup.ProxyGroup)
		// Word-class cases supply the selected title and complete source order.
		// Only the compiled HTTP member may have an opaque runtime name.
		if len(selection) > 0 {
			if len(selection) != 1+len(group.Proxies()) {
				t.Fatal("member count changed")
			}
			for i, m := range group.Proxies() {
				want := selection[i+1]
				opaque := strings.HasPrefix(group.Name(), "wl_g_") && want != "DIRECT" && strings.HasPrefix(m.Name(), "wl_n_")
				if (!opaque && m.Name() != want) || (group.Now() == m.Name()) != (selection[0] == want) {
					t.Fatal("member name or default changed")
				}
			}
		}
		var members, path string
		for _, m := range group.Proxies() {
			switch m.Type() {
			case C.Http:
				if m.Addr() != proxy.Listener.Addr().String() {
					t.Fatal("wrong proxy address")
				}
				members += "H"
			case C.Direct:
				if m == cfg.Proxies["DIRECT"] {
					members += "D"
				} else if len(group.Providers()) > 1 && slices.Contains(group.Providers()[1].Proxies(), m) {
					members += "C"
				} else {
					members += "B"
				}
			default:
				t.Fatal("unexpected member")
			}
		}
		h0, c0 := hits.Load(), connects.Load()
		for i := 0; i < n; i++ {
			prev := connects.Load()
			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer cancel()
			conn, err := group.DialContext(ctx, &C.Metadata{NetWork: C.TCP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: uint16(target.Listener.Addr().(*net.TCPAddr).Port)})
			if err != nil {
				t.Fatal(err)
			}
			conn.SetDeadline(time.Now().Add(3 * time.Second))
			fmt.Fprintf(conn, "GET /route HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", addr)
			resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
			conn.Close()
			if err != nil || resp.StatusCode != 204 || hits.Load() != h0+int32(i+1) {
				t.Fatal("missing target GET")
			}
			resp.Body.Close()
			switch connects.Load() - prev {
			case 1:
				path += "H"
			case 0:
				path += "D"
			default:
				t.Fatal("repeated CONNECT")
			}
		}
		t.Logf("members=%s path=%s CONNECT=%d GET=%d", members, path, connects.Load()-c0, hits.Load()-h0)
		return members, path
	}
	compare := func(t *testing.T, source, input, want string) {
		t.Helper()
		m, p := observe(t, []byte(source), len(want))
		if p != want {
			t.Fatal("unexpected native path", p)
		}
		compiled := compileProviderFixture(t, input)
		if issue := checkedConfig(compiled, nil, nil); issue != nil {
			t.Fatal("compiled manifest", issue.Code)
		}
		c, q := observe(t, compiled, len(want))
		if m != c || p != q {
			t.Fatal("members or route changed")
		}
	}
	const pick = "proxy-groups: [{name: Pick, type: select, proxies: [DIRECT], include-all-providers: true, default-selected: A}]\nrules: ['MATCH,Pick']\n"
	document := func(name string) string {
		return "proxy-providers:\n  '" + name + "': {type: inline, payload: [" + node + "]}\n" + pick
	}
	for _, tc := range []struct{ name, old, next string }{
		{"composed", "\u00e9", "e\u0301"}, {"decomposed", "e\u0301", "\u00e9"}, {"different", "Other", "\u00e9"}, {"same", "\u00e9", "\u00e9"},
	} {
		t.Run("refresh-"+tc.name, func(t *testing.T) {
			raw, expected := document(tc.next), "H"
			if tc.old == tc.next {
				raw, expected = pick, "D"
			}
			compare(t, raw, "# initial\n"+document(tc.old)+"\000"+document(tc.next), expected)
		})
	}
	t.Run("refresh-live", func(t *testing.T) {
		old := strings.Replace(document("\u00e9"), "proxy-providers:\n", "proxy-providers:\n  'e\u0301': {type: inline, payload: [{name: Unused, type: direct}]}\n", 1)
		// The old removal and the actual HTTP pool have different names.
		old = strings.Replace(old, "'\u00e9':", "'Active':", 1)
		compare(t, document("\u00e9"), old+"\x00"+document("\u00e9"), "H")
	})
	for _, r := range []rune{'\u24b6', '\U0001f170', '\u2060', '\u200b', '-'} {
		for _, rename := range []bool{true, false} {
			t.Run(fmt.Sprintf("boundary-%x-rename-%t", r, rename), func(t *testing.T) {
				label := "A" + string(r) + "A"
				opts, filter, preferred, code := "", "filter: '^A\\b.A$', ", label, "unsupported_filter"
				if rename {
					opts, filter, preferred, code = "override: {proxy-name: [{pattern: '^A\\b.A$', target: Chosen}]}, ", "", "Chosen", "unsupported_pool"
				}
				src := "proxy-providers:\n  P: {type: inline, " + opts + "payload: [" + strings.Replace(node, "name: A", "name: "+label, 1) + "]}\nproxy-groups: [{name: Pick, type: select, proxies: [DIRECT], use: [P], " + filter + "default-selected: " + preferred + "}]\nrules: ['MATCH,Pick']\n"
				if r == '-' {
					compare(t, src, src, "H")
					return
				}
				if m, p := observe(t, []byte(src), 1); m != "DH" || p != "H" {
					t.Fatal("unexpected original selection")
				}
				data := compileProviderFixture(t, src)
				if string(data) != code {
					if checkedConfig(data, nil, nil) == nil {
						observe(t, data, 1)
					}
					t.Fatal("indeterminate boundary was not rejected")
				}
			})
		}
	}
	// Private-use scalars are non-word characters in regexp2. A halfwidth
	// sound mark is a word character, including immediately after a dash.
	for _, r := range []rune{'\uf870', '\uf871', '\uf884', '\uf88a', '\uf89f', '\uf86f', '\ue000', '\uf8ff', '\uff9e', '\uff9f'} {
		mark := r == '\uff9e' || r == '\uff9f'
		prefix := "A"
		if mark {
			prefix = "-"
		}
		label := prefix + string(r) + "A"
		for _, tc := range []struct {
			expr string
			hit  bool
		}{{"\\b.", true}, {"\\B.", false}, {"\\W", !mark}, {"\\w", mark}} {
			pattern := "^" + prefix + tc.expr + "A$"
			for _, path := range []string{"rename", "filter", "exclude-filter"} {
				t.Run(fmt.Sprintf("word-%x-%s-%c", r, path, tc.expr[1]), func(t *testing.T) {
					provider, group, title, preferred := "", "", label, label
					code := "unsupported_filter"
					visible := tc.hit
					if path == "rename" {
						provider = "override: {proxy-name: [{pattern: '" + pattern + "', target: Chosen}]}, "
						preferred, code, visible = "Chosen", "unsupported_pool", true
						if tc.hit {
							title = preferred
						}
					} else {
						group = path + ": '" + pattern + "', "
						if path == "exclude-filter" {
							visible = !tc.hit
						}
					}
					src := "proxy-providers:\n  P: {type: inline, " + provider + "payload: [" + strings.Replace(node, "name: A", "name: "+label, 1) + "]}\nproxy-groups: [{name: Pick, type: select, proxies: [DIRECT], use: [P], " + group + "default-selected: " + preferred + "}]\nrules: ['MATCH,Pick']\n"
					want, names := "D", []string{"DIRECT", "DIRECT"}
					if visible {
						names = append(names, title)
						if title == preferred {
							want, names[0] = "H", title
						}
					}
					m, p := observe(t, []byte(src), 1, names...)
					if p != want {
						t.Fatal("unexpected native path")
					}
					data := compileProviderFixture(t, src)
					// ICU versions that agree with regexp2 may compile the case.
					uncertain := r != '\uf86f' && r != '\ue000' && r != '\uf8ff' && (!mark || strings.HasSuffix(tc.expr, "."))
					if uncertain && string(data) == code {
						return
					}
					if issue := checkedConfig(data, nil, nil); issue != nil {
						t.Fatal("compiled manifest", issue.Code)
					}
					c, q := observe(t, data, 1, names...)
					if c != m || q != p {
						t.Fatal("members or route changed")
					}
				})
			}
		}
	}
	const overlap = "^A\x60^(A|B)$"
	const use = "use: [P], "
	const health = ", health-check: {enable: true, url: https://example.org/check, interval: 60}"
	for _, tc := range []struct{ name, pattern, use, health, excluded, want string }{
		{"pruned", overlap, use, "", "DIRECT", "HDHDHD"},
		{"hidden-reject", overlap, use, "", "REJECT", "HDHDHD"},
		{"single", "^(A|B)$", use, "", "DIRECT", "HDHDHD"},
		{"single-repeat", "^(A|B|C)$", use, "", "DIRECT", "HHDDHH"},
		{"single-repeat-health", "^(A|B|C)$", use, health, "DIRECT", "HHDDHH"},
		{"single-repeat-hidden", "^(A|B|C)$", use, "", "REJECT", "HHDDHH"},
		{"unexcluded", overlap, use, "", "DIRECT", "HDDHDD"},
		{"compatible", overlap, "", "", "DIRECT", "HHDHHD"},
		{"health", overlap, use, health, "DIRECT", "HDHDHD"},
		{"partial", "^A\x60^(A|B|C)$", use, "", "DIRECT", "HDDHDD"},
		{"partial-health", "^A\x60^(A|B|C)$", use, health, "DIRECT", "HDDHDD"},
	} {
		t.Run("round-robin-"+tc.name, func(t *testing.T) {
			src := "proxies: [" + node + ", {name: B, type: direct}]\nproxy-providers:\n  P: {type: inline, payload: [{name: C, type: direct}, {name: Z, type: direct}]" + tc.health + "}\nproxy-groups: [{name: Pick, type: load-balance, strategy: round-robin, proxies: [" + tc.excluded + "], exclude-filter: '^" + tc.excluded + "$', include-all-proxies: true, " + tc.use + "filter: '" + tc.pattern + "'}]\nrules: ['MATCH,Pick']\n"
			if !strings.Contains(tc.pattern, "C") {
				src = strings.Replace(src, ", {name: Z, type: direct}", "", 1)
			}
			switch tc.name {
			case "single-repeat", "single-repeat-health":
				src = strings.Replace(src, "proxies: [DIRECT], exclude-filter: '^DIRECT$'", "proxies: [A]", 1)
			case "single-repeat-hidden":
				src = strings.Replace(src, "proxies: [REJECT]", "proxies: [REJECT, A]", 1)
			case "unexcluded":
				src = strings.Replace(src, "exclude-filter: '^DIRECT$', ", "", 1)
			}
			compare(t, src, src, tc.want)
		})
	}
}

// Each HTTP relay answers the same health URL with its own status. Exercise
// the selector through both fallback groups after one cycle per instance.
func TestProviderCompareStatusExits(t *testing.T) {
	old := adapter.UnifiedDelay.Swap(false)
	defer adapter.UnifiedDelay.Store(old)
	var heads, exits [2]atomic.Int32
	relay := func(i, status int) int {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != "CONNECT" {
				t.Error("expected CONNECT")
				return
			}
			if r.Host == "127.0.0.1:8081" {
				exits[i].Add(1)
				w.WriteHeader(200)
				return
			}
			if r.Host != "127.0.0.1:8080" {
				t.Error("wrong health target")
				return
			}
			c, rw, err := w.(http.Hijacker).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			defer c.Close()
			c.SetDeadline(time.Now().Add(3 * time.Second))
			fmt.Fprint(c, "HTTP/1.1 200 OK\r\n\r\n")
			req, err := http.ReadRequest(rw.Reader)
			if err != nil || req.Method != "HEAD" || req.URL.Path != "/check" {
				t.Error("missing HEAD")
				return
			}
			heads[i].Add(1)
			fmt.Fprintf(c, "HTTP/1.1 %d %s\r\nContent-Length: 0\r\n\r\n", status, http.StatusText(status))
		}))
		t.Cleanup(server.Close)
		return server.Listener.Addr().(*net.TCPAddr).Port
	}
	const url = "http://127.0.0.1:8080/check"
	raw := fmt.Sprintf(`
proxy-providers:
  P: {type: inline, payload: [{name: A, type: http, server: 127.0.0.1, port: %d}, {name: B, type: http, server: 127.0.0.1, port: %d}]}
proxy-groups:
  - {name: Accept, type: fallback, use: [P], url: %s, expected-status: 204, interval: 60}
  - {name: Deny, type: fallback, use: [P], url: %s, expected-status: 403, interval: 61}
  - {name: Pick, type: select, proxies: [Accept, Deny]}
rules: ['MATCH,Pick']
`, relay(0, 204), relay(1, 403), url, url)
	compiled := compileProviderFixture(t, raw)
	if d := check(compiled); d != nil {
		t.Fatal(d.Code)
	}
	for i, data := range [][]byte{[]byte(raw), compiled} {
		cfg, err := parseOffline(data)
		if err != nil {
			t.Fatal(err)
		}
		defer closeProviders(&runtimePlan{Config: cfg})
		pick := cfg.Proxies[cfg.Rules[len(cfg.Rules)-1].Adapter()].Adapter().(*outboundgroup.Selector)
		groups := pick.Proxies()
		if len(groups) != 2 {
			t.Fatal("missing fallback")
		}
		first := groups[0].Adapter().(*outboundgroup.Fallback).Providers()[0]
		second := groups[1].Adapter().(*outboundgroup.Fallback).Providers()[0]
		if (first == second) != (i == 0) {
			t.Fatal("unexpected sharing")
		}
		first.HealthCheck()
		if first != second {
			second.HealthCheck()
		}
		// The first registration wins for shared URLs. Parser dependency
		// order can put either group first.
		sharedExit := 0
		if !first.Proxies()[0].AliveForTestUrl(url) {
			sharedExit = 1
		}
		for j, g := range groups {
			if heads[j].Swap(0) != int32(i+1) {
				t.Fatal("wrong task count")
			}
			members := g.Adapter().(*outboundgroup.Fallback).Proxies()
			if len(members) != 2 {
				t.Fatal("missing member")
			}
			want := j
			if first == second {
				want = sharedExit
			}
			for k, p := range members {
				if len(p.DelayHistory()) != 1 || len(p.ExtraDelayHistories()[url].History) != 1 || p.AliveForTestUrl(url) != (k == want) {
					t.Fatal("wrong history or status")
				}
			}
			if err := pick.Set(g.Name()); err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			conn, err := pick.DialContext(ctx, &C.Metadata{NetWork: C.TCP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: 8081})
			cancel()
			if err != nil {
				t.Fatal(err)
			}
			conn.Close()
			if exits[want].Swap(0) != 1 || exits[1-want].Load() != 0 {
				t.Fatal("wrong exit")
			}
			t.Logf("shared=%t group=%d exit=%d", first == second, j, want)
		}
	}
}

func TestProviderCompareAdapterOverrides(t *testing.T) {
	const raw = `
proxy-providers:
  P:
    type: inline
    override: {additional-prefix: X, dialer-proxy: "", tfo: true, mptcp: true, udp: true, routing-mark: 25, interface-name: lo0}
    payload: [{name: A, type: socks5, server: 127.0.0.1, port: 8080, dialer_proxy: Missing, udp: false, routing-mark: 7}]
proxy-groups: [{name: Pick, type: select, use: [P], filter: ^X, default-selected: XA}]
rules: ['MATCH,Pick']
`
	compiled := compileProviderFixture(t, raw)
	if issue := check(compiled); issue != nil {
		t.Fatal(issue.Code)
	}
	for _, data := range [][]byte{[]byte(raw), compiled} {
		cfg, err := parseOffline(data)
		if err != nil {
			t.Fatal(err)
		}
		defer closeProviders(&runtimePlan{Config: cfg})
		pick := cfg.Proxies[cfg.Rules[len(cfg.Rules)-1].Adapter()].Adapter().(*outboundgroup.Selector)
		node := pick.Unwrap(nil, false)
		info := node.ProxyInfo()
		if node.Type() != C.Socks5 || !node.SupportUDP() || !info.TFO || !info.MPTCP || info.Interface != "lo0" || info.RoutingMark != 25 || info.DialerProxy != "" {
			t.Fatal("wrong effective adapter options", info)
		}
	}
}

// A successful native parse (even a matching Now) cannot prove that a
// compiled selector kept its identities, positions and requested exit.
func TestProviderCompareCompiledSelector(t *testing.T) {
	const a = "wl_n_11111111111111111111111111111111"
	const b = "wl_n_22222222222222222222222222222222"
	var calls [2]atomic.Int32
	port := func(i int) int {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodConnect {
				t.Error("expected CONNECT")
			}
			calls[i].Add(1)
			w.WriteHeader(http.StatusOK)
		}))
		t.Cleanup(server.Close)
		return server.Listener.Addr().(*net.TCPAddr).Port
	}
	first, second := port(0), port(1)
	for _, tc := range []struct {
		label, other, pin, filter, code string
		count, exit                     int
	}{
		{"selected", b, b, "", "", 2, 1},
		{"missing", b, "missing", "", "invalid_selection", 2, 0},
		{"dropped", a, a, "", "provider_content", 1, 0},
		{"order", b, b, ", filter: '^" + b + "$|^" + a + "$'", "group_content", 2, 1},
	} {
		t.Run(tc.label, func(t *testing.T) {
			data := []byte(fmt.Sprintf(`mode: rule
proxy-providers:
  Pool:
    type: inline
    payload:
      - {name: %s, type: http, server: 127.0.0.1, port: %d}
      - {name: %s, type: http, server: 127.0.0.1, port: %d}
proxy-groups:
  - {name: Pick, type: select, use: [Pool], empty-fallback: REJECT, default-selected: %s%s}
rules: ['MATCH,REJECT']`, a, first, tc.other, second, tc.pin, tc.filter))
			cfg, err := parseOffline(data)
			if err != nil {
				t.Fatal(err)
			}
			defer closeProviders(&runtimePlan{Config: cfg})
			group := cfg.Proxies["Pick"].Adapter().(*outboundgroup.Selector)
			items := group.Proxies()
			if len(items) != tc.count || items[0].Name() != a || len(items) == 2 && items[1].Name() != b || group.Now() != items[tc.exit].Name() {
				t.Fatal("unexpected native selection or order")
			}
			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer cancel()
			conn, err := group.DialContext(ctx, &C.Metadata{NetWork: C.TCP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: 80})
			if err != nil {
				t.Fatal(err)
			}
			conn.Close()
			if calls[tc.exit].Swap(0) != 1 || calls[1-tc.exit].Swap(0) != 0 {
				t.Fatal("wrong exit")
			}
			d := check(data)
			if tc.code == "" {
				if d != nil {
					t.Fatal(d)
				}
			} else if d == nil || d.Code != tc.code {
				t.Fatal("unexpected diagnostic", d)
			} else if tc.code == "provider_content" {
				if d.Section != "proxy-providers" || d.Index != nil {
					t.Fatal(d)
				}
			} else if d.Section != "proxy-groups" || d.Index == nil || *d.Index != 0 {
				t.Fatal(d)
			}
		})
	}
}
