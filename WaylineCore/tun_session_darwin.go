package main

import (
	"context"
	"net"
	"net/netip"
	"sync/atomic"

	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	mdns "github.com/metacubex/mihomo/dns"
	"github.com/miekg/dns"
)

// Mihomo readers retain process-wide resolver references. Install once before
// starting listeners, then publish a fresh mapping per grant, never across grants.
type sessionDNS struct {
	*mdns.ResolverEnhancer
	service *mdns.Service
}
type tunResolver struct {
	*mdns.ResolverEnhancer
	current atomic.Pointer[sessionDNS]
}

var dailyResolver = tunResolver{ResolverEnhancer: mdns.NewEnhancer(mdns.EnhancerConfig{})}

func (r *tunResolver) begin(upstream resolver.Resolver) {
	mapper := mdns.NewEnhancer(mdns.EnhancerConfig{EnhancedMode: C.DNSMapping})
	r.current.Store(&sessionDNS{mapper, mdns.NewService(upstream, mapper)})
}

func (r *tunResolver) MappingEnabled() bool { return r.current.Load() != nil }
func (r *tunResolver) FindHostByIP(ip netip.Addr) (string, bool) {
	if d := r.current.Load(); d != nil {
		return d.FindHostByIP(ip)
	}
	return "", false
}
func (r *tunResolver) InsertHostByIP(ip netip.Addr, host string) {
	if d := r.current.Load(); d != nil {
		d.InsertHostByIP(ip, host)
	}
}
func (r *tunResolver) ServeMsg(ctx context.Context, msg *dns.Msg) (*dns.Msg, error) {
	if d := r.current.Load(); d != nil {
		return d.service.ServeMsg(ctx, msg)
	}
	return nil, resolver.ErrIPNotFound
}

type dailyAttachment struct {
	target   *singleTarget
	listener *net.UnixListener
}

// Called under the same lock as graph replacement. The controller is private
// to the parent. The signed Helper still authorizes every single FD transfer.
func (rt *localRuntime) mountDaily(id string) int {
	if !rt.dynamic || !singleTargetID.MatchString(id) || rt.tunSession != "" || rt.dnsLinks.version == "" {
		return 409
	}
	dailyResolver.begin(resolver.DefaultResolver)
	target := rt.attach(id)
	if target == nil {
		dailyResolver.current.Store(nil)
		return 503
	}
	rt.tunSession = id
	l, lost, err := rt.grantDNS(target)
	if err != nil {
		target.close()
		rt.tunSession = ""
		dailyResolver.current.Store(nil)
		return 503
	}
	rt.daily = &dailyAttachment{target, l}
	go func() {
		select {
		case <-target.lost:
		case <-lost:
		}
		rt.gate.Lock()
		defer rt.gate.Unlock()
		if rt.daily != nil && rt.daily.target == target {
			rt.unmountDaily()
		}
	}()
	return 204
}

func (rt *localRuntime) unmountDaily() {
	if d := rt.daily; d != nil {
		d.listener.Close()
		d.target.close()
		dailyResolver.current.Store(nil)
		rt.tunSession = ""
		rt.daily = nil
	}
}
