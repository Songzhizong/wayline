package main

import (
	"bytes"
	"crypto/sha256"
	"io"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/component/process"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/rules/common"
	RP "github.com/metacubex/mihomo/rules/provider"
	"github.com/metacubex/tls"
	"go.yaml.in/yaml/v3"
)

// A candidate in rule text still needs a type check before loading a database.
var geo = regexp.MustCompile("(?i)(^|[(,])[[:space:]]*(SRC-)?(GEOIP|GEOSITE|IP-ASN)[[:space:]]*[:,]")

func check(data []byte) *diagnostic { return checkedConfig(data, nil, nil) }

// Both commands validate the exact graph returned by the upstream parser.
// The caller must still enforce the stricter local-only runtime boundary.
func checkedConfig(data []byte, output, live *runtimePlan) (failure *diagnostic) {
	return checkedConfigWithLogs(data, output, live, nil)
}

func checkedConfigWithLogs(data []byte, output, live *runtimePlan, events *eventLog) (failure *diagnostic) {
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
	raw, err := config.UnmarshalRawConfig(data)
	if err != nil {
		return parserFailure(root, err)
	}
	var needs ruleResources
	for i := 0; i < len(root.Content); i += 2 {
		key, value := root.Content[i].Value, root.Content[i+1]
		if key == "proxies" && value.Kind == yaml.SequenceNode {
			if index := invalidProxyResource(raw.Proxy); index != nil {
				return &diagnostic{Code: "offline_unsupported", Section: key, Index: index}
			}
			continue
		}
		if !allowed(key, value, raw, &needs) {
			return &diagnostic{Code: "offline_unsupported", Section: safeSection(key)}
		}
	}
	if !safeManifests(root) {
		return &diagnostic{Code: "offline_unsupported", Section: "proxy-groups"}
	}
	if field(root, "mode").Value != "rule" || len(field(root, "rules").Content) == 0 {
		return &diagnostic{Code: "invalid_configuration"}
	}
	if output != nil {
		output.country = needs.country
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
			case "rules", "wayline-other-traffic":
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
	if events != nil {
		events.protect(root)
	}
	var parsed *config.Config
	if failure := prepareProviders(root, raw, output, events); failure != nil {
		return failure
	}
	start := 0
	if entry := field(root, "wayline-other-traffic"); entry.Kind != 0 {
		start, err = strconv.Atoi(entry.Value)
		if err != nil || !installOtherTraffic(raw, start) {
			return &diagnostic{Code: "invalid_configuration"}
		}
	}
	if live != nil {
		if output.country != live.country {
			return &diagnostic{Code: "restart_required"}
		}
		if live.restartOnly || output.restartOnly || live.fixed != output.fixed {
			return &diagnostic{Code: "restart_required"}
		}
		parsed, failure = parseReplacement(raw, live)
		if failure != nil {
			return failure
		}
	} else {
		if needs.country {
			if prepareCountry(os.Getenv("WAYLINE_COUNTRY_SHA256")) != nil {
				return &diagnostic{Code: "invalid_country"}
			}
		}
		parsed, err = parseOfflineRaw(raw)
	}
	if err != nil {
		return parserFailure(root, err)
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
		proxy := parsed.Proxies[field(group, "name").Value]
		if nativeGroup(group) {
			if proxy == nil || !bindTitles(group, proxy) {
				return &diagnostic{Code: "group_content", Section: "proxy-groups", Index: &i}
			}
			continue
		}
		if !matchesGroup(group, proxy, parsed) {
			return &diagnostic{Code: "group_content", Section: "proxy-groups", Index: &i}
		}
		if target := field(group, "default-selected").Value; target != "" {
			selector, ok := proxy.Adapter().(*outboundgroup.Selector)
			if !ok || selector.Now() != target {
				return &diagnostic{Code: "invalid_selection", Section: "proxy-groups", Index: &i}
			}
		}
	}
	if !safeTail(parsed.Rules, start) {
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
			if key == "rule-providers" {
				if p := parsed.RuleProviders[name]; p == nil || field(provider, "type").Value == "inline" && p.Count() != count {
					return droppedRule(providers, name, provider, p != nil)
				}
			} else if nativePool.MatchString(name) {
				if parsed.Providers[name] == nil {
					return &diagnostic{Code: "provider_content", Section: key}
				}
			} else if parsed.Providers[name] == nil || !matchesPool(field(provider, "payload").Content, parsed.Providers[name].Proxies()) {
				return &diagnostic{Code: "provider_content", Section: key}
			}
		}
	}
	if output != nil {
		required := slices.ContainsFunc(parsed.Rules, needsProcess)
		for _, rows := range parsed.SubRules {
			required = required || slices.ContainsFunc(rows, needsProcess)
		}
		externalClassical := false
		for name, p := range parsed.RuleProviders {
			if p.Behavior() == P.Classical {
				_, external := output.ruleSources[name]
				externalClassical = externalClassical || external
				if RP.WaylineValidateRules(p.Strategy(), requireNoProcess) != nil {
					required = true
					break
				}
			}
		}
		// External rows can introduce a dependency at Initial or on update.
		output.processRules = (required || externalClassical) && parsed.General.FindProcessMode != process.FindProcessOff && canIdentifyPeer()
		if required && !output.processRules {
			return &diagnostic{Code: "process_lookup_failed"}
		}
		output.Config = parsed
		if start > 0 {
			if parsed.SubRules == nil {
				parsed.SubRules = make(map[string][]C.Rule)
			}
			parsed.SubRules["wl_other"] = parsed.Rules[start:]
		}
	}
	return nil
}

