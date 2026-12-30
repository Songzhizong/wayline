package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	C "github.com/metacubex/mihomo/constant"
)

func TestRuleLocations(t *testing.T) {
	C.SetHomeDir(t.TempDir())
	for _, tc := range []struct{ section, input string }{
		{"rules", "mode: rule\nrules: ['DOMAIN,example.org,REJECT','DOMAIN-REGEX,[private-marker,DIRECT','MATCH,REJECT']"},
		{"sub-rules", "mode: rule\nrules: ['SUB-RULE,(NETWORK,TCP),private-marker','MATCH,DIRECT']\nsub-rules: {private-marker: ['DOMAIN,example.org,REJECT', 'DOMAIN-REGEX,[private-marker,DIRECT'], a: ['MATCH,DIRECT']}"},
		{"rule-providers", "mode: rule\nrules: ['RULE-SET,private-marker,REJECT','MATCH,DIRECT']\nrule-providers: {private-marker: {type: inline, behavior: classical, payload: ['DOMAIN,example.org','DOMAIN-REGEX,[private-marker']}, a: {type: inline, behavior: classical, payload: ['NETWORK,TCP']}}"},
	} {
		t.Run(tc.section, func(t *testing.T) {
			d := check([]byte(tc.input))
			data, err := json.Marshal(d)
			if err != nil || bytes.Contains(data, []byte("private-marker")) {
				t.Fatal("sensitive diagnostic")
			}
			want := "invalid_rule"
			if tc.section == "rule-providers" {
				want = "provider_content"
			}
			if d == nil || d.Code != want || d.Section != tc.section || d.Index == nil || *d.Index != 1 {
				t.Fatal("lost rule location")
			}
			if tc.section == "rules" && d.Group != nil || tc.section != "rules" && (d.Group == nil || *d.Group != 1) {
				t.Fatal("wrong sorted definition")
			}
			if _, _, code := runtimeConfig([]byte(tc.input)); code != want {
				t.Fatal("cold validation disagrees")
			}
		})
	}
}

func TestRuleAmbiguousLocation(t *testing.T) {
	C.SetHomeDir(t.TempDir())
	forged := "mode: rule\nrules: ['MATCH,REJECT']\nsub-rules: {a: ['MATCH,REJECT'], 'a][0] [MATCH,REJECT] error: ': ['DOMAIN-REGEX,[,DIRECT']}"
	if d := check([]byte(forged)); d == nil || d.Section != "sub-rules" || d.Index != nil || d.Group != nil {
		t.Fatal("ambiguous key should only identify the section")
	}
	cycle := "mode: rule\nrules: ['MATCH,DIRECT']\nsub-rules: {a: ['SUB-RULE,(NETWORK,TCP),a']}"
	if d := check([]byte(cycle)); d == nil || d.Code != "subrule_cycle" || d.Index != nil || d.Group != nil {
		t.Fatal("cycle is not a specific row")
	}
}

func TestRuleValidationPaths(t *testing.T) {
	C.SetHomeDir(t.TempDir())
	const header = "mode: rule\nmixed-port: 7890\nfind-process-mode: off\n"
	config := func(line string) []byte {
		return []byte(header + "rules: ['" + line + "','MATCH,DIRECT']")
	}
	const nested = "AND,((DOMAIN-REGEX,^a{1,3}$),(NETWORK,TCP)),REJECT"
	if d := check(config(nested)); d != nil {
		t.Fatal(d.Code)
	}
	active, _, failure := runtimeConfig(config(nested))
	if failure != "" {
		t.Fatal(failure)
	}
	rt := &localRuntime{active: active}
	next, code := rt.prepare(config(strings.Replace(nested, "1,3", "1,2", 1)))
	if code != 0 || next == nil {
		t.Fatal("valid live replacement rejected")
	}
	for _, plan := range []*runtimePlan{active, next} {
		if len(plan.Rules) != 2 || plan.Rules[1].Adapter() != "DIRECT" {
			t.Fatal("lost tail")
		}
		hit, target := plan.Rules[0].Match(&C.Metadata{Host: "aaa", NetWork: C.TCP}, C.RuleMatchHelper{})
		if hit != (plan == active) || hit && target != "REJECT" {
			t.Fatal("native nested regex changed")
		}
	}
	if plan, status := rt.prepare(config("PROCESS-NAME,example,REJECT")); status != 0 || plan == nil {
		t.Fatal("process rule rejected with lookup off")
	}
	for _, tc := range []struct {
		data []byte
		code int
	}{
		{config("DOMAIN-REGEX,[,REJECT"), 400},
		{config("DST-PORT,65537,REJECT"), 400},
		{config("DOMAIN,example.org,missing"), 400},
		{[]byte(header + "rules: ['MATCH,DIRECT']\nsub-rules: {a: ['MATCH,REJECT']}"), 409},
		{[]byte(header + "rules: ['MATCH,DIRECT']\nrule-providers: {a: {type: inline, behavior: classical, payload: ['DOMAIN,example.org']}}"), 409},
	} {
		if candidate, status := rt.prepare(tc.data); status != tc.code || candidate != nil || rt.active != active {
			t.Fatalf("failed replacement changed graph or status (%d)", status)
		}
	}
	if d := check(config("FINAL,DIRECT")); d == nil || d.Code != "invalid_rule" {
		t.Fatal("FINAL requires source normalization")
	}
	for _, tc := range []struct {
		flag  string
		calls int
	}{{"no-resolve", 0}, {"no-resolv", 1}} {
		data := config("IP-CIDR,192.0.2.0/24,REJECT," + tc.flag)
		if d := check(data); d != nil {
			t.Fatal(d.Code)
		}
		plan, status := rt.prepare(data)
		if status != 0 {
			t.Fatal(status)
		}
		calls := 0
		plan.Rules[0].Match(&C.Metadata{Host: "example.org"}, C.RuleMatchHelper{ResolveIP: func() { calls++ }})
		if calls != tc.calls {
			t.Fatal("native option handling changed")
		}
	}
}

