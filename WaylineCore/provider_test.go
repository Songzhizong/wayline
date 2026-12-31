package main

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
)

const testPool = "wl_pd_00000000000000000000000000000001"

func poolDirectory(t *testing.T, kind string) string {
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(root, "00000000-0000-4000-8000-000000000001", kind)
	if err = os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	return dir
}

func loadPool(t *testing.T, fields string, preview bool) (*runtimePlan, bool) {
	t.Helper()
	old := C.Path.HomeDir()
	C.SetHomeDir(t.TempDir())
	t.Cleanup(func() { C.SetHomeDir(old) })
	data := fmt.Sprintf("mode: rule\nproxy-providers:\n  %s: {%s, override: {additional-prefix: 'N-'}}\nproxy-groups: [{name: Main, type: select, use: [%s], filter: '^N-', exclude-filter: 'Skip', empty-fallback: REJECT}]\nrules: ['DOMAIN,login.example.org,Main','MATCH,REJECT']", testPool, fields, testPool)
	cfg := &runtimePlan{preview: preview}
	if d := checkedConfigWithLogs([]byte(data), cfg, nil, &eventLog{}); d != nil {
		t.Fatal(d)
	}
	t.Cleanup(func() { closeProviders(cfg) })
	if code := cfg.startProviders(); code != "" {
		t.Fatalf("ordinary rule failed to start: %s", code)
	}
	return cfg, !cfg.groupStates("Main")["Main"].Failed
}

func poolContent(names ...string) string {
	nodes := "proxies:\n"
	for _, name := range names {
		nodes += fmt.Sprintf(" - {name: %q, type: http, server: 127.0.0.1, port: 80}\n", name)
	}
	return nodes
}