// Pure inline groups use a finite manifest. Check those terms before
// regexp2 compiles them (including
// health-task alternations) and compare actual membership independently.
var runtimeLiteral = regexp.MustCompile("^\\^(wl_[ngpc]_[0-9a-f]{32}|DIRECT|REJECT|REJECT-DROP)\\$$")

func manifest(n *yaml.Node) ([]string, bool) {
	if n.Kind == 0 {
		return nil, true
	}
	if n.Kind != yaml.ScalarNode || n.ShortTag() != "!!str" {
		return nil, false
	}
	if n.Value == "^$" {
		return []string{}, true
	}
	var names []string
	for segment := range strings.SplitSeq(n.Value, "\x60") {
		for literal := range strings.SplitSeq(segment, "|") {
			if !runtimeLiteral.MatchString(literal) {
				return nil, false
			}
			names = append(names, literal[1:len(literal)-1])
		}
	}
	return names, true
}

// GroupBase matches every candidate against every generated segment.
// Bound total work before native parsing, even for non-Swift inputs.
func safeManifests(root *yaml.Node) bool {
	sizes := map[string]int{}
	providers := field(root, "proxy-providers").Content
	for i := 1; i < len(providers); i += 2 {
		sizes[providers[i-1].Value] = len(field(providers[i], "payload").Content)
	}
	budget := 1 << 25
	for _, group := range field(root, "proxy-groups").Content {
		if nativeGroup(group) {
			continue
		}
		terms := 0
		for _, key := range []string{"filter", "exclude-filter"} {
			node := field(group, key)
			if node.Kind == 0 {
				continue
			}
			// Compatible providers also own health checks for members
			// excluded from selection. They never need an include filter.
			explicitOnly := key == "exclude-filter" && len(field(group, "proxies").Content) > 0
			if (!explicitOnly && field(group, "use").Kind != yaml.SequenceNode) || len(node.Value) > 4096*64 {
				return false
			}
			names, ok := manifest(node)
			if !ok {
				return false
			}
			terms += len(names)
		}
		if terms == 0 {
			continue
		}
		count := len(field(group, "proxies").Content)
		for _, ref := range field(group, "use").Content {
			count += sizes[ref.Value]
		}
		if terms > 2*count || terms*count > budget {
			return false
		}
		budget -= terms * count
	}
	return true
}

