package main

import (
	"bytes"
	"crypto/sha256"
	"io"
	"os"
	"regexp"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/component/process"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"go.yaml.in/yaml/v3"
)

// Parsing can initialize geography data even within nested predicates.
// Reject these inputs before invoking it, including classical provider rows.
var geo = regexp.MustCompile("(?i)(^|[(,])[[:space:]]*(SRC-)?(GEOIP|GEOSITE|IP-ASN)[[:space:]]*[:,]")
var location = regexp.MustCompile("^(rules|proxy)(?:\\[| )([0-9]+)(?:\\]|:)")

func check(data []byte) *diagnostic { return checkedConfig(data, nil, nil) }

// Both commands validate the exact graph returned by the upstream parser.
// The caller must still enforce the stricter local-only runtime boundary.
func checkedConfig(data []byte, output, live *runtimePlan) (failure *diagnostic) {
	defer func() {
		if recover() != nil {
			failure = &diagnostic{Code: "parser_failed"}
		}
	}()
	var doc yaml.Node
	decoder := yaml.NewDecoder(bytes.NewReader(data))
	if decoder.Decode(&doc) != nil || decoder.Decode(&yaml.Node{}) != io.EOF || len(doc.Content) != 1 || doc.Content[0].Kind != yaml.MappingNode {
		return &diagnostic{Code: "invalid_yaml"}
	}
	root := doc.Content[0]
	if !safeTree(root, 0) {
		return &diagnostic{Code: "unsafe_yaml"}
	}
	for i := 0; i < len(root.Content); i += 2 {
		key, value := root.Content[i].Value, root.Content[i+1]
		if !allowed(key, value) {
			return &diagnostic{Code: "offline_unsupported", Section: safeSection(key)}
		}
	}
	if field(root, "mode").Value != "rule" || len(field(root, "rules").Content) == 0 {
		return &diagnostic{Code: "invalid_configuration"}
	}
	if output != nil {
		output.country = countryNeeds(root)
		if bind := field(root, "bind-address"); bind.Kind != 0 && bind.Value != "127.0.0.1" {
			return &diagnostic{Code: "unsafe_listener"}
		}
		if auth := field(root, "authentication"); auth.Kind != 0 && (auth.Kind != yaml.SequenceNode || len(auth.Content) != 1 || !strings.Contains(auth.Content[0].Value, ":")) {
			return &diagnostic{Code: "invalid_authentication"}
		}
		// Retain no raw parser nodes. Compare all non-routing settings before
		// a graph replacement, including future admitted keys.
		fixed := map[string]*yaml.Node{}
		for i := 0; i < len(root.Content); i += 2 {
			key := root.Content[i].Value
			switch key {
			case "proxy-providers":
				output.restartOnly = true
			case "proxies":
				output.restartOnly = output.restartOnly || hasDialer(root.Content[i+1])
			case "proxy-groups":
				for _, group := range root.Content[i+1].Content {
					if field(group, "type").Value != "select" || field(group, "use").Kind != 0 {
						output.restartOnly = true
					}
				}
			case "rule-providers", "sub-rules":
				output.restartOnly = true
			case "rules":
			default:
				fixed[key] = root.Content[i+1]
			}
		}
		settings, err := yaml.Marshal(fixed)
		if err != nil {
			return &diagnostic{Code: "unsafe_runtime"}
		}
		output.fixed = sha256.Sum256(settings)
	}
	var parsed *config.Config
	var err error
	if live != nil {
		if output.country != live.country {
			return &diagnostic{Code: "restart_required"}
		}
		if live.restartOnly || output.restartOnly || live.fixed != output.fixed {
			return &diagnostic{Code: "restart_required"}
		}
		parsed, failure = parseReplacement(data, live)
		if failure != nil {
			return failure
		}
	} else {
		if countryNeeds(root) {
			if prepareCountry(os.Getenv("WAYLINE_COUNTRY_SHA256")) != nil {
				return &diagnostic{Code: "invalid_country"}
			}
		}
		parsed, err = parseOffline(data)
	}
	if err != nil {
		if match := location.FindStringSubmatch(err.Error()); match != nil {
			index, _ := strconv.Atoi(match[2])
			if match[1] == "rules" {
				return &diagnostic{Code: "invalid_rule", Section: "rules", Index: &index}
			}
			return &diagnostic{Code: "invalid_proxy", Section: "proxies", Index: &index}
		}
		return &diagnostic{Code: "invalid_configuration"}
	}
	if output != nil && len(field(root, "authentication").Content) != len(parsed.Users) {
		return &diagnostic{Code: "invalid_authentication"}
	}
	// A missing selector pin would otherwise silently use the first member.
	// Selector.Now reads GetProxies(false), without touching health checks.
	for i, group := range field(root, "proxy-groups").Content {
		switch field(group, "empty-fallback").Value {
		case "", "COMPATIBLE", "GLOBAL", "PASS", "PASS-RULE":
			return &diagnostic{Code: "unsafe_fallback", Section: "proxy-groups", Index: &i}
		}
		if target := field(group, "default-selected").Value; target != "" {
			proxy := parsed.Proxies[field(group, "name").Value]
			selector, ok := proxy.Adapter().(*outboundgroup.Selector)
			if !ok || selector.Now() != target {
				return &diagnostic{Code: "invalid_selection", Section: "proxy-groups", Index: &i}
			}
		}
	}
	if !safeTail(parsed.Rules) {
		return &diagnostic{Code: "invalid_fallback", Section: "rules"}
	}
	// Some inline provider parsers warn and skip invalid rows.
	for i := 0; i < len(root.Content); i += 2 {
		key, providers := root.Content[i].Value, root.Content[i+1]
		if key != "rule-providers" && key != "proxy-providers" {
			continue
		}
		for j := 0; j < len(providers.Content); j += 2 {
			name, provider := providers.Content[j].Value, providers.Content[j+1]
			count := len(field(provider, "payload").Content)
			if key == "rule-providers" && parsed.RuleProviders[name].Count() != count ||
				key == "proxy-providers" && len(parsed.Providers[name].Proxies()) != count {
				return &diagnostic{Code: "provider_content", Section: key}
			}
		}
	}
	if output != nil {
		output.processRules = needsProcess(root)
		if output.processRules && (parsed.General.FindProcessMode == process.FindProcessOff || !canIdentifyPeer()) {
			return &diagnostic{Code: "process_lookup_failed"}
		}
		output.Config = parsed
	}
	return nil
}