func TestParsedRuleDependencies(t *testing.T) {
	C.SetHomeDir(t.TempDir())
	var sockets atomic.Int32
	old := dialer.DefaultSocketHook
	defer func() { dialer.DefaultSocketHook = old }()
	dialer.DefaultSocketHook = func(_, _ string, _ syscall.RawConn) error {
		sockets.Add(1)
		return syscall.EPERM
	}
	const header = "mode: rule\nmixed-port: 7890\nfind-process-mode: off\n"
	for _, tc := range []struct{ predicate, failure string }{
		{"DOMAIN-REGEX,^(process-name,foo|geosite:foo|geoip,cn|app)$", ""},
		{"SRC-GEOIP,LAN", ""},
		{"PROCESS-PATH-WILDCARD,/example/*", ""},
		{"PROCESS-NAME-WILDCARD,test*", ""},
		{"PROCESS-PATH-REGEX,two", ""},
		{"PROCESS-NAME,one", ""},
		{"GEOIP,CN", "invalid_rule"}, {"SRC-GEOIP,CN", "invalid_rule"},
		{"GEOSITE,example", "invalid_rule"}, {"IP-ASN,64500", "invalid_rule"}, {"SRC-IP-ASN,64500", "invalid_rule"},
	} {
		nested := "AND,((NETWORK,TCP),(NOT,((" + tc.predicate + "))))"
		for _, body := range []string{
			"rules: ['" + nested + ",REJECT','MATCH,DIRECT']",
			"rules: ['SUB-RULE,(" + nested + "),a','MATCH,DIRECT']\nsub-rules: {a: ['MATCH,REJECT']}",
			"rules: ['SUB-RULE,(NETWORK,TCP),a','MATCH,DIRECT']\nsub-rules: {a: ['" + nested + ",REJECT']}",
			"rules: ['RULE-SET,a,REJECT','MATCH,DIRECT']\nrule-providers: {a: {type: inline, behavior: classical, payload: ['" + nested + "']}}",
		} {
			want := tc.failure
			if want != "" && strings.Contains(body, "type: inline") {
				want = "provider_content"
			}
			data := []byte(header + body)
			d := check(data)
			if d != nil && d.Code != want || d == nil && want != "" {
				t.Errorf("offline %s: %v want %q", body, d, want)
			}
			if _, _, failure := runtimeConfig(data); failure != want {
				t.Errorf("%s: got %q, want %q", body, failure, want)
			}
		}
	}
	if sockets.Load() != 0 {
		t.Fatal("unexpected geodata socket", sockets.Load())
	}
}

