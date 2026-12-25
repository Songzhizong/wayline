package main

import (
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/rules"
	"github.com/metacubex/mihomo/rules/common"
	"github.com/metacubex/mihomo/rules/wrapper"
	"github.com/metacubex/mihomo/tunnel"
)

// ParseRawConfig temporarily writes process-wide mode and resolver settings,
// even if the caller never applies the result. Only use public component
// parsers on the live path. The full offline check still runs first in Swift.
func parseReplacement(data []byte, live *runtimePlan) (*config.Config, *diagnostic) {
	invalid := &diagnostic{Code: "invalid_configuration"}
	restart := &diagnostic{Code: "restart_required"}
	raw, err := config.UnmarshalRawConfig(data)
	if err != nil {
		return nil, invalid
	}
	next := &config.Config{
		General: live.General, Users: live.Users,
		Proxies: make(map[string]C.Proxy), Providers: make(map[string]P.ProxyProvider),
		RuleProviders: make(map[string]P.RuleProvider),
	}
	for _, name := range []string{"DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE", "PASS", "PASS-RULE"} {
		p := live.Proxies[name]
		if wrapped, ok := p.(serviceObserver); ok {
			p = wrapped.Proxy
		}
		next.Proxies[name] = p
	}
	for _, mapping := range raw.Proxy {
		proxy, err := adapter.ParseProxy(mapping, adapter.WithTunnelForAPI(tunnel.Tunnel))
		if err != nil || proxy.Name() == "GLOBAL" || next.Proxies[proxy.Name()] != nil {
			return nil, invalid
		}
		next.Proxies[proxy.Name()] = proxy
	}
	for _, mapping := range raw.ProxyGroup {
		// Leave nested groups that need a dependency sort to cold startup.
		group, err := outboundgroup.ParseProxyGroup(mapping, next.Proxies, next.Providers, nil, nil)
		if err != nil {
			return nil, restart
		}
		if group.Name() == "GLOBAL" || next.Proxies[group.Name()] != nil {
			return nil, invalid
		}
		next.Proxies[group.Name()] = adapter.NewProxy(group)
	}
	for i, line := range raw.Rule {
		kind, payload, target, params := common.ParseRulePayload(line, true)
		if target == "" || next.Proxies[target] == nil {
			return nil, &diagnostic{Code: "invalid_rule", Section: "rules", Index: &i}
		}
		rule, err := rules.ParseRule(kind, payload, target, params, nil)
		if err != nil || len(rule.ProviderNames()) != 0 {
			return nil, &diagnostic{Code: "invalid_rule", Section: "rules", Index: &i}
		}
		next.Rules = append(next.Rules, wrapper.NewRuleWrapper(rule))
	}
	return next, nil
}

func (rt *localRuntime) prepare(data []byte) (*runtimePlan, int) {
	if len(data) == 0 || len(data) > maxConfig {
		return nil, 400
	}
	next := new(runtimePlan)
	if d := checkedConfigWithLogs(data, next, rt.active, &rt.events); d != nil {
		switch d.Code {
		case "restart_required":
			return nil, 409
		case "process_lookup_failed":
			return nil, 422
		default:
			return nil, 400
		}
	}
	return next, 0
}
