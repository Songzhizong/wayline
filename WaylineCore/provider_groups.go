package main

import (
	"crypto/sha256"
	"fmt"
	"maps"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/http"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/component/resource"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	RP "github.com/metacubex/mihomo/rules/provider"
	"go.yaml.in/yaml/v3"
)

func nativeGroup(n *yaml.Node) bool {
	return slices.ContainsFunc(field(n, "use").Content, func(r *yaml.Node) bool { return nativePool.MatchString(r.Value) })
}

func prepareProviders(root *yaml.Node, raw *config.RawConfig, plan *runtimePlan, events *eventLog) *diagnostic {
	pools := field(root, "proxy-providers")
	preview := plan != nil && plan.preview
	for name, opts := range raw.ProxyProvider {
		if preview {
			delete(opts, "health-check")
		}
		if !nativePool.MatchString(name) || opts["type"] == "inline" {
			continue
		}
		vehicle, e := externalVehicle(field(pools, name), opts, false)
		if e != nil {
			return &diagnostic{Code: "invalid_provider", Section: "proxy-providers"}
		}
		// The parser may only resolve a compiler-owned workspace file.
		opts["path"] = name
		if preview {
			opts["interval"] = 0
		}
		vehicle.events = events
		if events != nil && !preview && plan != nil {
			vehicle.alias = events.alias("P")
		}
		if plan != nil {
			if plan.external == nil {
				plan.external = make(map[string]*scopedVehicle)
			}
			plan.external[name] = vehicle
		}
	}
	sets := field(root, "rule-providers")
	for name, opts := range raw.RuleProvider {
		if opts["type"] == "inline" {
			continue
		}
		v, err := externalVehicle(field(sets, name), opts, true)
		if err != nil {
			return &diagnostic{Code: "provider_content", Section: "rule-providers", Group: ruleGroup(sets, name)}
		}
		v.events = events
		opts["path"] = fmt.Sprintf("rule-%x", sha256.Sum256([]byte(name)))
		if plan != nil && !preview {
			if plan.ruleSources == nil {
				plan.ruleSources = make(map[string]*scopedVehicle)
			}
			plan.ruleSources[name] = v
		}
	}
	for i, group := range raw.ProxyGroup {
		if preview {
			delete(group, "url")
			delete(group, "interval")
		}
		delete(group, "wayline-titles")
		if name, ok := group["default-selected"].(string); plan != nil && ok {
			if plan.defaults == nil {
				plan.defaults = make(map[string]string)
			}
			plan.defaults[group["name"].(string)] = name
		}
		if plan != nil && field(field(root, "proxy-groups").Content[i], "wayline-require-proxy").Value == "true" {
			plan.requiredExits = append(plan.requiredExits, group["name"].(string))
		}
		delete(group, "wayline-require-proxy")
		if choice, ok := group["wayline-selected"].(string); ok {
			if plan != nil {
				if plan.choices == nil {
					plan.choices = map[string]string{}
				}
				plan.choices[group["name"].(string)] = choice
			}
			delete(group, "wayline-selected")
		}
	}
	return nil
}

