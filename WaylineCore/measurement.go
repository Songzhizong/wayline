package main

import (
	"context"
	"io"
	"strings"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/tunnel"
	"go.yaml.in/yaml/v3"
)

// Mihomo resolves dialer-proxy by name at dial time. A probe owns exactly one
// outbound path. Its names must never resolve through the live tunnel's map.
type measurementPath struct {
	C.Tunnel
	nodes     map[string]C.Proxy
	providers map[string]P.ProxyProvider
}

func (p *measurementPath) Proxies() map[string]C.Proxy { return p.nodes }

func (p *measurementPath) close() {
	for _, provider := range p.providers {
		if c, ok := provider.(io.Closer); ok {
			_ = c.Close()
		}
	}
	for _, proxy := range p.nodes {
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
		doc.Decode(&items) != nil || len(items) == 0 || invalidProxyResource(items) != nil {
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
	rt.events.protect(&doc)
	path := &measurementPath{Tunnel: tunnel.Tunnel, nodes: map[string]C.Proxy{
		"DIRECT": adapter.NewProxy(outbound.NewDirect()),
		"REJECT": adapter.NewProxy(outbound.NewReject()),
	}, providers: make(map[string]P.ProxyProvider)}
	var root C.Proxy
	ok := false
	defer func() {
		if !ok {
			path.close()
		}
	}()
	for _, item := range items {
		name, _ := item["name"].(string)
		if ctx.Err() != nil || !strings.HasPrefix(name, "wl_") || path.nodes[name] != nil {
			return nil, nil, unavailable
		}
		if item["proxies"] != nil {
			if item["use"] != nil {
				return nil, nil, unavailable
			}
			group, err := outboundgroup.ParseProxyGroup(item, path.nodes, path.providers, nil, nil)
			if err != nil {
				return nil, nil, unavailable
			}
			root = adapter.NewProxy(group)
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