func expectMembers(t *testing.T, cfg *runtimePlan, want ...string) groupState {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		got := cfg.groupStates("")["Main"]
		names := []string{}
		for _, m := range got.Members {
			names = append(names, m.Name)
		}
		if slices.Equal(names, want) {
			return got
		}
		if time.Now().After(deadline) {
			t.Fatalf("unexpected group: %+v", got)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestProviderNativeOptions(t *testing.T) {
	dir := poolDirectory(t, "ProviderCache")
	for _, tc := range []struct {
		options string
		code    string
	}{
		{"health-check: {enable: false, tolerance: 50}", ""},
		{"override: {additional-prefix: 'N-', client-fingerprint: chrome}", ""},
		{"health-check: {enable: true, expected-status: invalid}", "invalid_provider"},
		{"override: {proxy-name: [{pattern: '[', target: invalid}]}", "invalid_provider"},
		{"override: invalid", "offline_unsupported"},
	} {
		data := fmt.Sprintf(`mode: rule
proxy-providers:
  %s: {type: http, url: https://example.org/feed, wayline-directory: %q, %s}
proxy-groups: [{name: Pick, type: select, use: [%s], filter: '^N-'}]
rules: ['DOMAIN,login.example.org,Pick', 'MATCH,REJECT']`, testPool, dir, tc.options, testPool)
		d := check([]byte(data))
		if d == nil && tc.code != "" || d != nil && (d.Code != tc.code || d.Section != "proxy-providers") {
			t.Errorf("%s: got %+v, want %q", tc.options, d, tc.code)
		}
	}
}

func TestProviderGroupDiagnostic(t *testing.T) {
	data := []byte(`mode: rule
proxy-groups: [{name: Pick, type: select, proxies: [DIRECT], empty-fallback: Missing}]
rules: ['MATCH,REJECT']`)
	if d := check(data); d == nil || d.Code != "invalid_group" || d.Section != "proxy-groups" {
		t.Errorf("missing fallback: got %+v", d)
	}
}

func TestProviderFileRefresh(t *testing.T) {
	dir := poolDirectory(t, "Providers")
	file := filepath.Join(dir, "pool.yaml")
	fields := fmt.Sprintf("type: file, path: pool.yaml, wayline-directory: %q", dir)
	write := func(path string, names ...string) {
		if err := os.WriteFile(path, []byte(poolContent(names...)), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(file, "A", "B", "Skip")
	cfg, ok := loadPool(t, fields, false)
	if !ok {
		t.Fatal("file startup")
	}
	before := expectMembers(t, cfg, "N-A", "N-B")
	selector := cfg.Proxies["Main"].Adapter().(*outboundgroup.Selector)
	if selector.Set(before.Members[1].Name) != nil {
		t.Fatal("selection")
	}
	write(file, "B", "A", "C")
	after := expectMembers(t, cfg, "N-B", "N-A", "N-C")
	if after.Current != before.Members[1].ID {
		t.Fatal("lost selection")
	}
	write(file+".tmp", "C")
	if err := os.Rename(file+".tmp", file); err != nil {
		t.Fatal(err)
	}
	after = expectMembers(t, cfg, "N-C")
	if after.Current != after.Members[0].ID {
		t.Fatal("removed member still current")
	}
	write(file+"-outside", "Other")
	for _, link := range []func(string, string) error{os.Symlink, os.Link} {
		if os.Remove(file) != nil || link(file+"-outside", file) != nil {
			t.Fatal("link fixture")
		}
		if _, ok := loadPool(t, fields, true); ok {
			t.Fatal("unsafe file")
		}
		expectMembers(t, cfg, "N-C")
	}
}

func TestProviderPayloadBoundary(t *testing.T) {
	dir := poolDirectory(t, "Providers")
	file := filepath.Join(dir, "pool.yaml")
	for _, tc := range []struct {
		content, options string
		valid            bool
	}{
		{"proxies: [{name: A, type: http, server: 127.0.0.1, port: 80, password: sample-value}]", "", true},
		{"socks5://user:sample-value@127.0.0.1:80#A", "", true},
		{"proxies: [{name: A, type: ssh, private-key: local.pem}]", "", false},
		{"proxies: [{name: A, type: rematch}]", "", false},
		{"proxies: [{name: A, type: hysteria2, server: 127.0.0.1, port: 443, password: sample-value, realm-opts: {1: ignored, private-key: local.pem}}]", "", false},
		{"proxies: [{name: A, type: http, server: 127.0.0.1, port: 80, dialer-proxy: Missing}]", "", false},
		{"proxies: [{name: A, type: http, server: 127.0.0.1, port: 80, password: sample-value}, {name: B, type: ssh, private-key: local.pem}]", ", filter: ^A$", true},
	} {
		if err := os.WriteFile(file, []byte(tc.content), 0600); err != nil {
			t.Fatal(err)
		}
		cfg, ok := loadPool(t, fmt.Sprintf("type: file, path: pool.yaml, wayline-directory: %q%s", dir, tc.options), true)
		if ok != tc.valid {
			t.Fatalf("unexpected load result %v", ok)
		}
		if ok {
			expectMembers(t, cfg, "N-A")
			events := cfg.external[testPool].events
			events.observe(log.Event{LogLevel: log.INFO, Payload: "received sample-value"})
			if events.snapshot(0)[0].Message != "[redacted]" {
				t.Fatal("downloaded credentials not protected")
			}
		}
	}
}

func TestProviderNativeRefresh(t *testing.T) {
	dir := poolDirectory(t, "Providers")
	file := filepath.Join(dir, "pool.yaml")
	write := func(content string) {
		if err := os.WriteFile(file, []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write("socks5://127.0.0.1:81#A")
	cfg, ok := loadPool(t, fmt.Sprintf("type: file, path: pool.yaml, wayline-directory: %q, filter: '^A$`^N-A$'", dir), true)
	if !ok {
		t.Fatal("URI preview failed")
	}
	pool := cfg.Providers[testPool]
	before := expectMembers(t, cfg, "N-A", "N-N-A")
	for _, invalid := range []string{"proxies: [", poolContent("B"), "proxies: [{name: A, type: invalid}]"} {
		write(invalid)
		if pool.Update() == nil || expectMembers(t, cfg, "N-A", "N-N-A").Current != before.Current {
			t.Fatal("bad refresh replaced active identity")
		}
	}
	write("proxies: [{name: A, type: http, server: 127.0.0.1, port: 82}]")
	if pool.Update() != nil || pool.Proxies()[0].Addr() != "127.0.0.1:82" || expectMembers(t, cfg, "N-A", "N-N-A").Current != before.Current {
		t.Fatal("valid refresh did not replace adapter with the same identity")
	}
}

func TestProviderFallbackAfterFilter(t *testing.T) {
	dir := poolDirectory(t, "Providers")
	fields := fmt.Sprintf("type: file, path: missing.yaml, wayline-directory: %q, filter: ^A$, payload: [{name: B, type: ssh, private-key: local.pem}, {name: A, type: http, server: 127.0.0.1, port: 81}]", dir)
	cfg, ok := loadPool(t, fields, true)
	if !ok {
		t.Fatal("filtered fallback rejected")
	}
	expectMembers(t, cfg, "N-A")
}

func TestProviderFallbackDialerScope(t *testing.T) {
	dir := poolDirectory(t, "Providers")
	const relay = "wl_n_00000000000000000000000000000001"
	row := "{name: A, type: http, server: 127.0.0.1, port: 81, dialer-proxy: " + relay + "}"
	fields := fmt.Sprintf("type: file, path: pool.yaml, wayline-directory: %q, wayline-payload-dialers: [%s], payload: [%s]", dir, relay, row)
	cfg, ok := loadPool(t, fields, true)
	pool := cfg.Providers[testPool]
	if !ok || pool.Proxies()[0].ProxyInfo().DialerProxy != relay {
		t.Fatal("fallback lost its relay")
	}
	before := pool.Proxies()[0]
	// Even an exact copy of a compiled name cannot borrow the fallback binding.
	if err := os.WriteFile(filepath.Join(dir, "pool.yaml"), []byte("proxies: ["+row+"]"), 0600); err != nil {
		t.Fatal(err)
	}
	if pool.Update() == nil || pool.Proxies()[0] != before {
		t.Fatal("file inherited fallback relay")
	}
}

func TestProviderHTTPRefresh(t *testing.T) {
	var requests atomic.Int32
	var content atomic.Value
	content.Store(poolContent("First"))
	endpoint := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Secret") != "sample" {
			t.Error("missing authorization")
		}
		requests.Add(1)
		fmt.Fprint(w, content.Load())
	}))
	defer endpoint.Close()
	dir := poolDirectory(t, "ProviderCache")
	fields := fmt.Sprintf("type: http, interval: 3600, url: %q, header: {X-Secret: [sample]}, wayline-directory: %q", endpoint.URL, dir)
	for _, preview := range []bool{true, false, false} {
		cfg, ok := loadPool(t, fields, preview)
		if !ok {
			t.Fatal("startup")
		}
		expectMembers(t, cfg, "N-First")
		closeProviders(cfg)
	}
	if requests.Load() != 1 {
		t.Fatal("cache not reused", requests.Load())
	}
	files, err := os.ReadDir(dir)
	if err != nil || len(files) != 1 {
		t.Fatal("expected one cache entry")
	}
	path := filepath.Join(dir, files[0].Name())
	expired := time.Now().Add(-2 * time.Hour)
	if os.Chtimes(path, expired, expired) != nil {
		t.Fatal("cache timestamp")
	}
	content.Store(poolContent("Renewed"))
	renewed, ok := loadPool(t, fields, true)
	if !ok || requests.Load() != 2 {
		t.Fatal("expired preview was not refreshed once")
	}
	expectMembers(t, renewed, "N-Renewed")
	closeProviders(renewed)
	cfg, ok := loadPool(t, strings.Replace(fields, "interval: 3600", "interval: 1", 1), false)
	if !ok {
		t.Fatal("startup")
	}
	content.Store(poolContent("Second", "Skip"))
	expectMembers(t, cfg, "N-Second")
	// Manual Update and the timer are independent writers in v1.19.36.
	// The app only enables the timer. Exercise a forced invalid response
	// on a fresh instance with no timer, using the last committed cache.
	closeProviders(cfg)
	cfg, ok = loadPool(t, strings.Replace(fields, "interval: 3600", "interval: 0", 1), false)
	if !ok {
		t.Fatal("reload")
	}
	expectMembers(t, cfg, "N-Second")
	content.Store("proxies: [{name: 123, type: http}]")
	if cfg.Providers[testPool].Update() == nil {
		t.Fatal("invalid update accepted")
	}
	expectMembers(t, cfg, "N-Second")
	closeProviders(cfg)
	endpoint.Close()
	offline, ok := loadPool(t, fields, false)
	if !ok {
		t.Fatal("offline startup")
	}
	expectMembers(t, offline, "N-Second")
	// A cold miss starts a retry loop even on failure. Keep these negative
	// cache checks synchronous before the next test resets global DNS.
	once := strings.Replace(fields, "interval: 3600", "interval: 0", 1)
	if _, ok := loadPool(t, strings.Replace(once, "sample", "changed", 1), false); ok {
		t.Fatal("cross-auth cache reuse")
	}
	if _, ok := loadPool(t, strings.Replace(once, dir, poolDirectory(t, "ProviderCache"), 1), false); ok {
		t.Fatal("cross-source cache reuse")
	}
}

func TestProviderMixedAndPartialFailure(t *testing.T) {
	dir := poolDirectory(t, "Providers")
	old := C.Path.HomeDir()
	C.SetHomeDir(t.TempDir())
	t.Cleanup(func() { C.SetHomeDir(old) })
	file := filepath.Join(dir, "pool.yaml")
	if err := os.WriteFile(file, []byte(poolContent("B", "Same", "A")), 0600); err != nil {
		t.Fatal(err)
	}
	other := "wl_pd_00000000000000000000000000000002"
	missing := "wl_pd_00000000000000000000000000000003"
	data := fmt.Sprintf("mode: rule\nproxies: [{name: wl_static, type: direct}]\nproxy-providers:\n"+
		"  %s: {type: file, path: pool.yaml, wayline-directory: %q}\n"+
		"  %s: {type: inline, payload: [{name: Same, type: direct}, {name: C, type: direct}]}\n"+
		"  %s: {type: file, path: missing.yaml, wayline-directory: %q}\n"+
		"proxy-groups:\n"+
		" - {name: Main, type: select, proxies: [wl_static], wayline-titles: {wl_static: Static}, use: [%s,%s,%s], filter: '^A`^St`.*', wayline-selected: wl_static, empty-fallback: REJECT}\n"+
		" - {name: Other, type: select, use: [%s,%s], empty-fallback: REJECT}\n"+
		" - {name: Missing, type: select, use: [%s], empty-fallback: REJECT}\n"+
		"rules: ['DOMAIN,login.example.org,Main','MATCH,REJECT']", testPool, dir, other, missing, dir, testPool, other, missing, testPool, other, missing)
	cfg := &runtimePlan{}
	if d := checkedConfig([]byte(data), cfg, nil); d != nil {
		t.Fatal(d)
	}
	defer closeProviders(cfg)
	if cfg.startProviders() != "" {
		t.Fatal("failed sibling blocked working members")
	}
	state := expectMembers(t, cfg, "A", "Static", "B", "Same", "C")
	if !state.Failed || state.Current != "wl_static" {
		t.Fatal(state)
	}
	group := cfg.groupStates("")["Other"]
	if len(group.Members) != 5 || group.Members[1].ID == group.Members[3].ID {
		t.Fatal(group)
	}
	selector := cfg.Proxies["Other"].Adapter().(*outboundgroup.Selector)
	resolve := cfg.selection(selector, group.Members[3].ID)
	if resolve == nil {
		t.Fatal("distinct source could not be selected")
	}
	selector.WaylineSelect(resolve)
	if selector.Unwrap(nil, false).ProxyInfo().ProviderName != other {
		t.Fatal("selected wrong provider")
	}
}

func TestProviderHealthDuringRefresh(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	dir := poolDirectory(t, "Providers")
	path := filepath.Join(dir, "sample.yaml")
	write := func(name string) {
		data := fmt.Sprintf("proxies: [{name: %s, type: direct}]", name)
		if os.WriteFile(path+".new", []byte(data), 0600) != nil || os.Rename(path+".new", path) != nil {
			t.Fatal("file replacement")
		}
	}
	write("A")
	fields := fmt.Sprintf("type: file, path: sample.yaml, wayline-directory: %q, health-check: {enable: true, url: %q, interval: 1, lazy: false}", dir, server.URL+"/204")
	preview, ok := loadPool(t, fields, true)
	if !ok {
		t.Fatal("file preview")
	}
	expectMembers(t, preview, "N-A")
	time.Sleep(1200 * time.Millisecond)
	if requests.Load() != 0 {
		t.Fatal("preview started health checks")
	}
	cfg, ok := loadPool(t, fields, false)
	if !ok {
		t.Fatal("file startup")
	}
	expectMembers(t, cfg, "N-A")
	for _, name := range []string{"B", "C", "D"} {
		write(name)
		expectMembers(t, cfg, "N-"+name)
	}
	deadline := time.Now().Add(4 * time.Second)
	for requests.Load() < 2 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if requests.Load() < 2 {
		t.Fatal("native health check did not run")
	}
}

func TestProviderZeroIntervalRefresh(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, poolContent(fmt.Sprint(calls.Add(1))))
	}))
	defer server.Close()
	dir := poolDirectory(t, "ProviderCache")
	fields := fmt.Sprintf("type: http, url: %q, wayline-directory: %q", server.URL, dir)
	check := func(fields string, preview bool, want string) {
		cfg, ok := loadPool(t, fields, preview)
		defer closeProviders(cfg)
		if !ok {
			t.Fatal("missing cache")
		}
		expectMembers(t, cfg, want)
	}
	check(fields, true, "N-1")
	check(fields, false, "N-1")
	time.Sleep(5 * time.Millisecond)
	fields += fmt.Sprintf(", wayline-refresh: '%d'", time.Now().UnixMilli())
	check(fields, true, "N-2")
	check(fields, false, "N-2")
	if calls.Load() != 2 {
		t.Fatal("unexpected requests", calls.Load())
	}
	server.Close()
	time.Sleep(5 * time.Millisecond)
	offline := strings.Split(fields, ", wayline-refresh:")[0] + fmt.Sprintf(", interval: 0, wayline-refresh: '%d'", time.Now().UnixMilli())
	check(offline, false, "N-2")
}

