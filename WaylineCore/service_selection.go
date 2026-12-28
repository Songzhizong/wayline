package main

import (
	"context"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"unicode"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	C "github.com/metacubex/mihomo/constant"
)

// net/http may return before a detached dial starts. Seal admission before
// waiting so a late dial cannot touch closed adapters or add after Wait.
type comparisonKey = outboundgroup.WaylineComparison
type comparison struct {
	exit    C.Proxy
	mu      sync.Mutex
	stopped bool
	tunnels sync.WaitGroup
	unsafe  atomic.Bool
}

func (c *comparison) acquire() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.stopped {
		return false
	}
	c.tunnels.Add(1)
	return true
}

func (c *comparison) drain() {
	c.mu.Lock()
	c.stopped = true
	c.mu.Unlock()
	c.tunnels.Wait()
}

func (t *serviceTrace) WaylineServicePath() (C.Proxy, context.Context) {
	if t.comparison == nil {
		return nil, nil
	}
	if t.comparison.exit == nil || t.reference {
		return t.comparison.exit, t.ctx
	}
	return serviceObserver{t.comparison.exit, t.cfg}, t.ctx
}

// Even Unwrap(false) can update the fastest member of a URLTest group.
// Inspect only native selectors and reject dynamic dependencies before
// native rule matching traverses them. No probe changes a selection.
func (p serviceObserver) allowsReference(m *C.Metadata) bool {
	trace, ok := m.RawSrcAddr.(*serviceTrace)
	if !ok || trace.comparison == nil || !trace.reference {
		return true
	}
	dialer := false
	for proxy := p.Proxy; proxy != nil; {
		switch proxy.Type() {
		case C.Direct:
			// The current route may resolve to DIRECT. A named group may not
			// turn a request into an implicit direct comparison.
			return trace.comparison.exit == nil || trace.comparison.exit.Name() == "DIRECT" || dialer
		case C.Selector:
			proxy = proxy.Unwrap(m, false)
			continue
		case C.URLTest, C.Fallback, C.LoadBalance, C.Relay, C.Reject, C.RejectDrop, C.Compatible, C.Pass, C.PassRule, C.Rematch, C.Dns:
			return false
		}
		via := proxy.ProxyInfo().DialerProxy
		if via == "" {
			return true
		}
		dialer = true
		proxy = p.cfg.Proxies[via]
	}
	return false
}

func (p serviceObserver) Unwrap(m *C.Metadata, touch bool) C.Proxy {
	if m != nil && !p.allowsReference(m) {
		return nil
	}
	return p.Proxy.Unwrap(m, touch)
}

func (rt *localRuntime) compare(ctx context.Context, spec serviceRequest, path *measurementPath) (serviceResponse, int) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	proxy, status := rt.beginMeasurement(ctx, cancel, spec.Generation, spec.Proxy, path)
	// Only failure to acquire a service slot is reported as busy.
	if status == http.StatusServiceUnavailable {
		return serviceResponse{}, http.StatusConflict
	}
	if status != http.StatusOK {
		return serviceResponse{}, status
	}
	job := &comparison{exit: proxy}
	if (proxy != nil && proxy.Name() != spec.Proxy) ||
		(path == nil && proxy != nil && spec.Proxy != "DIRECT" && proxy.Type() != C.Selector) {
		rt.endMeasurement(ctx, spec.Generation)
		return serviceResponse{}, http.StatusForbidden
	}
	result := rt.service(context.WithValue(ctx, comparisonKey{}, job), spec)
	job.drain()
	if !rt.endMeasurement(ctx, spec.Generation) {
		return serviceResponse{}, http.StatusConflict
	}
	if job.unsafe.Load() {
		return serviceResponse{}, http.StatusForbidden
	}
	return result, http.StatusOK
}

// Keep the same host and port constraints on every redirect as on the
// initial comparison. net/url by itself accepts empty and oversized ports.
func validComparisonURL(u *url.URL, raw string) bool {
	if strings.ContainsAny(raw, "#\\") || strings.IndexFunc(raw, unicode.IsSpace) >= 0 ||
		strings.HasSuffix(u.Host, ":") {
		return false
	}
	if port := u.Port(); port != "" {
		if n, err := strconv.ParseUint(port, 10, 16); err != nil || n == 0 {
			return false
		}
	}
	host := u.Hostname()
	if ip, err := netip.ParseAddr(host); err == nil {
		return ip.Is6() == strings.HasPrefix(u.Host, "[")
	}
	host = strings.TrimSuffix(host, ".")
	if len(host) > 253 || strings.Trim(host, "0123456789.") == "" || strings.ContainsAny(u.Host, "[]") {
		return false
	}
	for label := range strings.SplitSeq(host, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, r := range label {
			if r != '-' && r != '_' && !unicode.IsLetter(r) && !unicode.IsNumber(r) {
				return false
			}
		}
	}
	return true
}

func fixedPath(path *measurementPath) bool {
	for name, proxy := range path.nodes {
		switch proxy.Type() {
		case C.Direct:
			if name != "DIRECT" {
				return false
			}
		case C.Reject, C.RejectDrop, C.Compatible, C.Pass, C.PassRule, C.Rematch, C.Dns,
			C.Relay, C.Selector, C.Fallback, C.URLTest, C.LoadBalance:
			return false
		}
	}
	return true
}
