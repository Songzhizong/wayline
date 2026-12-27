package main

import (
	"net/netip"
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
	withCustom := parse("OR,((" + service + "),(DOMAIN,login.example.org),(IP-CIDR,203.0.113.10/32)),REJECT")
	m := &C.Metadata{Host: "login.example.org"}
	if ok, _ := withCustom.Match(m, C.RuleMatchHelper{}); !ok {
		t.Error("explicit domain must override exclusion")
	}
	m.Host = "other.example.net"
	resolves := 0
	ok, _ := withCustom.Match(m, C.RuleMatchHelper{ResolveIP: func() {
		resolves++
		m.DstIP = netip.MustParseAddr("203.0.113.10")
	}})
	if !ok || resolves != 1 {
		t.Fatalf("custom IP resolution changed: match %v, lookups %d", ok, resolves)
	}
}