func TestProviderMemberOptions(t *testing.T) {
	v := scopedVehicle{fingerprint: "safari", policy: map[string][]string{"+.example.org": {"192.0.2.1"}}}
	rows := []map[string]any{
		{"type": "trojan", "server": "entry.example.org"},
		{"type": "vless", "tls": true, "client-fingerprint": "chrome"},
		{"type": "vmess", "tls": false, "dialer-proxy": "DIRECT", "server": "entry.example.org"},
	}
	for _, row := range rows {
		if err := v.prepareMember(row); err != nil {
			t.Fatal(err)
		}
	}
	if rows[0]["client-fingerprint"] != "safari" || rows[0]["wayline-node-dns"] == nil || rows[1]["client-fingerprint"] != "chrome" || rows[2]["client-fingerprint"] != nil || rows[2]["wayline-node-dns"] != nil {
		t.Fatal("member defaults or dialer precedence")
	}
	dir := poolDirectory(t, "Providers")
	path := filepath.Join(dir, "pool.yaml")
	if err := os.WriteFile(path, []byte("proxies: [{name: A, type: http, server: 127.0.0.1, port: 80, dialer-proxy: DIRECT}]"), 0600); err != nil {
		t.Fatal(err)
	}
	cfg, ok := loadPool(t, fmt.Sprintf("type: file, path: pool.yaml, wayline-directory: %q", dir), true)
	defer closeProviders(cfg)
	if !ok || cfg.Providers[testPool].Proxies()[0].ProxyInfo().DialerProxy != "DIRECT" {
		t.Fatal("builtin dialer")
	}
}