// Verify the parsed Wayline tail without invoking Match or selecting a live
// proxy. A bare proxy MATCH can fall through to implicit DIRECT for UDP.
func safeTail(rules []C.Rule) bool {
	last := len(rules) - 1
	if last < 0 || rules[last].RuleType() != C.MATCH {
		return false
	}
	for _, rule := range rules[:last] {
		if rule.RuleType() == C.MATCH {
			return false
		}
	}
	exit := rules[last].Adapter()
	switch exit {
	case "DIRECT", "REJECT", "REJECT-DROP":
		return true
	case "", "PASS", "PASS-RULE", "COMPATIBLE", "GLOBAL":
		return false
	}
	udp := func(rule C.Rule, target string) bool {
		return rule.RuleType() == C.Network && strings.EqualFold(rule.Payload(), "udp") && rule.Adapter() == target
	}
	return last >= 2 && udp(rules[last-2], exit) && udp(rules[last-1], "REJECT")
}

// Never echo an unrecognized key, it could contain arbitrary source text.
func safeSection(key string) string {
	switch key {
	case "rules", "sub-rules", "proxies", "proxy-groups", "proxy-providers", "rule-providers", "sniffer", "tun", "profile", "mode":
		return key
	}
	return ""
}

func safeTree(n *yaml.Node, depth int) bool {
	if depth > 64 || n.Anchor != "" || n.Kind == yaml.AliasNode || n.Style&yaml.TaggedStyle != 0 {
		return false
	}
	if n.Kind == yaml.ScalarNode {
		switch n.ShortTag() {
		case "!!str", "!!int", "!!bool", "!!float", "!!null":
			return true
		default:
			return false
		}
	}
	seen := make(map[string]bool)
	for i, item := range n.Content {
		if n.Kind == yaml.MappingNode && i%2 == 0 {
			if item.ShortTag() != "!!str" || seen[item.Value] {
				return false
			}
			seen[item.Value] = true
		}
		if !safeTree(item, depth+1) {
			return false
		}
	}
	return true
}

func field(n *yaml.Node, key string) *yaml.Node {
	if n.Kind == yaml.MappingNode {
		for i := 0; i < len(n.Content); i += 2 {
			if n.Content[i].Value == key {
				return n.Content[i+1]
			}
		}
	}
	return &yaml.Node{}
}

func keys(n *yaml.Node, list string) bool {
	if n.Kind != yaml.MappingNode {
		return false
	}
	for i := 0; i < len(n.Content); i += 2 {
		key := n.Content[i].Value
		if key == "" || strings.ContainsAny(key, " \r\n\t") || !strings.Contains(" "+list+" ", " "+key+" ") {
			return false
		}
	}
	return true
}

func noGeodata(n *yaml.Node) bool {
	if geo.MatchString(n.Value) {
		return false
	}
	for _, item := range n.Content {
		if !noGeodata(item) {
			return false
		}
	}
	return true
}