// MMDB is a process singleton. Keep the synthetic database out of other tests.
func TestRuleCountries(t *testing.T) {
	if os.Getenv("WAYLINE_RULE_COUNTRIES") != "1" {
		cmd := exec.Command(os.Args[0], "-test.run=^TestRuleCountries$")
		cmd.Env = append(os.Environ(), "WAYLINE_RULE_COUNTRIES=1")
		if output, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, output)
		}
		return
	}
	t.Chdir(t.TempDir())
	C.SetHomeDir(t.TempDir())
	data := countryFixture()
	t.Setenv("WAYLINE_COUNTRY_SHA256", fmt.Sprintf("%x", sha256.Sum256(data)))
	config := []byte("mode: rule\nmixed-port: 7890\nrules: ['GEOIP,CN,REJECT,no-resolve','GEOIP,US,DIRECT,no-resolve','MATCH,REJECT']")
	if d := check(config); d == nil || d.Code != "invalid_country" {
		t.Fatal("missing database accepted")
	}
	if err := os.WriteFile("country.snapshot", data, 0600); err != nil {
		t.Fatal(err)
	}
	plan, _, failure := runtimeConfig(config)
	if failure != "" {
		t.Fatal(failure)
	}
	rt := &localRuntime{active: plan}
	next, status := rt.prepare(config)
	if status != 0 {
		t.Fatal(status)
	}
	for _, cfg := range []*runtimePlan{plan, next} {
		for want, text := range []string{"2001:db8::1", "192.0.2.1"} {
			target := &C.Metadata{DstIP: netip.MustParseAddr(text)}
			for i, rule := range cfg.Rules[:2] {
				hit, _ := rule.Match(target, C.RuleMatchHelper{})
				if hit != (i == want) {
					t.Fatal("country mismatch")
				}
			}
		}
	}
	t.Setenv("WAYLINE_COUNTRY_SHA256", "")
	if _, status := rt.prepare([]byte("mode: rule\nmixed-port: 7890\nrules: ['MATCH,REJECT']")); status != 409 {
		t.Fatal("database change requires restart")
	}
}

func TestRuleNativeClassicalPayloads(t *testing.T) {
	C.SetHomeDir(t.TempDir())
	for _, tc := range []struct {
		row      string
		accepted bool
	}{
		{"NETWORK,UDP", true},
		{"DST-PORT,[1-65535]", true},
		{"DST-PORT,[1-65536]", false},
		{"IN-TYPE,HTTP / SOCKS", true},
		{"IN-TYPE,HTTP / unknown", false},
		{"IN-USER,Example/", false},
		{"IN-NAME,Example/", false},
		{"NETWORK,icmp", false},
		{"IP-CIDR,192.0.2.0/24,no-resolve", true},
		{"IP-CIDR,192.0.2.0/33,no-resolve", false},
		{"SRC-IP-CIDR,192.0.2.0/33", false},
		{"IP-CIDR6,2001:db8::/128", true},
		{"IP-CIDR6,2001:db8::/129", false},
		{"IP-SUFFIX,192.0.2.0/8", true},
		{"IP-SUFFIX,192.0.2.0/33", false},
		{"AND,((NETWORK,TCP),(SRC-IP-SUFFIX,192.0.2.0/33))", false},
		// The native parser is more permissive here. Keep the Swift guards.
		{"DST-PORT,80//443", true},
		{"DSCP,*", true},
		{"DOMAIN,https://example.org", true},
	} {
		t.Run(tc.row, func(t *testing.T) {
			data := []byte("mode: rule\nrules: ['RULE-SET,A,REJECT','MATCH,DIRECT']\nrule-providers: {A: {type: inline, behavior: classical, payload: ['DOMAIN,example.org','" + tc.row + "']}}")
			d := check(data)
			if tc.accepted {
				if d != nil {
					t.Fatal("unexpected rejection")
				}
			} else if d == nil || d.Code != "provider_content" || d.Group == nil || *d.Group != 0 || d.Index == nil || *d.Index != 1 {
				t.Fatal("unexpected acceptance or missing location")
			}
		})
	}
}