func TestProviderAmbiguousChoice(t *testing.T) {
	dir := poolDirectory(t, "Providers")
	if err := os.WriteFile(filepath.Join(dir, "pool.yaml"), []byte(poolContent("One", "Two")), 0600); err != nil {
		t.Fatal(err)
	}
	data := fmt.Sprintf("mode: rule\nproxy-providers:\n  %s: {type: file, path: pool.yaml, wayline-directory: %q, override: {proxy-name: [{pattern: '^.*$', target: Same}]}}\nproxy-groups: [{name: Main, type: select, use: [%s], empty-fallback: REJECT}]\nrules: ['DOMAIN,login.example.org,Main','MATCH,REJECT']", testPool, dir, testPool)
	cfg := &runtimePlan{preview: true}
	if d := checkedConfig([]byte(data), cfg, nil); d != nil {
		t.Fatal(d)
	}
	defer closeProviders(cfg)
	if cfg.startProviders() != "" {
		t.Fatal("cannot load")
	}
	group := expectMembers(t, cfg, "Same", "Same")
	if cfg.selection(cfg.Proxies["Main"].Adapter().(*outboundgroup.Selector), group.Members[0].ID) != nil {
		t.Fatal("accepted ambiguous member")
	}
}

func TestProviderNativeHTTP(t *testing.T) {
	payload := poolContent("A")
	var otherHits atomic.Int32
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		otherHits.Add(1)
		if r.Header.Get("X-Test") != "sample" || r.Referer() == "" {
			t.Error("native redirect headers lost")
		}
		fmt.Fprint(w, payload)
	}))
	defer other.Close()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Test") != "sample" || !slices.Equal(r.Header.Values("User-Agent"), []string{"custom"}) {
			t.Error("same-origin header lost")
		}
		switch r.URL.Path {
		case "/redirect":
			http.Redirect(w, r, "/feed", http.StatusFound)
		case "/cross":
			http.Redirect(w, r, other.URL, http.StatusFound)
		case "/large":
			fmt.Fprint(w, payload+" ")
		case "/unsolicited":
			w.WriteHeader(http.StatusNotModified)
		case "/empty":
			w.WriteHeader(http.StatusNoContent)
		case "/partial":
			w.WriteHeader(http.StatusPartialContent)
			fmt.Fprint(w, payload)
		default:
			fmt.Fprint(w, payload)
		}
	}))
	defer server.Close()
	for _, path := range []string{"/redirect", "/cross", "/large", "/partial", "/unsolicited", "/empty"} {
		dir := poolDirectory(t, "ProviderCache")
		fields := fmt.Sprintf("type: http, url: %q, wayline-directory: %q, size-limit: %d, header: {X-Test: [sample], user-agent: [custom]}", server.URL+path, dir, len(payload))
		cfg, ok := loadPool(t, fields, true)
		if ok != (path == "/redirect" || path == "/cross" || path == "/partial") {
			t.Fatalf("%s: loaded=%v", path, ok)
		}
		if ok {
			expectMembers(t, cfg, "N-A")
		}
	}
	if otherHits.Load() == 0 {
		t.Fatal("missing cross-port redirect")
	}
}

