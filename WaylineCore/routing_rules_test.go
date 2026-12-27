package main

import (
	"encoding/json"
	"net/netip"
	"os"
	"sort"
	"strings"
	"testing"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rules"
	"github.com/metacubex/mihomo/rules/common"
)

// Keep the payload in sync with the v3 Swift compiler fixture. Run the native
// matcher with a counting helper, without opening listeners or doing DNS.
func TestServiceAddressConditions(t *testing.T) {
	const service = "AND,((OR,((DOMAIN-SUFFIX,example.org),(IP-CIDR,192.0.2.0/24,no-resolve),(IP-CIDR,2001:db8::/32,no-resolve))),(NOT,((OR,((DOMAIN,login.example.org),(IP-CIDR,192.0.2.12/32,no-resolve),(IP-CIDR,2001:db8::1/128,no-resolve))))))"
	parse := func(raw string) C.Rule {
		t.Helper()
		kind, body, target, params := common.ParseRulePayload(raw, true)
		rule, err := rules.ParseRule(kind, body, target, params, nil)
		if err != nil {
			t.Fatal(err)
		}
		return rule
	}
	rule := parse("AND,((PROCESS-NAME,Example),(" + service + "),(DST-PORT,443)),REJECT")
	for _, tc := range []struct {
		host, ip string
		want     bool
	}{
		{"example.org", "", true}, {"img.example.org", "", true},
		{"example.org", "192.0.2.12", false}, {"example.org", "2001:db8::1", false},
		{"login.example.org", "", false}, {"other.example.net", "", false},
		{"", "192.0.2.12", false}, {"", "192.0.2.13", true},
		{"", "2001:db8::1", false}, {"", "2001:db8::2", true},
	} {
		ip, _ := netip.ParseAddr(tc.ip)
		m := &C.Metadata{Host: tc.host, DstIP: ip, Process: "Example", DstPort: 443}
		ok, _ := rule.Match(m, C.RuleMatchHelper{ResolveIP: func() { t.Error("unexpected service resolution") }})
		if ok != tc.want {
			t.Errorf("%+v: match = %v", tc, ok)
		}
	}
	withCustom := parse("OR,((DOMAIN,login.example.org),(IP-CIDR,203.0.113.10/32),(" + service + ")),REJECT")
	m := &C.Metadata{Host: "login.example.org"}
	if ok, _ := withCustom.Match(m, C.RuleMatchHelper{}); !ok {
		t.Error("explicit domain must override exclusion")
	}
	m.Host = "api.example.org"
	calls := 0
	if hit, _ := withCustom.Match(m, C.RuleMatchHelper{ResolveIP: func() { calls++; m.DstIP = netip.MustParseAddr("192.0.2.12") }}); hit || calls != 1 {
		t.Fatalf("custom IP must resolve before testing service exclusions: %v, %d", hit, calls)
	}
	if hit, _ := parse("DOMAIN-SUFFIX,example.org,DIRECT").Match(m, C.RuleMatchHelper{}); !hit {
		t.Fatal("excluded host must fall through")
	}
	m = &C.Metadata{Host: "other.example.net"}
	resolves := 0
	ok, _ := withCustom.Match(m, C.RuleMatchHelper{ResolveIP: func() {
		resolves++
		m.DstIP = netip.MustParseAddr("203.0.113.10")
	}})
	if !ok || resolves != 1 {
		t.Fatalf("custom IP resolution changed: match %v, lookups %d", ok, resolves)
	}
}

// Exercise the bundled offline data with Mihomo itself. In particular, a broader
// parent must not steal a sibling service's traffic when its rule comes first.
func TestBundledRoutingServices(t *testing.T) {
	var data struct {
		Entries map[string][]struct{ Type, Value string }
	}
	raw, err := os.ReadFile("../Wayline/Resources/Routing/services.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &data); err != nil {
		t.Fatal(err)
	}
	compiled := map[string]C.Rule{}
	for id, entries := range data.Entries {
		var terms []string
		for _, entry := range entries {
			value := entry.Value
			switch entry.Type {
			case "domain":
				value = "DOMAIN," + value
			case "domainSuffix":
				value = "DOMAIN-SUFFIX," + value
			case "subdomains":
				value = "DOMAIN-WILDCARD,*." + value
			case "cidr":
				value = "IP-CIDR," + value + ",no-resolve"
			case "ip":
				ip := netip.MustParseAddr(value)
				value = "IP-CIDR," + netip.PrefixFrom(ip, ip.BitLen()).String() + ",no-resolve"
			default:
				t.Fatal(entry.Type)
			}
			terms = append(terms, "("+value+")")
		}
		kind, body, target, params := common.ParseRulePayload("OR,("+strings.Join(terms, ",")+"),REJECT", true)
		rule, err := rules.ParseRule(kind, body, target, params, nil)
		if err != nil {
			t.Fatalf("%s: %v", id, err)
		}
		compiled[id] = rule
	}
	for request, expected := range map[string]string{
		"api.github.com": "github", "registry.npmjs.org": "npm",
		"copilot-proxy.githubusercontent.com": "github-copilot", "api.githubcopilot.com": "github-copilot",
		"grok.x.com": "grok,x", "x.com": "x", "grok.com": "grok",
		"api.openai.com": "openai", "api.anthropic.com": "claude", "gemini.google.com": "google-ai",
		"accounts.google.com": "", "aistudio.google.com": "google-ai", "generativelanguage.googleapis.com": "google-ai",
		"www.netflix.com": "netflix", "video.nflxvideo.net": "netflix", "www.disneyplus.com": "disney-plus",
		"playback.dssott.com": "disney-plus", "www.espn.com": "", "example.amazonaws.com": "",
		"t.me": "telegram", "91.108.4.0": "telegram", "91.108.7.255": "telegram", "91.108.3.255": "",
		"2001:b28:f23d::1": "telegram", "2001:b28:f23e::1": "",
	} {
		var matches []string
		for id, rule := range compiled {
			m := &C.Metadata{Host: request}
			if ip, err := netip.ParseAddr(request); err == nil {
				m.Host = ""
				m.DstIP = ip
			}
			if hit, _ := rule.Match(m, C.RuleMatchHelper{ResolveIP: func() { t.Fatal("service triggered DNS") }}); hit {
				matches = append(matches, id)
			}
		}
		sort.Strings(matches)
		if strings.Join(matches, ",") != expected {
			t.Errorf("%s matched %v, expected %s", request, matches, expected)
		}
	}
}