func (cfg *runtimePlan) startProviders() string {
	// A download may itself use a selector. Bind before the first dial,
	// then check required paths once the native providers have initialized.
	if code := cfg.bindChoices(); code != "" {
		return code
	}
	// Native validators are indexed by URL alone. Decide ownership before
	// staging any validators or starting concurrent downloads.
	readers := make(map[string]int)
	for _, v := range cfg.external {
		readers[v.cache.etagURL]++
	}
	for _, v := range cfg.ruleSources {
		readers[v.cache.etagURL]++
	}
	for _, v := range cfg.ruleSources {
		if readers[v.cache.etagURL] > 1 {
			v.cache.etagURL = ""
		}
	}
	for name, v := range cfg.external {
		if readers[v.cache.etagURL] > 1 {
			v.cache.etagURL = ""
		}
		pool := cfg.Providers[name].(*provider.ProxySetProvider)
		v.attach(pool)
		if !cfg.preview {
			pool.WaylinePublish(func(items []C.Proxy, install func([]C.Proxy)) {
				cfg.choiceMu.Lock()
				defer cfg.choiceMu.Unlock()
				before := pool.Proxies()
				install(items)
				// Initial reads the staged HTTP cache without Vehicle.Read.
				// A fallback, cache hit or failed/unchanged update cannot delete a pin.
				if v.firstRead.Load() && !v.filtered {
					cfg.retireChoices(pool, before, items)
				}
			})
		}
	}
	// Only a legacy pin needs the other local members of its selector.
	// Each source announces all its local results before waiting for any
	// peer, so even overlapping selectors cannot wait on each other.
	local := make(map[string][]*sync.WaitGroup)
	for name, choice := range cfg.choices {
		if cfg.preview || !providerChoice.MatchString(choice) || strings.Contains(choice, ".") {
			continue
		}
		group := new(sync.WaitGroup)
		for _, p := range cfg.Proxies[name].Adapter().(*outboundgroup.Selector).Providers() {
			if cfg.external[p.Name()] != nil {
				group.Add(1)
				local[p.Name()] = append(local[p.Name()], group)
			}
		}
	}
	var wg sync.WaitGroup
	for name, p := range cfg.Providers {
		v := cfg.external[name]
		if cfg.preview && v == nil {
			continue
		}
		wg.Go(func() {
			ready := func() {
				for _, group := range local[name] {
					group.Done()
				}
			}
			if v == nil || v.source != "" {
				if cfg.preview {
					_ = p.Update() // No file watcher in a one-shot preview.
				} else {
					_ = p.Initial()
				}
				ready()
				return
			}
			pool := p.(*provider.ProxySetProvider)
			pool.WaylineRefreshCache = func(cache os.FileInfo) bool {
				ready()
				if cache == nil {
					v.observeProvider("cache_unusable")
					return false // Initial already fetches a missing or invalid cache.
				}
				v.observeProvider("cache_hit")
				if cache.ModTime().Before(v.refresh) {
					return true
				}
				if cfg.preview {
					return v.interval > 0 && time.Since(cache.ModTime()) > v.interval
				}
				for _, group := range local[name] {
					group.Wait()
				}
				return cfg.missingCachedChoice(pool)
			}
			if cfg.preview {
				// A one-shot read must not close connections belonging to an
				// installed pool with the same name (ProxySetProvider.Initial).
				_, _ = pool.Fetcher.Initial()
			} else {
				_ = pool.Initial()
			}
			_ = os.Remove(v.Path()) // Private staged copy only.
		})
	}
	wg.Wait()
	if code := cfg.verifyChoices(); code != "" {
		return code
	}
	return cfg.startRuleProviders()
}

// Only fixed reasons and sorted definition ordinals cross the controller.
// Initial can start an expired cache refresh before it returns. Record each
// publication at the swap, not by sampling the strategy after Initial.
type ruleIssue string

func (e ruleIssue) Error() string { return string(e) }

type ruleObservation struct {
	events *eventLog
	index  int
	status atomic.Int32
	loaded atomic.Bool
}

func (o *ruleObservation) record(code string, detail any) {
	if o.events != nil {
		o.events.append(0, code, fmt.Sprintf("%d:%v", o.index, detail))
	}
}

func (o *ruleObservation) failure(reason ruleIssue) error {
	if o == nil {
		return errProvider
	}
	if o.loaded.Load() {
		o.record("rule_failed", reason)
	}
	return reason
}

// The executor only logs Initial errors. Observe them before opening listeners.
// A valid native fallback is already installed before Initial is called.
func (cfg *runtimePlan) startRuleProviders() string {
	if len(cfg.ruleSources) == 0 {
		return ""
	}
	names := slices.Sorted(maps.Keys(cfg.RuleProviders))
	failures := make([]string, len(names))
	var wg sync.WaitGroup
	for i, name := range names {
		v := cfg.ruleSources[name]
		if v == nil {
			continue
		}
		p := cfg.RuleProviders[name].(*RP.RuleSetProvider)
		fallback := p.Count() > 0
		obs := &ruleObservation{events: v.events, index: i}
		v.rule = obs
		if h, ok := p.Vehicle().(*resource.HTTPVehicle); ok {
			h.SetInRead(func(r *http.Response) {
				if r.StatusCode >= 300 {
					obs.status.Store(int32(r.StatusCode))
				}
			})
		}
		p.WaylinePublished = func(count int) {
			code := "rule_file"
			if v.source == "" {
				code = "rule_cache"
				if v.firstRead.Load() {
					code = "rule_http"
				}
			}
			obs.record(code, count)
			obs.loaded.Store(true)
		}
		bindVehicle(v, p.Fetcher)
		wg.Go(func() {
			err := p.Initial()
			if v.source == "" {
				_ = os.Remove(v.Path())
			}
			if err == nil {
				return
			}
			reason, ok := err.(ruleIssue)
			if !ok {
				reason = "0"
			}
			if obs.loaded.Load() {
				// File watcher startup can fail after the file was installed.
				obs.record("rule_failed", reason)
			} else if fallback {
				obs.record("rule_fallback", reason)
				obs.loaded.Store(true)
			} else {
				failures[i] = fmt.Sprintf("rule_provider:%d:%s", i, reason)
			}
		})
	}
	wg.Wait()
	for _, code := range failures {
		if code != "" {
			return code
		}
	}
	return ""
}