// Compare actual ClientHello suites to explicit user choices, ignoring GREASE.
// Stop at the handshake, without sending a request through the proxy.
func TestServiceProviderClientHello(t *testing.T) {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	dir := poolDirectory(t, "Providers")
	capture := func(t *testing.T, cfg *runtimePlan) []uint16 {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
		defer cancel()
		done := make(chan error, 1)
		go func() {
			conn, err := cfg.Proxies["Main"].DialContext(ctx, &C.Metadata{Host: "target.example.org", DstPort: 443, NetWork: C.TCP})
			if conn != nil {
				conn.Close()
			}
			done <- err
		}()
		deadline, _ := ctx.Deadline()
		l.(*net.TCPListener).SetDeadline(deadline)
		conn, err := l.Accept()
		if err != nil {
			t.Fatal(err)
		}
		var suites []uint16
		server := tls.Server(conn, &tls.Config{GetConfigForClient: func(info *tls.ClientHelloInfo) (*tls.Config, error) {
			for _, id := range info.CipherSuites {
				if id>>8 != id&255 || id&15 != 10 {
					suites = append(suites, id)
				}
			}
			return nil, fmt.Errorf("end of sample")
		}})
		_ = server.HandshakeContext(ctx)
		conn.Close()
		if err := <-done; len(suites) == 0 {
			t.Fatal("missing ClientHello", err)
		}
		return suites
	}
	hello := func(t *testing.T, content, fingerprint string) []uint16 {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, "pool.yaml"), []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
		cfg, ok := loadPool(t, fmt.Sprintf("type: file, path: pool.yaml, wayline-directory: %q, wayline-fingerprint: %q", dir, fingerprint), true)
		if !ok {
			t.Fatal("provider failed")
		}
		return capture(t, cfg)
	}
	const uuid = "00000000-0000-4000-8000-000000000001"
	for _, scheme := range []string{"trojan", "vless", "vmess"} {
		t.Run(scheme, func(t *testing.T) {
			link := fmt.Sprintf("%s://%s@%s?security=tls", scheme, uuid, l.Addr())
			chrome := hello(t, link+"&fp=chrome#A", "")
			safari := hello(t, link+"&fp=safari#A", "")
			if slices.Equal(chrome, safari) {
				t.Fatal("indistinguishable references")
			}
			for _, tc := range []struct {
				content, setting string
				want             []uint16
			}{
				{link + "#A", "", chrome},
				{link + "#A", "safari", chrome},
				{base64.StdEncoding.EncodeToString([]byte(link + "#A")), "safari", chrome},
				{link + "&fp=chrome#A", "safari", chrome},
				{link + "&fp=safari#A", "chrome", safari},
			} {
				if !slices.Equal(hello(t, tc.content, tc.setting), tc.want) {
					t.Error("wrong fingerprint", tc.setting)
				}
			}
			if scheme == "trojan" {
				var calls atomic.Int32
				feed := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					switch calls.Add(1) {
					case 1:
						w.WriteHeader(http.StatusServiceUnavailable)
					case 2:
						fmt.Fprint(w, base64.StdEncoding.EncodeToString([]byte(link+"#A")))
					default:
						fmt.Fprint(w, link+"&fp=chrome#A")
					}
				}))
				defer feed.Close()
				fields := fmt.Sprintf("type: http, url: %q, wayline-directory: %q, wayline-fingerprint: safari, payload: [{name: A, type: trojan, server: 127.0.0.1, port: %d, password: sample}]", feed.URL, poolDirectory(t, "ProviderCache"), l.Addr().(*net.TCPAddr).Port)
				cfg, _ := loadPool(t, fields, true)
				if !slices.Equal(capture(t, cfg), safari) || cfg.Providers[testPool].Update() != nil || !slices.Equal(capture(t, cfg), chrome) {
					t.Fatal("expected Safari on YAML fallback and Chrome on converted response")
				}
				cached, _ := loadPool(t, fields, false)
				if calls.Load() != 2 || !slices.Equal(capture(t, cached), chrome) || cached.Providers[testPool].Update() != nil || !slices.Equal(capture(t, cached), chrome) {
					t.Fatal("HTTP cache or explicit fingerprint changed")
				}
			}
			if scheme == "vmess" {
				raw := fmt.Sprintf(`{"v":"2","ps":"A","add":"127.0.0.1","port":"%d","id":"%s","aid":"0","net":"tcp","tls":"tls"}`, l.Addr().(*net.TCPAddr).Port, uuid)
				for _, body := range []string{raw, strings.TrimSuffix(raw, "}") + `,"fp":"chrome"}`} {
					if !slices.Equal(hello(t, "vmess://"+base64.StdEncoding.EncodeToString([]byte(body)), "safari"), safari) {
						t.Error("missing VMess JSON default")
					}
				}
			}
			if scheme == "vless" {
				for _, flag := range []string{"TLS: true", "tls: 1", "tls: true"} {
					row := fmt.Sprintf("proxies: [{name: A, type: vless, uuid: %s, server: 127.0.0.1, port: %d, %s}]", uuid, l.Addr().(*net.TCPAddr).Port, flag)
					if !slices.Equal(hello(t, row, "safari"), safari) {
						t.Error("missing default", flag)
					}
				}
			}
		})
	}
}

