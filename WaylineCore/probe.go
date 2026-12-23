package main

import (
	"context"
	"errors"
	"io"
	"maps"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/metacubex/http"
	"github.com/metacubex/http/httptrace"
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/component/ca"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/proxydialer"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	mdns "github.com/metacubex/mihomo/dns"
	"github.com/metacubex/tls"
)

// Only admitted inline definitions are retained, scoped to their configuration.
type probeDefinitions struct {
	Nodes     []map[string]any `yaml:"proxies"`
	Providers map[string]struct {
		Payload []map[string]any `yaml:"payload"`
	} `yaml:"proxy-providers"`
}

type nodeKey struct{ provider, name string }

func (d probeDefinitions) index() map[nodeKey]map[string]any {
	out := make(map[nodeKey]map[string]any)
	add := func(provider string, nodes []map[string]any) {
		for _, m := range nodes {
			if name, ok := m["name"].(string); ok {
				out[nodeKey{provider, name}] = m
			}
		}
	}
	add("", d.Nodes)
	for name, p := range d.Providers {
		add(name, p.Payload)
	}
	return out
}

// The tunnel calls DialContext only after its real rules have selected an
// adapter. Only locally created service probes carry this private marker.
type probeRouter struct {
	C.Proxy
	cfg *runtimePlan
}

func (p probeRouter) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	if probe, ok := m.RawSrcAddr.(*probeAttempt); ok && m.Type == C.INNER {
		if probe.cfg != p.cfg {
			return nil, resolver.ErrIPNotFound
		}
		return probe.dial(p.Proxy, m)
	}
	return p.Proxy.DialContext(ctx, m)
}

func (cfg *runtimePlan) installProbeRoutes() {
	for name, p := range cfg.Proxies {
		if old, wrapped := p.(probeRouter); wrapped {
			p = old.Proxy
		}
		cfg.Proxies[name] = probeRouter{p, cfg}
	}
}

type probeHop struct {
	proxy  C.Proxy
	fields map[string]any
	groups []C.Proxy
}
type probePath struct {
	route C.Proxy
	hops  []probeHop // exit first, physical entry last
	host  string
	entry nodeKey
}

func (cfg *runtimePlan) probePath(p C.Proxy, m *C.Metadata) *probePath {
	path := &probePath{route: p}
	seen := map[nodeKey]bool{}
	for p != nil {
		var groups []C.Proxy
		for next := p.Unwrap(m, true); next != nil; next = p.Unwrap(m, true) {
			groups = append(groups, p)
			p = next
		}
		info := p.ProxyInfo()
		key := nodeKey{info.ProviderName, p.Name()}
		fields := cfg.nodes[key]
		if fields == nil || seen[key] {
			return nil
		}
		seen[key] = true
		path.hops = append(path.hops, probeHop{p, fields, groups})
		if info.DialerProxy == "" {
			host, _, err := net.SplitHostPort(p.Addr())
			if err != nil || net.ParseIP(host) != nil {
				return nil
			}
			path.host = host
			path.entry = key
			return path
		}
		p = cfg.Proxies[info.DialerProxy]
	}
	return nil
}

func (p *probePath) family() string {
	value, _ := p.hops[len(p.hops)-1].fields["ip-version"].(string)
	return strings.ToLower(value)
}

func (p *probePath) addresses(ctx context.Context) ([]netip.Addr, error) {
	return p.lookupAddresses(ctx, resolver.ProxyServerHostResolver)
}

func (p *probePath) lookupAddresses(ctx context.Context, r resolver.Resolver) ([]netip.Addr, error) {
	family := p.family()
	switch strings.ToLower(family) {
	case "ipv4":
		return resolver.LookupIPv4WithResolver(ctx, p.host, r)
	case "ipv6":
		return resolver.LookupIPv6WithResolver(ctx, p.host, r)
	}
	if resolver.DisableIPv6 {
		return resolver.LookupIPv4WithResolver(ctx, p.host, r)
	}
	ips, err := resolver.LookupIPWithResolver(ctx, p.host, r)
	if family == "ipv4-prefer" || family == "ipv6-prefer" {
		ips = slices.Clone(ips)
		slices.SortStableFunc(ips, func(a, b netip.Addr) int {
			if a.Is4() == b.Is4() {
				return 0
			}
			if a.Is4() == (family == "ipv4-prefer") {
				return -1
			}
			return 1
		})
	}
	return ips, err
}

// Pin the socket endpoint only. Protocol options (including SNI, HTTP Host,
// credentials and transport) still come from the original node.
type entryDialer struct {
	C.Dialer
	host string
	ip   netip.Addr
}

func (d entryDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil || !strings.EqualFold(host, d.host) {
		return nil, unavailable
	}
	return d.Dialer.DialContext(ctx, network, net.JoinHostPort(d.ip.String(), port))
}

