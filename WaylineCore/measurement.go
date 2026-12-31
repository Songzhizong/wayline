package main

import (
	"context"
	"crypto/rand"
	"io"
	"strings"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/tunnel"
	"go.yaml.in/yaml/v3"
)

// Mihomo resolves dialer-proxy by name at dial time. A probe owns exactly one
// outbound path. Only explicit group references borrow a live adapter.
type measurementPath struct {
	C.Tunnel
	nodes     map[string]C.Proxy
	providers map[string]P.ProxyProvider
	borrowed  map[string]bool
	plan      *runtimePlan
}

func (p *measurementPath) Proxies() map[string]C.Proxy { return p.nodes }

func (p *measurementPath) close() {
	for _, provider := range p.providers {
		if c, ok := provider.(io.Closer); ok {
			_ = c.Close()
		}
	}
	for name, proxy := range p.nodes {
		if p.borrowed[name] {
			continue
		}
		_ = proxy.Close()
	}
}

// The request lists the exit first, followed by each required dialer. Reject
// missing, cyclic or unrelated definitions before dialing anything.
func (rt *localRuntime) parsePath(ctx context.Context, name string, payload []byte) (*measurementPath, error) {
	var doc yaml.Node
	var items []map[string]any
	if rt.delayOnly || len(payload) == 0 || len(payload) > maxConfig ||
		yaml.Unmarshal(payload, &doc) != nil || len(doc.Content) != 1 ||
		!safeTree(doc.Content[0], 0) ||
		doc.Decode(&items) != nil || len(items) == 0 {
		return nil, unavailable
	}
	// Group-backed chains use the same postorder dependency graph as DNS probes.
	last := items[len(items)-1]
	via, _ := last["dialer-proxy"].(string)
	if len(items) >= 2 && last["name"] == name && via != "" && items[len(items)-2]["name"] == via &&
		isRelayGroup(items[len(items)-2]) {
		path, root, err := rt.parseGraph(ctx, &doc, items, true)
		if err != nil {
			return nil, err
		}
		if root.Name() != name {
			path.close()
			return nil, unavailable
		}
		return path, nil
	}
	if invalidProxyResource(items) != nil {
		return nil, unavailable
	}
	rt.events.protect(&doc)
	path := &measurementPath{Tunnel: tunnel.Tunnel, nodes: make(map[string]C.Proxy)}
	ok := false
	defer func() {
		if !ok {
			path.close()
		}
	}()
	for _, item := range items {
		if ctx.Err() != nil || !strings.HasPrefix(name, "wl_") || item["name"] != name || path.nodes[name] != nil {
			return nil, unavailable
		}
		proxy, err := adapter.ParseProxy(item, adapter.WithTunnelForAPI(path))
		if err != nil {
			return nil, unavailable
		}
		path.nodes[name] = proxy
		if proxy.Name() != name {
			return nil, unavailable
		}
		name = proxy.ProxyInfo().DialerProxy
	}
	if name == "DIRECT" {
		path.nodes[name] = adapter.NewProxy(outbound.NewDirect())
	} else if name != "" {
		return nil, unavailable
	}
	instrumentRelays(path.nodes)
	ok = true
	return path, nil
}

// DNS probes receive compiled personal groups in dependency order. Use only
// component parsers here: applying a configuration would change the live TUN.
func (rt *localRuntime) parseDNSPath(ctx context.Context, payload []byte) (*measurementPath, C.Proxy, error) {
	var doc yaml.Node
	var items []map[string]any
	if yaml.Unmarshal(payload, &doc) != nil || len(doc.Content) != 1 ||
		!safeTree(doc.Content[0], 0) || doc.Decode(&items) != nil || len(items) == 0 {
		return nil, nil, unavailable
	}
	return rt.parseGraph(ctx, &doc, items, false)
}

func isRelayGroup(item map[string]any) bool {
	return item["proxies"] != nil || item["use"] != nil || item["wayline-live-group"] == true
}