func TestProviderHTTPCommit(t *testing.T) {
	var data atomic.Value
	data.Store(poolContent("First"))
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, data.Load())
	}))
	defer server.Close()
	dir := poolDirectory(t, "ProviderCache")
	fields := fmt.Sprintf("type: http, url: %q, wayline-directory: %q", server.URL, dir)
	cfg, ok := loadPool(t, fields, false)
	if !ok {
		t.Fatal("initial")
	}
	p := cfg.Providers[testPool]
	first := p.Proxies()[0]
	data.Store(poolContent("Second"))
	if err := os.Chmod(dir, 0500); err != nil {
		t.Fatal(err)
	}
	err := p.Update()
	if e := os.Chmod(dir, 0700); e != nil {
		t.Fatal(e)
	}
	if err == nil || p.Proxies()[0] != first {
		t.Fatal("published uncommitted update")
	}
	if err := p.Update(); err != nil {
		t.Fatal(err)
	}
	expectMembers(t, cfg, "N-Second")

	// A late unchanged response cannot refresh another process's replacement.
	path := filepath.Join(dir, cfg.external[testPool].cache.name)
	other := filepath.Join(dir, "other")
	if err := os.WriteFile(other, []byte(poolContent("Third")), 0600); err != nil {
		t.Fatal(err)
	}
	stamp := time.Unix(100, 0)
	if err := os.Chtimes(other, stamp, stamp); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(other, path); err != nil {
		t.Fatal(err)
	}
	if err := p.Update(); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(path); err != nil || !info.ModTime().Equal(stamp) {
		t.Fatal("touched a different response")
	}
}

func TestProviderHTTPRuleCommit(t *testing.T) {
	old := C.Path.HomeDir()
	C.SetHomeDir(t.TempDir())
	t.Cleanup(func() { C.SetHomeDir(old) })
	var body atomic.Value
	body.Store("DOMAIN,a.example.org")
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintln(w, body.Load())
	}))
	defer server.Close()
	dir := poolDirectory(t, "ProviderCache")
	data := fmt.Sprintf("mode: rule\nmixed-port: 7890\nrule-providers: {Sites: {type: http, url: %q, behavior: classical, format: text, wayline-directory: %q}}\nrules: ['RULE-SET,Sites,REJECT','MATCH,DIRECT']", server.URL, dir)
	var events eventLog
	plan, _, code := runtimeConfigWithLogs([]byte(data), &events)
	if code != "" {
		t.Fatal(code)
	}
	defer closeProviders(plan)
	if code := plan.startProviders(); code != "" {
		t.Fatal(code)
	}
	p := plan.RuleProviders["Sites"]
	hit := func() bool { return p.Match(&C.Metadata{Host: "a.example.org"}, C.RuleMatchHelper{}) }
	if !hit() {
		t.Fatal("initial rule missing")
	}
	body.Store("GEOIP,CN")
	if err := os.Chmod(dir, 0500); err != nil {
		t.Fatal(err)
	}
	err := p.Update()
	if e := os.Chmod(dir, 0700); e != nil {
		t.Fatal(e)
	}
	if err == nil || !hit() {
		t.Fatal("write failure published an empty strategy")
	}
	if err := p.Update(); err != nil || hit() || p.Count() != 0 {
		t.Fatal("zero-count update", err)
	}
	if err := p.Update(); err != nil {
		t.Fatal(err)
	}
	body.Store("DOMAIN,a.example.org")
	if err := p.Update(); err != nil || !hit() {
		t.Fatal("recovery", err)
	}
	var got []string
	for _, event := range events.snapshot(0) {
		if strings.HasPrefix(event.Code, "rule_") {
			got = append(got, event.Code+":"+event.Message)
		}
	}
	if !slices.Equal(got, []string{"rule_http:0:1", "rule_failed:0:0", "rule_http:0:0", "rule_http:0:1"}) {
		t.Fatal(got)
	}
}