type groupMember struct {
	C.Proxy
	groups []C.Proxy
}

func (p groupMember) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	c, err := p.Proxy.DialContext(ctx, m)
	if err == nil {
		for _, g := range slices.Backward(p.groups) {
			c.AppendToChains(g)
		}
	}
	return c, err
}

func (p *probePath) pinned(ip netip.Addr) (C.Proxy, func(), error) {
	var owned []C.Proxy
	closeAll := func() {
		for _, v := range slices.Backward(owned) {
			_ = v.Close()
		}
	}
	var relay C.Proxy
	for i := len(p.hops) - 1; i >= 0; i-- {
		h := p.hops[i]
		fields := h.fields
		opts := []adapter.ProxyOption{adapter.WithProviderName(h.proxy.ProxyInfo().ProviderName)}
		if relay != nil {
			opts = append(opts, adapter.WithDialerForAPI(proxydialer.New(measuredRelay{relay}, true)))
		} else {
			switch h.proxy.Type() {
			case C.Tuic:
				fields = maps.Clone(fields)
				fields["ip"] = ip.String()
			case C.Hysteria2:
				fields = maps.Clone(fields)
				fields["server"] = ip.String()
				if s, _ := fields["sni"].(string); s == "" {
					fields["sni"] = p.host
				}
			default:
				base, ok := h.proxy.Adapter().(interface{ DialOptions() []dialer.Option })
				if !ok {
					closeAll()
					return nil, nil, unavailable
				}
				opts = append(opts, adapter.WithDialerForAPI(entryDialer{dialer.NewDialer(base.DialOptions()...), p.host, ip}))
			}
		}
		node, err := adapter.ParseProxy(fields, opts...)
		if err != nil {
			closeAll()
			return nil, nil, err
		}
		owned = append(owned, node)
		relay = groupMember{node, h.groups}
	}
	return relay, closeAll, nil
}

// Each redirected URL gets its own route. Only its failed hop can be retried.
type probeRetry struct {
	path         *probePath
	first, other netip.Addr
}

func different(ips []netip.Addr, first netip.Addr) netip.Addr {
	for _, ip := range ips {
		if ip.IsValid() && ip.Unmap() != first.Unmap() {
			return ip.Unmap()
		}
	}
	return netip.Addr{}
}

func (p *probePath) usesSystemDNS() bool {
	mapping, _ := resolver.DefaultHosts.Search(p.host, false)
	nodeDNS := resolver.ProxyServerHostResolver
	return mapping == nil && (nodeDNS == nil || !nodeDNS.Invalid())
}

func (r probeRetry) alternate(ctx context.Context) netip.Addr {
	return r.resolveAlternate(ctx, func(ctx context.Context) ([]netip.Addr, error) {
		// Same Mihomo system upstream and address-family policy, with a cache
		// local to this lookup. Leave shared DNS state and other probes alone.
		fresh := mdns.NewResolver(mdns.Config{Main: []mdns.NameServer{{Net: "system"}}, CacheMaxSize: 2, IPv6: !resolver.DisableIPv6})
		return r.path.lookupAddresses(ctx, fresh.Resolver)
	})
}

func (r probeRetry) resolveAlternate(ctx context.Context, freshSystemLookup func(context.Context) ([]netip.Addr, error)) netip.Addr {
	if r.other.IsValid() || ctx.Err() != nil {
		return r.other
	}
	// Only the system DNS path can consult both resolvers. A slow refresh
	// must not consume the retry deadline when macOS already has another IP.
	family := r.path.family()
	if !r.path.usesSystemDNS() || (family == "ipv6" && resolver.DisableIPv6) {
		ips, _ := r.path.addresses(ctx)
		return different(ips, r.first)
	}
	network := "ip"
	if family == "ipv6" {
		network = "ip6"
	} else if family == "ipv4" || resolver.DisableIPv6 {
		network = "ip4"
	}
	lookupCtx, stop := context.WithCancel(ctx)
	defer stop()
	native := make(chan netip.Addr, 1)
	go func() {
		ips, _ := net.DefaultResolver.LookupNetIP(lookupCtx, network, r.path.host)
		ip := different(ips, r.first)
		native <- ip
		if ip.IsValid() {
			stop()
		}
	}()
	ips, _ := r.path.addresses(lookupCtx)
	if ip := different(ips, r.first); ip.IsValid() {
		return ip
	}
	select {
	case ip := <-native:
		if ip.IsValid() || !slices.ContainsFunc(ips, func(ip netip.Addr) bool { return ip.Unmap() == r.first.Unmap() }) {
			return ip
		}
	case <-ctx.Done():
		return netip.Addr{}
	}

	// An expired cache entry can be returned while its refresh is still in
	// flight. Ask the system upstream for a fresh answer within the retry budget.
	window := time.Second
	if deadline, ok := ctx.Deadline(); ok {
		window = min(window, time.Until(deadline)/4)
	}
	refreshCtx, cancel := context.WithTimeout(ctx, window)
	defer cancel()
	if refreshCtx.Err() != nil || !r.path.usesSystemDNS() {
		return netip.Addr{}
	}
	ips, _ = freshSystemLookup(refreshCtx)
	return different(ips, r.first)
}