// Resolve only named groups. Every other node remains private to this request.
// beginMeasurement checks the generation before any provider or proxy can dial.
func (rt *localRuntime) parseGraph(ctx context.Context, doc *yaml.Node, items []map[string]any, chain bool) (*measurementPath, C.Proxy, error) {
	rt.events.protect(doc)
	path := &measurementPath{Tunnel: tunnel.Tunnel, nodes: map[string]C.Proxy{
		"REJECT-DROP": adapter.NewProxy(outbound.NewRejectDrop()),
		"DIRECT":      adapter.NewProxy(outbound.NewDirect()),
		"REJECT":      adapter.NewProxy(outbound.NewReject()),
	}, providers: make(map[string]P.ProxyProvider)}
	if chain {
		path.borrowed = map[string]bool{}
		path.plan = &runtimePlan{preview: true, Config: &config.Config{Proxies: path.nodes, Providers: path.providers}, choices: map[string]string{}, defaults: map[string]string{}}
	}
	var root C.Proxy
	ok := false
	defer func() {
		if !ok {
			path.close()
		}
	}()
	for i, item := range items {
		row := doc.Content[0].Content[i]
		if chain && item["wayline-provider"] != nil {
			if !path.addProvider(field(row, "wayline-provider"), &rt.events) {
				return nil, nil, unavailable
			}
			continue
		}
		name, _ := item["name"].(string)
		if ctx.Err() != nil || !strings.HasPrefix(name, "wl_") || path.nodes[name] != nil {
			return nil, nil, unavailable
		}
		if chain && item["wayline-live-group"] == true {
			rt.gate.RLock()
			root = tunnel.Proxies()[name]
			rt.gate.RUnlock()
			if root == nil {
				return nil, nil, unavailable
			}
			if _, group := root.Adapter().(outboundgroup.ProxyGroup); !group {
				return nil, nil, unavailable
			}
			path.borrowed[name] = true
		} else if isRelayGroup(item) {
			if !chain && (item["use"] != nil || item["proxies"] == nil) {
				return nil, nil, unavailable
			}
			if chain {
				if choice, ok := item["wayline-selected"].(string); ok {
					path.plan.choices[name] = choice
				}
				if choice, ok := item["default-selected"].(string); ok {
					path.plan.defaults[name] = choice
				}
				delete(item, "interval")
				delete(item, "url")
			}
			group, err := outboundgroup.ParseProxyGroup(item, path.nodes, path.providers, nil, nil)
			if err != nil {
				return nil, nil, unavailable
			}
			root = adapter.NewProxy(group)
			if chain && !bindTitles(row, root) {
				return nil, nil, unavailable
			}
		} else {
			if !proxyResources(item) {
				return nil, nil, unavailable
			}
			proxy, err := adapter.ParseProxy(item, adapter.WithTunnelForAPI(path))
			if err != nil {
				return nil, nil, unavailable
			}
			if via := proxy.ProxyInfo().DialerProxy; via != "" && path.nodes[via] == nil {
				_ = proxy.Close()
				return nil, nil, unavailable
			}
			root = proxy
		}
		path.nodes[name] = root
	}
	instrumentRelays(path.nodes)
	ok = true
	return path, path.nodes[root.Name()], nil
}

// Use the same scoped file reader, cache and member parser as group preview.
// A private staging name keeps concurrent probes apart from the installed pool.
func (p *measurementPath) addProvider(node *yaml.Node, events *eventLog) bool {
	raw := new(config.RawConfig)
	if node.Kind != yaml.MappingNode || len(node.Content) != 2 || node.Decode(&raw.ProxyProvider) != nil ||
		!allowed("proxy-providers", node, raw) {
		return false
	}
	name := node.Content[0].Value
	if p.providers[name] != nil || !strings.HasPrefix(name, "wl_") {
		return false
	}
	options := raw.ProxyProvider[name]
	if options == nil {
		return false
	}
	root := &yaml.Node{Kind: yaml.MappingNode, Content: []*yaml.Node{{Kind: yaml.ScalarNode, Value: "proxy-providers"}, node}}
	if prepareProviders(root, raw, p.plan, events) != nil {
		return false
	}
	if options["type"] != "inline" {
		if p.plan.external[name] == nil {
			return false
		}
		options["path"] = "probe-" + rand.Text()
	}
	pool, err := provider.ParseProxyProvider(name, options, p)
	if err != nil {
		return false
	}
	p.providers[name] = pool
	return true
}

func (p *measurementPath) prepare(ctx context.Context) bool {
	if p == nil || p.plan == nil {
		return true
	}
	for _, v := range p.plan.external {
		v.owner = ctx
	}
	return ctx.Err() == nil && p.plan.startProviders() == "" && ctx.Err() == nil
}