func matchesGroup(row *yaml.Node, proxy C.Proxy, parsed *config.Config) bool {
	if proxy == nil {
		return false
	}
	group, ok := proxy.Adapter().(outboundgroup.ProxyGroup)
	if !ok {
		return false
	}
	excluded, _ := manifest(field(row, "exclude-filter"))
	omitted := make(map[string]bool, len(excluded))
	for _, name := range excluded {
		if omitted[name] {
			return false
		}
		omitted[name] = true
	}
	var expected, pool []string
	seen := map[string]bool{}
	use := field(row, "use")
	multi := strings.Contains(field(row, "filter").Value, "\x60")
	// The compatible provider and at least one inline provider trigger
	// GroupBase's global name deduplication only with multiple segments.
	global := multi && len(use.Content) > 0
	for _, item := range field(row, "proxies").Content {
		if seen[item.Value] {
			if !strings.HasPrefix(item.Value, "wl_n_") || !runtimeLiteral.MatchString("^"+item.Value+"$") {
				return false
			}
		}
		seen[item.Value] = true
		expected = append(expected, item.Value)
	}
	for _, ref := range use.Content {
		provider := parsed.Providers[ref.Value]
		if provider == nil {
			return false
		}
		for _, item := range provider.Proxies() {
			if seen[item.Name()] {
				return false
			}
			seen[item.Name()] = true
			pool = append(pool, item.Name())
		}
	}
	included, _ := manifest(field(row, "filter"))
	// A single segment never filters the compatible provider. Older
	// compilers also listed its full prefix for repeated slots.
	if multi || len(included) > 0 && len(expected) > 0 && included[0] == expected[0] {
		if len(included) < len(expected) || !slices.Equal(expected, included[:len(expected)]) {
			return false
		}
		included = included[len(expected):]
	}
	if included != nil {
		pool = included
	}
	visible := expected[:0]
	for _, name := range expected {
		if !global || seen[name] {
			visible = append(visible, name)
		}
		delete(seen, name)
	}
	expected = visible
	for _, name := range pool {
		if !seen[name] {
			return false
		}
		delete(seen, name)
		expected = append(expected, name)
	}
	if len(excluded) != 0 {
		// Apply exclusions after combining compatible and inline providers.
		// Each literal must identify a member of this exact group.
		clear(seen)
		expected = slices.DeleteFunc(expected, func(name string) bool {
			if !omitted[name] {
				return false
			}
			seen[name] = true
			return true
		})
		if len(seen) != len(excluded) {
			return false
		}
	}
	if len(expected) == 0 && (included != nil || excluded != nil) {
		expected = append(expected, field(row, "empty-fallback").Value)
	}
	members := group.Proxies()
	if len(expected) == 0 || len(members) != len(expected) {
		return false
	}
	for i, member := range members {
		if member.Name() != expected[i] {
			return false
		}
	}
	return true
}

func matchesPool(rows []*yaml.Node, members []C.Proxy) bool {
	if len(rows) != len(members) {
		return false
	}
	for i, member := range members {
		if memberID(member) != field(rows[i], "name").Value ||
			member.ProxyInfo().DialerProxy != field(rows[i], "dialer-proxy").Value {
			return false
		}
	}
	return true
}