func TestProviderRequiredParent(t *testing.T) {
	dir := poolDirectory(t, "Providers")
	path := filepath.Join(dir, "pool.yaml")
	if err := os.WriteFile(path, []byte(poolContent("B")), 0600); err != nil {
		t.Fatal(err)
	}
	data := fmt.Sprintf("mode: rule\nproxy-providers:\n  %s: {type: file, path: pool.yaml, wayline-directory: %q}\nproxy-groups:\n - {name: Pick, type: select, proxies: [DIRECT], use: [%s], wayline-selected: wl_pick_%x.%s, empty-fallback: REJECT}\n - {name: Outer, type: select, proxies: [Pick], wayline-require-proxy: true, empty-fallback: REJECT}\nrules: ['NETWORK,TCP,Outer','MATCH,REJECT']", testPool, dir, testPool, sha256.Sum256([]byte(testPool+"\x00B")), testPool)
	cfg := &runtimePlan{}
	if d := checkedConfig([]byte(data), cfg, nil); d != nil {
		t.Fatal(d)
	}
	defer closeProviders(cfg)
	if code := cfg.startProviders(); code != "" {
		t.Fatal(code)
	}
	if err := os.WriteFile(path, []byte(poolContent("A")), 0600); err != nil {
		t.Fatal(err)
	}
	if err := cfg.Providers[testPool].Update(); err != nil {
		t.Fatal(err)
	}
	if cfg.groupStates("")["Pick"].Current != "DIRECT" || cfg.verifyChoices() != "provider_selection" || cfg.resetSnapshot()["Pick"] == "" {
		t.Fatal("required parent accepted the ordinary default")
	}
}

func TestProviderHTTPChoicePublication(t *testing.T) {
	old := C.Path.HomeDir()
	C.SetHomeDir(t.TempDir())
	defer C.SetHomeDir(old)
	dir := poolDirectory(t, "ProviderCache")
	var content atomic.Value
	content.Store(poolContent("A", "C"))
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls.Add(1)
		switch body := content.Load().(string); body {
		case "503":
			w.WriteHeader(503)
		default:
			fmt.Fprint(w, body)
		}
	}))
	defer server.Close()
	start := func(pin string) *runtimePlan {
		t.Helper()
		data := fmt.Sprintf("mode: rule\nproxy-providers:\n  %s: {type: http, url: %q, wayline-directory: %q}\nproxy-groups: [{name: Main, type: select, use: [%s], empty-fallback: REJECT%s}]\nrules: ['NETWORK,TCP,Main','MATCH,REJECT']", testPool, server.URL, dir, testPool, pin)
		cfg := &runtimePlan{}
		if d := checkedConfig([]byte(data), cfg, nil); d != nil {
			t.Fatal(d)
		}
		if code := cfg.startProviders(); code != "" {
			t.Fatal(code)
		}
		return cfg
	}
	closeProviders(start(""))
	content.Store(poolContent("A", "B"))
	id := fmt.Sprintf("wl_pick_%x.%s", sha256.Sum256([]byte(testPool+"\x00B")), testPool)
	cfg := start(", wayline-selected: " + id)
	defer closeProviders(cfg)
	if calls.Load() != 2 || expectMembers(t, cfg, "A", "B").Current != id || len(cfg.resetSnapshot()) != 0 {
		t.Fatal("cache miss consumed pin")
	}
	pool := cfg.Providers[testPool]
	for _, body := range []string{"503", "proxies: [", "proxies: []"} {
		content.Store(body)
		if pool.Update() == nil || expectMembers(t, cfg, "A", "B").Current != id {
			t.Fatal("failed update consumed pin")
		}
	}
	for _, name := range []string{"C", "B"} {
		content.Store(poolContent("A", name))
		if err := pool.Update(); err != nil {
			t.Fatal(err)
		}
		state := expectMembers(t, cfg, "A", name)
		if state.Current != state.Members[0].ID || cfg.resetSnapshot()["Main"] != id {
			t.Fatal("default was not retained", state)
		}
	}
}