func TestExternalClassicalResources(t *testing.T) {
	t.Chdir(t.TempDir())
	old := C.Path.HomeDir()
	t.Cleanup(func() { C.SetHomeDir(old) })
	dir := poolDirectory(t, "Providers")
	data := []byte(fmt.Sprintf("mode: rule\nmixed-port: 7890\nfind-process-mode: off\nrule-providers: {Sites: {type: file, behavior: classical, format: text, path: list, wayline-directory: %q}}\nrules: ['RULE-SET,Sites,REJECT','MATCH,DIRECT']", dir))
	t.Setenv("WAYLINE_COUNTRY_SHA256", "")
	for _, row := range []string{"PROCESS-NAME-REGEX,^Example$", "NOT,((PROCESS-PATH,Example))",
		"AND,((NETWORK,TCP),(GEOIP,CN))", "OR,((NETWORK,TCP),(IP-ASN,64500))"} {
		t.Run("fallback/"+row, func(t *testing.T) {
			C.SetHomeDir(t.TempDir())
			cfg := bytes.Replace(data, []byte("path: list"), []byte("path: list, payload: ['"+row+"']"), 1)
			if _, _, code := runtimeConfig(cfg); code != "" {
				t.Fatal(code)
			}
		})
	}
	for _, tc := range []struct {
		row   string
		count int
	}{
		{"NETWORK,icmp", 1},
		{"AND,((NETWORK,icmp),(GEOIP,CN))", 1},
		{"OR,((DOMAIN-REGEX,[bad),(GEOSITE,example))", 1},
		{"AND,((OR,((NETWORK,icmp),(DOMAIN,example.org))),(IP-ASN,64500))", 1},
		{"AND,((GEOIP,CN),(NETWORK,icmp))", 1},
		{"IP-CIDR,192.0.2.0/33", 1},
		{"IP-SUFFIX,192.0.2.0/33", 1},
		{"DOMAIN-REGEX,[bad", 1},
		{"PROCESS-NAME-REGEX,[bad", 1},
		{"AND,((NETWORK,icmp),(PROCESS-NAME,Example))", 1},
		{"AND,((PROCESS-NAME,Example),(NETWORK,icmp))", 1},
		{"PROCESS-NAME-REGEX,^Example$", 2},
		{"AND,((NETWORK,TCP),(OR,((GEOIP,CN),(DOMAIN,example.org))))", 1},
		{"GEOSITE,example", 1},
		{"GEOIP,CN", 1},
		{"AND,((NETWORK,TCP),(PROCESS-NAME,Example))", 2},
		{"GEOIP,LAN", 2},
		{"GEOIP,CN,no-resolve", 2},
	} {
		t.Run(tc.row, func(t *testing.T) {
			C.SetHomeDir(t.TempDir())
			withCountry := tc.row == "GEOIP,CN,no-resolve"
			if withCountry {
				db := countryFixture()
				if err := os.WriteFile("country.snapshot", db, 0600); err != nil {
					t.Fatal(err)
				}
				t.Setenv("WAYLINE_COUNTRY_SHA256", fmt.Sprintf("%x", sha256.Sum256(db)))
			}
			plan, _, code := runtimeConfig(data)
			if code != "" {
				t.Fatal(code)
			}
			defer closeProviders(plan)
			if err := os.WriteFile(dir+"/list", []byte("DOMAIN,example.org\n"+tc.row+"\n"), 0600); err != nil {
				t.Fatal(err)
			}
			code = plan.startProviders()
			p := plan.RuleProviders["Sites"]
			if code != "" || p.Count() != tc.count || !p.Match(&C.Metadata{Host: "example.org"}, C.RuleMatchHelper{}) {
				t.Fatalf("valid classical entry lost: %q, count %d", code, p.Count())
			}
			if withCountry && (!plan.country || !p.Match(&C.Metadata{DstIP: netip.MustParseAddr("2001:db8::1")}, C.RuleMatchHelper{})) {
				t.Fatal("external set did not use verified country data", code)
			}
		})
	}
}

func TestProviderRuleFileUpdate(t *testing.T) {
	old := C.Path.HomeDir()
	C.SetHomeDir(t.TempDir())
	t.Cleanup(func() { C.SetHomeDir(old) })
	dir := poolDirectory(t, "Providers")
	data := []byte(fmt.Sprintf("mode: rule\nmixed-port: 7890\nfind-process-mode: off\nrule-providers: {Sites: {type: file, behavior: classical, format: text, path: list, wayline-directory: %q}}\nrules: ['RULE-SET,Sites,REJECT','MATCH,DIRECT']", dir))
	write := func(row string) {
		t.Helper()
		if err := os.WriteFile(dir+"/new", []byte(row+"\n"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(dir+"/new", dir+"/list"); err != nil {
			t.Fatal(err)
		}
	}
	write("DOMAIN,a.example.org")
	plan, _, code := runtimeConfig(data)
	if code != "" {
		t.Fatal(code)
	}
	defer closeProviders(plan)
	if code := plan.startProviders(); code != "" {
		t.Fatal(code)
	}
	p := plan.RuleProviders["Sites"]
	hit := func(name string) bool { return p.Match(&C.Metadata{Host: name + ".example.org"}, C.RuleMatchHelper{}) }
	if !hit("a") || hit("b") {
		t.Fatal("initial rules")
	}
	write("DOMAIN,b.example.org")
	deadline := time.Now().Add(4 * time.Second)
	for !hit("b") && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if hit("a") || !hit("b") {
		t.Fatal("file update")
	}
}