type probeAttempt struct {
	ctx        context.Context
	cfg        *runtimePlan
	ready      chan probeRetry
	retry      *probeRetry
	redirected bool // Re-evaluate routing for the new URL before reusing an ingress.
	once       sync.Once
}

func (a *probeAttempt) Network() string { return "pipe" }
func (a *probeAttempt) String() string  { return "Wayline" }
func (a *probeAttempt) dial(p C.Proxy, m *C.Metadata) (C.Conn, error) {
	// Mihomo can internally redial after a failed proxy handshake. A probe
	// owns its retries, including the deadline and the exact physical entry.
	var conn C.Conn
	var err error = resolver.ErrIPNotFound
	a.once.Do(func() {
		if a.ctx.Err() != nil {
			return
		}
		var path *probePath
		var ip netip.Addr
		if a.retry != nil && !a.redirected {
			path = a.retry.path
			if p.Name() != path.route.Name() {
				return
			}
			ip = a.retry.other
		} else {
			path = a.cfg.probePath(p, m)
			if path == nil {
				conn, err = p.DialContext(a.ctx, m)
				return
			}
			if a.retry != nil && path.entry == a.retry.path.entry {
				ip = a.retry.other
			} else {
				ips, e := path.addresses(a.ctx)
				if e != nil || len(ips) == 0 {
					if e != nil {
						err = e
					}
					return
				}
				ip = ips[0].Unmap()
				a.ready <- probeRetry{path, ip, different(ips, ip)}
			}
		}
		node, clean, e := path.pinned(ip)
		if e != nil {
			err = e
			return
		}
		conn, err = node.DialContext(a.ctx, m)
		if err != nil {
			err = handshakeFailure{err}
			clean()
			return
		}
		conn = &probeConn{Conn: conn, clean: clean}
	})
	return conn, err
}

type probeConn struct {
	C.Conn
	once  sync.Once
	clean func()
}

func (c *probeConn) Upstream() any { return c.Conn }
func (c *probeConn) Close() error {
	err := c.Conn.Close()
	c.once.Do(c.clean)
	return err
}

func retryableTransport(err error) bool {
	return isTimeout(err) || errors.Is(err, io.EOF) ||
		errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EPIPE)
}

func (rt *localRuntime) sameGeneration(g uint64) bool {
	rt.gate.RLock()
	defer rt.gate.RUnlock()
	return rt.ready.Load() && rt.generation == g
}

func isTimeout(err error) bool {
	var t net.Error
	return errors.As(err, &t) && t.Timeout()
}

type handshakeFailure struct{ error }

func (h handshakeFailure) Unwrap() error { return h.error }

func handshakeError(err error) bool {
	var h handshakeFailure
	return errors.As(err, &h)
}

// Measure complete response headers. Keep the first duration independently
// so waiting for an unsuccessful warm sample cannot inflate or erase it.
func measureDelay(a *probeAttempt, p C.Proxy, target string) (uint16, error) {
	var tlsFailed atomic.Bool
	ctx := httptrace.WithClientTrace(a.ctx, &httptrace.ClientTrace{
		TLSHandshakeDone: func(_ tls.ConnectionState, err error) { tlsFailed.Store(err != nil) },
	})
	req, err := http.NewRequestWithContext(ctx, http.MethodHead, target, nil)
	if err != nil {
		return 0, err
	}
	tlsConfig, err := ca.GetTLSConfig(ca.Option{})
	if err != nil {
		return 0, err
	}
	transport := &http.Transport{TLSClientConfig: tlsConfig,
		DialContext: func(_ context.Context, _, addr string) (net.Conn, error) {
			m := &C.Metadata{NetWork: C.TCP}
			if err := m.SetRemoteAddress(addr); err != nil {
				return nil, err
			}
			return a.dial(p, m)
		},
	}
	defer transport.CloseIdleConnections()
	sample := func() (uint16, error) {
		start := time.Now()
		res, err := transport.RoundTrip(req)
		if err != nil {
			return 0, err
		}
		ms := uint16(max(1, time.Since(start).Milliseconds()))
		res.Body.Close()
		return ms, nil
	}
	first, err := sample()
	if err != nil {
		if tlsFailed.Load() {
			err = handshakeFailure{err}
		}
		return 0, err
	}
	if adapter.UnifiedDelay.Load() && ctx.Err() == nil {
		if warm, err := sample(); err == nil {
			return warm, nil
		}
	}
	return first, nil
}