// A manual refresh and a missing cached pin share one native attempt.
// A blocked download must not hold up the cache decision for another pool.
func TestProviderHTTPInitialRefresh(t *testing.T) {
	old := C.Path.HomeDir()
	C.SetHomeDir(t.TempDir())
	defer C.SetHomeDir(old)
	dir := poolDirectory(t, "ProviderCache")
	const other = "wl_pd_00000000000000000000000000000002"
	var calls atomic.Int32
	var fail atomic.Bool
	seen := make(chan struct{}, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case seen <- struct{}{}:
		default:
		}
		calls.Add(1)
		if fail.Load() {
			w.WriteHeader(503)
			return
		}
		fmt.Fprint(w, poolContent("A", "C"))
	}))
	defer server.Close()
	load := func(pin, refresh, extra, use, spare string) *runtimePlan {
		t.Helper()
		data := fmt.Sprintf(`mode: rule
proxy-providers:
  %s: {type: http, interval: 0, url: "%s/main", wayline-directory: %q%s}
%s
proxy-groups:
  - {name: Main, type: select, use: [%s%s], empty-fallback: REJECT%s}
%s
rules: ['NETWORK,TCP,Main','MATCH,REJECT']`, testPool, server.URL, dir, refresh, extra, testPool, use, pin, spare)
		cfg := &runtimePlan{}
		if d := checkedConfig([]byte(data), cfg, nil); d != nil {
			t.Fatal(d)
		}
		t.Cleanup(func() { closeProviders(cfg) })
		return cfg
	}
	if code := load("", "", "", "", "").startProviders(); code != "" || calls.Load() != 1 {
		t.Fatal(code, calls.Load())
	}
	refresh := fmt.Sprintf(", wayline-refresh: %d", time.Now().Add(time.Minute).UnixMilli())
	legacy := fmt.Sprintf(", wayline-selected: wl_pick_%x", sha256.Sum256([]byte(testPool+"\x00B")))
	fail.Store(true)
	for _, pin := range []string{legacy, legacy + "." + testPool, ""} {
		calls.Store(0)
		cfg := load(pin, refresh, "", "", "")
		want := "provider_selection"
		if pin == "" {
			want = ""
		}
		if code := cfg.startProviders(); code != want || calls.Load() != 1 || len(cfg.resetSnapshot()) != 0 {
			t.Errorf("refresh %q: %s, calls %d, resets %v", pin, code, calls.Load(), cfg.resetSnapshot())
		}
	}
	spare := fmt.Sprintf("  - {name: Spare, type: select, use: [%s], empty-fallback: REJECT, wayline-selected: wl_pick_%x.%s}", other, sha256.Sum256([]byte(other+"\x00B")), other)
	for _, use := range []string{"", ", " + other} {
		select {
		case <-seen:
		default:
		}
		block, release := make(chan struct{}, 1), make(chan struct{})
		slow := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			block <- struct{}{}
			<-release
			w.WriteHeader(503)
		}))
		t.Cleanup(slow.Close)
		extra := fmt.Sprintf("  %s: {type: http, interval: 0, url: %q, wayline-directory: %q}", other, slow.URL, dir)
		calls.Store(0)
		cfg := load(legacy, "", extra, use, spare)
		done := make(chan string, 1)
		go func() { done <- cfg.startProviders() }()
		select {
		case <-block:
		case <-time.After(3 * time.Second):
			t.Error("other download did not start")
		}
		select {
		case <-seen:
		case <-time.After(2 * time.Second):
			t.Error("cached miss waited for a remote response", use)
		}
		close(release)
		want := "provider_selection"
		if use != "" {
			want = "provider_failed"
		}
		if code := <-done; code != want || calls.Load() != 1 || len(cfg.resetSnapshot()) != 0 {
			t.Fatal(code, calls.Load(), cfg.resetSnapshot())
		}
	}
}

func TestProviderDiagnosticPrivacy(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "private-body", http.StatusForbidden)
	}))
	defer server.Close()
	fields := fmt.Sprintf("type: http, url: %q, wayline-directory: %q", server.URL+"/private-path", poolDirectory(t, "ProviderCache"))
	cfg, ok := loadPool(t, fields, false)
	events := cfg.external[testPool].events
	events.observe(log.Event{LogLevel: log.WARNING, Payload: "[Provider] private-body"})
	lines := events.startupEvidence()
	if ok || !slices.Equal(lines, []string{
		"[Provider] P1 cache_missing", "[Provider] P1 cache_unusable",
		"[Provider] P1 download_started configured_proxy default", "[Provider] P1 failed HTTP 403",
		"[Provider] P1 members 0 group G2 Selector members 0 fallback Reject",
	}) {
		t.Fatalf("unexpected startup evidence %q", lines)
	}
	for range 100 {
		cfg.external[testPool].observeProvider("members 1 group G2 Selector members 1 fallback Reject")
	}
	retained := events.startupEvidence()
	if len(retained) < 4 || !slices.Equal(retained[:4], lines[:4]) {
		t.Fatal("group summaries displaced failure evidence")
	}
	if len(strings.Join(retained, "   ")) > 3000 {
		t.Fatal("unbounded failure frame")
	}
	if providerReason(context.DeadlineExceeded) != "timeout" || providerReason(fmt.Errorf("private-path")) != "download" {
		t.Fatal("provider error classification")
	}
}