func allowed(key string, n *yaml.Node) bool {
	switch key {
	case "mode":
		return n.Value == "rule"
	case "mixed-port", "port", "socks-port", "allow-lan", "bind-address", "authentication", "ipv6", "tcp-concurrent", "unified-delay", "find-process-mode", "interface-name", "disable-keep-alive", "keep-alive-idle", "keep-alive-interval", "log-level":
		return true
	case "profile":
		return keys(n, "store-selected store-fake-ip")
	case "tun":
		hijack := field(n, "dns-hijack")
		return keys(n, "enable stack device mtu auto-route auto-detect-interface strict-route route-address route-exclude-address dns-hijack inet6-address") &&
			(field(n, "enable").Value == "false" && hijack.Kind == 0 || hijack.Kind == yaml.SequenceNode && len(hijack.Content) == 0)
	case "sniffer":
		return keys(n, "enable override-destination force-domain skip-domain sniff") && noGeodata(n)
	case "rules":
		_, valid := countryRules(n)
		return valid
	case "sub-rules":
		if n.Kind != yaml.MappingNode {
			return false
		}
		for i := 1; i < len(n.Content); i += 2 {
			if _, valid := countryRules(n.Content[i]); !valid {
				return false
			}
		}
		return true
	case "proxies":
		return safeProxies(n)
	case "proxy-groups":
		if n.Kind != yaml.SequenceNode {
			return false
		}
		for _, group := range n.Content {
			if !groupURLAllowed(field(group, "type").Value, field(group, "url").Value, field(group, "interval").Value) {
				return false
			}
			if !keys(group, "name type proxies use url interval timeout max-failed-times empty-fallback lazy disable-udp expected-status hidden tolerance strategy hash-key default-selected") {
				return false
			}
		}
		return true
	case "rule-providers", "proxy-providers":
		if n.Kind != yaml.MappingNode {
			return false
		}
		for i := 1; i < len(n.Content); i += 2 {
			provider := n.Content[i]
			payload := field(provider, "payload")
			if field(provider, "type").Value != "inline" || payload.Kind != yaml.SequenceNode || len(payload.Content) == 0 {
				return false
			}
			if key == "rule-providers" {
				if _, valid := countryRules(payload); !keys(provider, "type behavior payload") || !valid {
					return false
				}
			} else if !keys(provider, "type payload health-check") || !safeHealth(field(provider, "health-check")) || !safeProxies(payload) {
				return false
			}
		}
		return true
	}
	return false
}

func safeHealth(h *yaml.Node) bool {
	if h.Kind == 0 {
		return true
	}
	return keys(h, "enable url interval timeout lazy expected-status") &&
		groupURLAllowed("provider", field(h, "url").Value, field(h, "interval").Value)
}

func safeProxies(n *yaml.Node) bool {
	if n.Kind != yaml.SequenceNode {
		return false
	}
	for _, proxy := range n.Content {
		// Keep adapters that can create persistent state, change DNS/routing
		// or re-enter the rule engine outside the local proxy process.
		switch strings.ToLower(field(proxy, "type").Value) {
		case "tailscale", "zerotier", "easytier", "openvpn", "dns", "rematch":
			return false
		}
		if proxy.Kind != yaml.MappingNode || !safeOptions(proxy, true) {
			return false
		}
	}
	return true
}

// Protocol and transport validation belongs to adapter.ParseProxy. File-backed
// credentials and indirect references are forbidden even inside nested options.
func safeOptions(n *yaml.Node, root bool) bool {
	for i, item := range n.Content {
		if n.Kind == yaml.MappingNode && i%2 == 0 {
			key := strings.ReplaceAll(strings.ToLower(item.Value), "_", "-")
			switch key {
			case "private-key":
				// WireGuard decodes an inline value. SSH and TLS also accept filenames.
				if !root || field(n, "type").Value != "wireguard" {
					return false
				}
			case "privatekey", "certificate", "ca", "ca-file", "key-file",
				"client-key", "client-cert", "remote-dns-resolve", "dns", "routing-mark":
				return false
			case "path":
				if root {
					return false
				}
			case "name", "type", "dialer-proxy":
				if root && key != item.Value || key == "dialer-proxy" && !root {
					return false
				}
			}
			if strings.HasSuffix(key, "-path") {
				return false
			}
		} else if !safeOptions(item, false) {
			return false
		}
	}
	return true
}

func hasDialer(n *yaml.Node) bool {
	if field(n, "dialer-proxy").Value != "" {
		return true
	}
	for _, child := range n.Content {
		if hasDialer(child) {
			return true
		}
	}
	return false
}