// Verify the parsed Wayline tail without invoking Match or selecting a live
// proxy. A bare proxy MATCH can fall through to implicit DIRECT for UDP.
// Both entry points share the same terminal rules. Check earlier MATCHes only once.
func safeTail(rules []C.Rule, start int) bool {
	last := len(rules) - 1
	if start < 0 || last < start || rules[last].RuleType() != C.MATCH {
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
	return last-start >= 2 && udp(rules[last-2], exit) && udp(rules[last-1], "REJECT")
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

const adapterOverrides = "tfo mptcp udp udp-over-tcp up down skip-cert-verify name-cert-verify ip-version interface-name routing-mark"

func allowed(key string, n *yaml.Node, raw *config.RawConfig, needs *ruleResources) bool {
	checkRules := func(rows *yaml.Node) bool {
		if rows.Kind != yaml.SequenceNode {
			return false
		}
		for _, row := range rows.Content {
			if row.Kind != yaml.ScalarNode {
				return false
			}
			if geo.MatchString(row.Value) {
				needs.inspect(row.Value, key != "rule-providers")
			}
		}
		return !needs.otherDatabase
	}
	switch key {
	case "wayline-other-traffic":
		return n.Kind == yaml.ScalarNode && n.ShortTag() == "!!int"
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
		return keys(n, "enable override-destination force-domain skip-domain skip-src-address sniff") && noGeodata(n)
	case "rules":
		return checkRules(n)
	case "sub-rules":
		if n.Kind != yaml.MappingNode {
			return false
		}
		for i := 1; i < len(n.Content); i += 2 {
			if !checkRules(n.Content[i]) {
				return false
			}
		}
		return true
	case "proxy-groups":
		if n.Kind != yaml.SequenceNode {
			return false
		}
		for _, group := range n.Content {
			if !keys(group, "name type proxies use wayline-titles wayline-selected wayline-require-proxy filter exclude-filter exclude-type url interval timeout max-failed-times empty-fallback lazy disable-udp expected-status hidden tolerance strategy hash-key default-selected") {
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
			name := n.Content[i-1].Value
			if key == "proxy-providers" && field(provider, "type").Value == "inline" {
				// Swift already selected these rows. External fallback payloads
				// go through the native member callback instead.
				rows, _ := raw.ProxyProvider[name]["payload"].([]any)
				for _, value := range rows {
					row, _ := value.(map[string]any)
					if !proxyResources(row) {
						return false
					}
				}
			}
			if key == "proxy-providers" && nativePool.MatchString(name) {
				if !keys(provider, "type url path wayline-directory proxy wayline-refresh wayline-node-policy wayline-fingerprint wayline-payload-dialers header size-limit interval filter exclude-filter exclude-type health-check override dialer-proxy payload") ||
					!safeHealth(field(provider, "health-check")) {
					return false
				}
				if over := field(provider, "override"); over.Kind != 0 && !keys(over, adapterOverrides+" dialer-proxy additional-prefix additional-suffix proxy-name") {
					return false
				}
				continue
			}
			if key == "rule-providers" && field(provider, "type").Value != "inline" {
				if !keys(provider, "type behavior format url path wayline-directory proxy header size-limit interval payload") ||
					field(provider, "wayline-directory").Kind == 0 || payload.Kind != 0 && payload.Kind != yaml.SequenceNode {
					return false
				}
				if field(provider, "behavior").Value == "classical" {
					for _, row := range payload.Content {
						if row.Kind != yaml.ScalarNode {
							return false
						}
						needs.inspect(row.Value, false)
					}
					if needs.otherDatabase {
						return false
					}
					needs.country = needs.country || os.Getenv("WAYLINE_COUNTRY_SHA256") != ""
				}
				continue
			}
			if field(provider, "type").Value != "inline" || payload.Kind != yaml.SequenceNode || len(payload.Content) == 0 {
				return false
			}
			if key == "rule-providers" {
				if !keys(provider, "type behavior payload") || !checkRules(payload) {
					return false
				}
			} else if !keys(provider, "type payload health-check override") || !safeHealth(field(provider, "health-check")) {
				return false
			} else if over := field(provider, "override"); over.Kind != 0 && !keys(over, adapterOverrides) {
				return false
			}
		}
		return true
	}
	return false
}

func safeHealth(h *yaml.Node) bool {
	return h.Kind == 0 || keys(h, "enable url interval timeout lazy expected-status")
}

func invalidProxyResource(rows []map[string]any) *int {
	for i, row := range rows {
		if !proxyResources(row) {
			return &i
		}
	}
	return nil
}

// Only inspect adapter options that can open files or refer to compiler-owned resources.
func proxyResources(proxy map[string]any) bool {
	if proxy == nil {
		return false
	}
	for name := range proxy {
		normalized := strings.ToLower(strings.ReplaceAll(name, "_", "-"))
		// The adapter always prefers an exact key, including an empty
		// dialer written by the provider override.
		if _, exact := proxy["dialer-proxy"]; normalized == "dialer-proxy" && exact {
			continue
		}
		switch normalized {
		case "name", "type", "dialer-proxy", "wayline-node-dns":
			if name != normalized {
				return false
			}
		}
	}
	switch proxy["type"] {
	case "zerotier", "easytier": // Both create a state directory even without state-dir.
		return false
	case "rematch": // Only installOtherTraffic can target the compiled rule tail.
		return false
	case "ssh":
		key := proxyOption(proxy, "private-key")
		if key == nil || key == "" {
			return true
		}
		text, _ := key.(string)
		hosts, _ := proxy["host-key"].([]any)
		return strings.Contains(text, "PRIVATE KEY") && len(hosts) != 0
	case "ss":
		return inlineTLS(proxyOption(proxy, "plugin-opts"))
	case "snell":
		return inlineTLS(proxyOption(proxy, "obfs-opts"))
	case "vless":
		return inlineTLS(proxy) && inlineTLS(proxyOption(proxyOption(proxy, "xhttp-opts"), "download-settings"))
	case "hysteria2":
		return inlineTLS(proxy) && inlineTLS(proxyOption(proxy, "realm-opts"))
	case "http", "socks5", "vmess", "trojan", "hysteria", "tuic", "anytls", "gost-relay", "trusttunnel":
		return inlineTLS(proxy)
	}
	return true
}

// Match the adapter decoder's exact lookup followed by case and underscore folding.
func proxyOption(n any, key string) any {
	if n == errProvider {
		return errProvider
	}
	options, _ := n.(map[string]any)
	// YAML uses an interface-keyed map if even one nested key is numeric.
	// The adapter decoder still reads the string options in that map.
	if mixed, ok := n.(map[any]any); ok {
		options = make(map[string]any, len(mixed))
		for k, value := range mixed {
			if name, ok := k.(string); ok {
				options[name] = value
			}
		}
	}
	if value, ok := options[key]; ok {
		return value
	}
	var value any
	found := false
	for name, candidate := range options {
		if strings.EqualFold(strings.ReplaceAll(name, "_", "-"), key) {
			if found {
				return errProvider // Ambiguous aliases.
			}
			value, found = candidate, true
		}
	}
	return value
}

// v1.19.36 ca.NewTLSKeyPairLoader tries file paths if inline parsing fails.
func inlineTLS(n any) bool {
	cert, key := proxyOption(n, "certificate"), proxyOption(n, "private-key")
	if (cert == nil || cert == "") && (key == nil || key == "") {
		return true
	}
	public, _ := cert.(string)
	private, _ := key.(string)
	_, err := tls.X509KeyPair([]byte(public), []byte(private))
	return err == nil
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

// Only the compiler's indexed personal targets may jump into the existing
// tail. Source-provided rematch adapters remain forbidden by proxyResources.
func installOtherTraffic(raw *config.RawConfig, start int) bool {
	if start <= 0 || start >= len(raw.Rule) {
		return false
	}
	if _, exists := raw.SubRules["wl_other"]; exists {
		return false
	}
	found := false
	for i, line := range raw.Rule {
		_, _, target, _ := common.ParseRulePayload(line, true)
		if !strings.HasPrefix(target, "wl_follow_") {
			continue
		}
		if i >= start || target != "wl_follow_"+strconv.Itoa(i) {
			return false
		}
		raw.Proxy = append(raw.Proxy, map[string]any{
			"name": target, "type": "rematch", "target-sub-rule": "wl_other", "target-rematch-name": target,
		})
		found = true
	}
	return found
}