// The digest remains the identity for older sessions. New choices also
// name the owning pool so a cold file load can prove a deletion.
var providerChoice = regexp.MustCompile(`^wl_pick_[a-f0-9]{64}(\.wl_pd_[a-f0-9]{32})?$`)

func matchesChoice(id, choice string) bool {
	return id == choice || strings.HasPrefix(id, "wl_pick_") && strings.HasPrefix(id, choice+".")
}

func containsChoice(items []C.Proxy, choice string) bool {
	return slices.ContainsFunc(items, func(item C.Proxy) bool { return matchesChoice(memberID(item), choice) })
}

func (cfg *runtimePlan) missingCachedChoice(pool P.ProxyProvider) bool {
	cfg.choiceMu.Lock()
	defer cfg.choiceMu.Unlock()
	for name, choice := range cfg.choices {
		if !providerChoice.MatchString(choice) {
			continue
		}
		_, owner, scoped := strings.Cut(choice, ".")
		if scoped && owner != pool.Name() {
			continue
		}
		providers := cfg.Proxies[name].Adapter().(*outboundgroup.Selector).Providers()
		if slices.Contains(providers, pool) && !slices.ContainsFunc(providers, func(p P.ProxyProvider) bool {
			return (!scoped || p == pool) && containsChoice(p.Proxies(), choice)
		}) {
			return true
		}
	}
	return false
}

func (cfg *runtimePlan) retireChoices(pool P.ProxyProvider, before, items []C.Proxy) {
	for name, choice := range cfg.choices {
		if !providerChoice.MatchString(choice) || !(strings.HasSuffix(choice, "."+pool.Name()) || containsChoice(before, choice)) {
			continue
		}
		s := cfg.Proxies[name].Adapter().(*outboundgroup.Selector)
		if !slices.Contains(s.Providers(), pool) || containsChoice(items, choice) {
			continue
		}
		s.ForceSet(cfg.defaults[name])
		delete(cfg.choices, name)
		if cfg.resets == nil {
			cfg.resets = make(map[string]string)
		}
		cfg.resets[name] = choice
	}
}

func (cfg *runtimePlan) resetSnapshot() map[string]string {
	cfg.choiceMu.Lock()
	defer cfg.choiceMu.Unlock()
	return maps.Clone(cfg.resets)
}

func (cfg *runtimePlan) applyChoices() string {
	if code := cfg.bindChoices(); code != "" {
		return code
	}
	return cfg.verifyChoices()
}

func (cfg *runtimePlan) bindChoices() string {
	for name, choice := range cfg.choices {
		s, ok := cfg.Proxies[name].Adapter().(*outboundgroup.Selector)
		if !ok {
			return "provider_selection"
		}
		resolve := cfg.selection(s, choice)
		if resolve == nil {
			// Keep the selector unbound, including when REJECT is itself
			// a member. A refresh may restore the exact saved identity.
			reject := &unavailableChoice{cfg.Proxies["REJECT"]}
			resolve = func(items []C.Proxy) C.Proxy {
				if choice != "" {
					if restored := cfg.resolveMember(items, choice); restored != nil {
						return restored(items)
					}
				}
				return reject
			}
		}
		s.WaylineSelect(resolve)
	}
	return ""
}

func (cfg *runtimePlan) verifyChoices() string {
	cfg.choiceMu.Lock()
	defer cfg.choiceMu.Unlock()
	if len(cfg.external) == 0 && len(cfg.choices) == 0 && len(cfg.requiredExits) == 0 {
		return ""
	}
	states := cfg.exitStates()
	// Reuse the snapshot already required for exit validation. No additional route selection.
	for name, state := range states {
		group := cfg.Proxies[name].Adapter().(outboundgroup.ProxyGroup)
		id := ""
		for _, pool := range group.Providers() {
			v := cfg.external[pool.Name()]
			if v == nil || v.alias == "" {
				continue
			}
			if id == "" {
				id = v.events.alias("G")
			}
			fallback := "custom"
			if f, ok := group.(interface{ EmptyFallback() C.Proxy }); ok && f.EmptyFallback() != nil {
				switch kind := f.EmptyFallback().Type(); kind {
				case C.Direct, C.Reject, C.RejectDrop, C.Compatible:
					fallback = kind.String()
				}
			}
			v.observeProvider(fmt.Sprintf("members %d group %s %s members %d fallback %s", len(pool.Proxies()), id, group.Type().String(), len(state.Members), fallback))
		}
	}
	return cfg.checkExits(states, "", "")
}

