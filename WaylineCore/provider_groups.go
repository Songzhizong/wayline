package main

import (
	"crypto/sha256"
	"fmt"
	"os"
	"slices"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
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
		vehicle, e := externalVehicle(field(pools, name), opts)
		if e != nil {
			return &diagnostic{Code: "invalid_provider", Section: "proxy-providers"}
		}
		// The parser may only resolve a compiler-owned workspace file.
		opts["path"] = name
		if preview {
			opts["interval"] = 0
		}
		vehicle.events = events
		if plan != nil {
			if plan.external == nil {
				plan.external = make(map[string]*scopedVehicle)
			}
			plan.external[name] = vehicle
		}
	}
	for i, group := range raw.ProxyGroup {
		if preview {
			delete(group, "url")
			delete(group, "interval")
		}
		delete(group, "wayline-titles")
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
	for name, v := range cfg.external {
		if readers[v.cache.etagURL] > 1 {
			v.cache.etagURL = ""
		}
		v.attach(cfg.Providers[name].(*provider.ProxySetProvider))
	}
	var wg sync.WaitGroup
	for name, p := range cfg.Providers {
		v := cfg.external[name]
		if cfg.preview && v == nil {
			continue
		}
		wg.Go(func() {
			if cfg.preview && v.source != "" {
				_ = p.Update() // No file watcher in a one-shot preview.
				return
			}
			if v == nil || v.source != "" {
				_ = p.Initial()
				return
			}
			pool := p.(*provider.ProxySetProvider)
			err := pool.Initial()
			_ = os.Remove(v.Path()) // Private staged copy only.
			if err == nil && (cfg.preview || !v.refresh.IsZero()) &&
				(pool.UpdatedAt().Before(v.refresh) || v.interval > 0 && time.Since(pool.UpdatedAt()) > v.interval) {
				_ = pool.Update()
			}
		})
	}
	wg.Wait()
	return cfg.verifyChoices()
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
	if len(cfg.external) == 0 && len(cfg.choices) == 0 && len(cfg.requiredExits) == 0 {
		return ""
	}
	return cfg.checkExits(cfg.exitStates(), "", "")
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
		for {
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
			if affected && len(g.Members) == 0 && g.Failed {
				return "provider_failed"
			}
			if affected && required && !slices.ContainsFunc(g.Members, func(m groupMember) bool {
				return (!manual || m.ID == g.Current) && m.Kind != C.Direct.String() &&
					m.Kind != C.Reject.String() && m.Kind != C.RejectDrop.String()
			}) {
				return "provider_selection"
			}
			if !manual || g.Current == "" {
				return ""
			}
			name = g.Current
			// External member IDs aren't keys in cfg.Proxies. Follow the
			// actual selected adapter's transport from this same snapshot.
			if g.dialer != "" {
				name, required = g.dialer, false
			}
		}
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
	return fmt.Sprintf("wl_pick_%x", sha256.Sum256([]byte(pool+"\x00"+p.Name())))
}

// Resolve the durable ID once. On every use, match the current adapter
// in the native list, never a stale connection target or a namesake.
func (cfg *runtimePlan) selection(s *outboundgroup.Selector, choice string) func([]C.Proxy) C.Proxy {
	return cfg.resolveMember(s.Proxies(), choice)
}

func (cfg *runtimePlan) resolveMember(items []C.Proxy, choice string) func([]C.Proxy) C.Proxy {
	for _, candidate := range items {
		if memberID(candidate) != choice {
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
