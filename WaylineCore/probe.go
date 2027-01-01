package main

import (
	"context"

	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
)

// Only a locally created INNER service check carries a serviceTrace. The
// tunnel chooses the proxy, deadline and retries. Each call reaches the same
// live adapter and returns its connection and error unchanged.
type serviceObserver struct {
	C.Proxy
	cfg *runtimePlan
}

func (p serviceObserver) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	trace, ok := m.RawSrcAddr.(*serviceTrace)
	if !ok || m.Type != C.INNER {
		conn, err := p.Proxy.DialContext(ctx, m)
		if p.cfg.dials != nil && m.Type != C.INNER {
			p.cfg.dials.observeDial(m, p.Proxy, err)
		}
		return conn, err
	}
	if !p.allowsReference(m) {
		trace.comparison.unsafe.Store(true)
		return nil, resolver.ErrIPNotFound
	}
	if trace.selected != nil {
		trace.selected()
	}
	if trace.cfg != p.cfg {
		return nil, resolver.ErrIPNotFound
	}
	if err := trace.ctx.Err(); err != nil {
		return nil, err
	}

	// The tunnel creates its own context. Respect both its cancellation and
	// the caller's shorter lifetime, without extending either deadline.
	dialCtx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(trace.ctx, cancel)
	defer stop()
	defer cancel()
	if trace.target.IsValid() {
		// Match both the original hostname and the candidate IP. Once
		// Mihomo has selected the outbound, even a remote-resolving proxy
		// must receive the numeric target. TLS still uses the URL hostname.
		pinned := m.Clone()
		pinned.Host, pinned.DstIP, pinned.RawDstAddr = "", trace.target, nil
		return p.Proxy.DialContext(dialCtx, pinned)
	}
	return trace.dial(dialCtx, p.Proxy, m)
}

func (cfg *runtimePlan) observeServices() {
	for name, p := range cfg.Proxies {
		if previous, ok := p.(serviceObserver); ok {
			p = previous.Proxy
		}
		// A rematch only mutates routing metadata, even for pinned probes.
		if p.Type() != C.Rematch {
			cfg.Proxies[name] = serviceObserver{p, cfg}
		}
	}
}