type unavailableChoice struct{ C.Proxy }

// Validate a proposed selection before publishing it. The group graph is
// unchanged, including any required parent pointing at the changed child.
func (cfg *runtimePlan) checkExits(states map[string]groupState, changed, choice string) string {
	// Follow selectors only. Inspecting automatic groups must not pick a
	// new route or advance a load balancer. A failed sibling is harmless
	// when the actual route is still usable.
	check := func(name string, required bool) string {
		affected := changed == ""
		// Each hop is a configured proxy or group. Provider members jump
		// directly to their dialer, so a longer path must repeat a hop.
		for hops := 0; hops <= len(cfg.Proxies); hops++ {
			g, ok := states[name]
			if !ok {
				if p := cfg.Proxies[name]; p != nil && p.ProxyInfo().DialerProxy != "" {
					name = p.ProxyInfo().DialerProxy
					required = false
					continue
				}
				return ""
			}
			manual := cfg.Proxies[name].Type() == C.Selector
			if name == changed {
				g.Current = choice
				g.dialer = ""
				for _, m := range g.Members {
					if m.ID == choice {
						g.dialer = m.dialer
						break
					}
				}
				affected = true
			}
			if affected && manual && g.Current == "" {
				if _, pinned := cfg.choices[name]; pinned {
					if g.Failed {
						return "provider_failed"
					}
					return "provider_selection"
				}
			}
			if affected && required && len(g.Members) == 0 && g.Failed {
				return "provider_failed"
			}
			if affected && required && !slices.ContainsFunc(g.Members, func(m groupMember) bool {
				return (!manual || m.ID == g.Current) && m.Kind != C.Direct.String() && m.Kind != C.Compatible.String() &&
					m.Kind != C.Reject.String() && m.Kind != C.RejectDrop.String()
			}) {
				return "provider_selection"
			}
			if !manual || (g.Current == "" && g.dialer == "") {
				return ""
			}
			name = g.Current
			// External member IDs aren't keys in cfg.Proxies. Follow the
			// actual selected adapter's transport from this same snapshot.
			if g.dialer != "" {
				name, required = g.dialer, false
			}
		}
		return "provider_selection"
	}
	if changed == "" {
		for _, rules := range cfg.SubRules {
			for _, rule := range rules {
				if code := check(rule.Adapter(), false); code != "" {
					return code
				}
			}
		}
		for _, rule := range cfg.Rules {
			if code := check(rule.Adapter(), false); code != "" {
				return code
			}
		}
	} else if code := check(changed, false); code != "" {
		return code
	}
	for _, name := range cfg.requiredExits {
		if code := check(name, true); code != "" {
			return code
		}
	}
	return ""
}

type groupMember struct {
	ID        string
	Name      string
	Provider  string
	Kind      string
	Ambiguous bool `json:",omitempty"`
	dialer    string
}
type groupState struct {
	Members []groupMember
	Current string
	Failed  bool
	dialer  string
}

// Static and inline adapters keep their stable identities. GroupBase
// sees their original titles for sorting, deduplication and exclusions.
type titledProxy struct {
	C.Proxy
	title string
}

func (p *titledProxy) Name() string { return p.title }

func bindTitles(group *yaml.Node, proxy C.Proxy) bool {
	titles := field(group, "wayline-titles")
	if titles.Kind == 0 {
		return true
	}
	g, ok := proxy.Adapter().(outboundgroup.ProxyGroup)
	if !ok || titles.Kind != yaml.MappingNode {
		return false
	}
	names := map[string]string{}
	if titles.Decode(&names) != nil {
		return false
	}
	for _, pool := range g.Providers() {
		if pool.VehicleType() != P.Compatible && pool.VehicleType() != P.Inline {
			continue
		}
		// The compiler scopes compatible and inline providers to one group.
		items := pool.Proxies()
		for i, item := range items {
			if title, ok := names[item.Name()]; ok && title != item.Name() {
				items[i] = &titledProxy{item, title}
			}
		}
	}
	return true
}

func memberID(p C.Proxy) string {
	if titled, ok := p.(*titledProxy); ok {
		return titled.Proxy.Name()
	}
	pool := p.ProxyInfo().ProviderName
	if !nativePool.MatchString(pool) {
		return p.Name()
	}
	return fmt.Sprintf("wl_pick_%x.%s", sha256.Sum256([]byte(pool+"\x00"+p.Name())), pool)
}

// Resolve the durable ID once. On every use, match the current adapter
// in the native list, never a stale connection target or a namesake.
func (cfg *runtimePlan) selection(s *outboundgroup.Selector, choice string) func([]C.Proxy) C.Proxy {
	return cfg.resolveMember(s.Proxies(), choice)
}

func (cfg *runtimePlan) resolveMember(items []C.Proxy, choice string) func([]C.Proxy) C.Proxy {
	for _, candidate := range items {
		if !matchesChoice(memberID(candidate), choice) {
			continue
		}
		reject := &unavailableChoice{cfg.Proxies["REJECT"]}
		source := candidate.ProxyInfo().ProviderName
		if !nativePool.MatchString(source) {
			// Compatible and scoped inline members are immutable.
			return func(members []C.Proxy) C.Proxy {
				if slices.Contains(members, candidate) {
					return candidate
				}
				return reject
			}
		}
		pool, name := cfg.Providers[source], candidate.Name()
		resolve := func(members []C.Proxy) C.Proxy {
			// GroupBase may have deduplicated the post-override name.
			// Require exactly one match in the provider and the very same
			// adapter in the filtered group, even during a concurrent refresh.
			var found C.Proxy
			for _, p := range pool.Proxies() {
				if p.Name() == name {
					if found != nil {
						return reject
					}
					found = p
				}
			}
			if found == nil || !slices.Contains(members, found) {
				return reject
			}
			return found
		}
		if resolve(items) == reject {
			return nil
		}
		return resolve
	}
	return nil
}

func (cfg *runtimePlan) groupStates(only string) map[string]groupState {
	cfg.choiceMu.Lock()
	defer cfg.choiceMu.Unlock()
	return cfg.readGroups(only, !cfg.preview)
}

func (cfg *runtimePlan) exitStates() map[string]groupState {
	return cfg.readGroups("", false)
}

func (cfg *runtimePlan) readGroups(only string, displayFallback bool) map[string]groupState {
	states := map[string]groupState{}
	for name, p := range cfg.Proxies {
		if only != "" && name != only {
			continue
		}
		g, ok := p.Adapter().(outboundgroup.ProxyGroup)
		if !ok || name == "GLOBAL" {
			continue
		}
		state := groupState{Members: []groupMember{}}
		ambiguous := map[C.Proxy]bool{}
		for _, pool := range g.Providers() {
			if !nativePool.MatchString(pool.Name()) {
				continue
			}
			items := pool.Proxies()
			if len(items) == 0 {
				state.Failed = true
			}
			if g.Type() == C.Selector {
				seen := make(map[string]C.Proxy, len(items))
				for _, item := range items {
					if first := seen[item.Name()]; first != nil {
						ambiguous[first], ambiguous[item] = true, true
					}
					seen[item.Name()] = item
				}
			}
		}
		var selected C.Proxy
		// Do not advance a load balancer or seed a URLTest choice on read.
		if g.Type() == C.Selector || (displayFallback && g.Type() == C.Fallback) {
			selected = g.Unwrap(nil, false)
		}
		members := g.Proxies()
		if len(members) == 1 && members[0] == g.(interface{ EmptyFallback() C.Proxy }).EmptyFallback() &&
			!slices.ContainsFunc(g.Providers(), func(pool P.ProxyProvider) bool { return slices.Contains(pool.Proxies(), members[0]) }) {
			// A selector can dial through the fallback without having a
			// selectable member. Keep its transport out of the public choice.
			if g.Type() == C.Selector && selected == members[0] {
				state.dialer = selected.ProxyInfo().DialerProxy
			}
			members = nil
		}
		for _, proxy := range members {
			id := memberID(proxy)
			info := proxy.ProxyInfo()
			if proxy == selected {
				state.Current = id
				state.dialer = info.DialerProxy
			}
			state.Members = append(state.Members, groupMember{id, proxy.Name(), info.ProviderName, proxy.Type().String(), ambiguous[proxy], info.DialerProxy})
		}
		states[name] = state
	}
	return states
}
