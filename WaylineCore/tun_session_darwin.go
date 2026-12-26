package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	mdns "github.com/metacubex/mihomo/dns"
	lc "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	tun "github.com/metacubex/sing-tun"
	"github.com/miekg/dns"
	"golang.org/x/sys/unix"
)

// Mihomo readers retain process-wide resolver references. Install once before
// starting listeners, then publish a fresh mapping per grant, never across grants.
type sessionDNS struct {
	*mdns.ResolverEnhancer
	service  *mdns.Service
	policy   atomic.Pointer[dnsEngine]
	ready    <-chan struct{}
	lifetime context.Context
}
type tunResolver struct {
	*mdns.ResolverEnhancer
	current atomic.Pointer[sessionDNS]
}

var dailyResolver = tunResolver{ResolverEnhancer: mdns.NewEnhancer(mdns.EnhancerConfig{})}

func (r *tunResolver) begin(upstream resolver.Resolver, ready <-chan struct{}, lifetime context.Context) {
	mapper := mdns.NewEnhancer(mdns.EnhancerConfig{EnhancedMode: C.DNSMapping, IPv6: true})
	r.current.Store(&sessionDNS{ResolverEnhancer: mapper, service: mdns.NewService(upstream, mapper), ready: ready, lifetime: lifetime})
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
		// Native registration can deliver queries before the app has
		// confirmed the mounted network. Share Mihomo's relay deadline, never retry.
		if d.ready != nil {
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-d.lifetime.Done():
				return nil, resolver.ErrIPNotFound
			case <-d.ready:
			}
			if r.current.Load() != d || ctx.Err() != nil || d.lifetime.Err() != nil {
				return nil, resolver.ErrIPNotFound
			}
		}
		answer, err := d.service.ServeMsg(ctx, msg)
		if r.current.Load() == d {
			return answer, err
		}
	}
	return nil, resolver.ErrIPNotFound
}

type dailyAttachment struct {
	ingress  tunIngress
	stack    *sing_tun.Listener
	lock     *os.File
	device   net.Interface
	exit     int
	lifetime context.Context
	ready    chan struct{}
	cancel   context.CancelFunc
	stopped  chan struct{}
}

func nativeTUNOptions(ipv6 bool) lc.Tun {
	defaults := config.DefaultRawConfig().Tun
	opts := lc.Tun{
		Enable: true, AutoRoute: true, AutoDetectInterface: true,
		Stack: defaults.Stack, RecvMsgX: defaults.RecvMsgX, SendMsgX: defaults.SendMsgX,
		ProcessorsPerChannel: defaults.ProcessorsPerChannel,
		MTU:                  1500, Inet4Address: []netip.Prefix{nativeTUNAddress},
		DNSMode: tun.DNSModeNative, DNSHijack: []string{"any:53"},
	}
	if ipv6 {
		opts.Inet6Address = defaults.Inet6Address
	}
	return opts
}

// Only an explicit binding to this listener bypasses native loop prevention.
func (cfg *runtimePlan) usesTUNDevice(name string) bool {
	if cfg.General.Interface == name {
		return true
	}
	for _, p := range cfg.Proxies {
		if p.ProxyInfo().Interface == name {
			return true
		}
	}
	for _, provider := range cfg.Providers {
		for _, p := range provider.Proxies() {
			if p.ProxyInfo().Interface == name {
				return true
			}
		}
	}
	return false
}

func (rt *localRuntime) permitsTUNReload(next *runtimePlan) bool {
	if rt.tunSession == "" {
		return true
	}
	if !rt.managed || rt.daily == nil {
		return false
	}
	return next == rt.active || !next.usesTUNDevice(rt.daily.device.Name)
}

func (rt *localRuntime) retireTUNGraph() {
	if d := rt.daily; d != nil {
		d.ingress.retire()
		retireSessionDNS()
	}
}

func (rt *localRuntime) advanceTUNGraph() {
	if d := rt.daily; d != nil {
		d.ready = make(chan struct{})
		dailyResolver.begin(resolver.DefaultResolver, d.ready, d.lifetime)
		d.ingress.graph.Store(&tunGraph{id: rt.tunSession, epoch: rt.generation})
	}
}

// sing-tun wraps syscall errors and includes addresses in its routing errors.
// Return only a fixed step and errno. Unknown upstream wording stays generic.
func nativeListenerFailure(err error) string {
	if errors.Is(err, unix.EEXIST) {
		return "overlap"
	}
	var call *os.SyscallError
	if errors.As(err, &call) {
		switch call.Syscall {
		case "IoctlCtlInfo", "Connect":
			return string(issue("stack", "openDevice", 0, err))
		case "SIOCAIFADDR", "SIOCAIFADDR_IN6", "IoctlSetIfreqMTU", "SetNonblock", "SetsockoptInt UTUN_OPT_MAX_PENDING_PACKETS":
			return string(issue("stack", "setupDevice", 0, err))
		}
	}
	for cause := err; cause != nil; cause = errors.Unwrap(cause) {
		if strings.HasPrefix(cause.Error(), "add route: ") {
			return string(issue("stack", "addRoutes", 0, err))
		}
	}
	return "stack"
}

// Only this object owns the listener. The normal Mihomo executor continues
// to see TUN disabled and never recreates the stack during graph changes.
func (d *dailyAttachment) open(id string, ipv6 bool) string {
	lock, err := lockNativeTUN()
	if err != nil {
		return "conflict"
	}
	opts := nativeTUNOptions(ipv6)
	if !managedGrant(id) {
		lock.Close()
		return "leaseLost"
	}
	if _, err := lock.WriteAt([]byte(id), 0); err != nil || lock.Truncate(int64(len(id))) != nil {
		lock.Close()
		return "journal"
	}
	d.lock = lock
	dailyResolver.begin(resolver.DefaultResolver, d.ready, d.lifetime)
	d.stack, err = sing_tun.New(opts, &d.ingress)
	if err != nil {
		return nativeListenerFailure(err)
	}
	name := d.stack.Config().Device
	dev, err := net.InterfaceByName(name)
	if err != nil || dev.Index <= 0 || !strings.HasPrefix(name, "utun") {
		return "deviceCheck"
	}
	d.device = *dev
	// Bind direct DNS sockets to the physical uplink selected by Mihomo.
	finder := dialer.DefaultInterfaceFinder.Load()
	if finder == nil {
		return "defaultExit"
	}
	exit, err := net.InterfaceByName(finder.FindInterfaceName(netip.IPv4Unspecified()))
	if err != nil || exit.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 {
		return "defaultExit"
	}
	d.exit = exit.Index
	return ""
}

func (d *dailyAttachment) watch(ctx context.Context, id string) {
	defer close(d.stopped)
	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			if !managedGrant(id) {
				return
			}
		}
	}
}

func (d *dailyAttachment) close() string {
	d.ingress.retire()
	retireSessionDNS()
	if d.cancel != nil {
		d.cancel()
	}
	if d.stopped != nil {
		<-d.stopped
	}
	var failure string
	if d.stack != nil && d.stack.Close() != nil {
		failure = "ownership"
	}
	if d.lock != nil {
		if !verifyNativeDetach(d.device) || (failure == "" && d.lock.Truncate(0) != nil) {
			failure = "ownership"
		}
		d.lock.Close()
	}
	return failure
}

// Called under rt.gate. A stale or unprivileged controller cannot initiate
// capture. Mark ownership before New so the Helper can also reap a hung New.
func (rt *localRuntime) mountDaily(id string) (status int, reason string) {
	if !rt.managed || !rt.dynamic || rt.tunSession != "" || rt.dnsLinks.version == "" ||
		!singleTargetID.MatchString(id) || !beginManagedMount(id) {
		return 409, "conflict"
	}
	ctx, cancel := context.WithCancel(context.Background())
	d := &dailyAttachment{lifetime: ctx, cancel: cancel, ready: make(chan struct{})}
	defer func() {
		if status != 204 {
			if failure := d.close(); failure != "" {
				reason = failure
			} else {
				endManagedMount(id)
			}
			dailyResolver.current.Store(nil)
		}
	}()
	inner, ok := rt.Tunnel.(nativeTunnel)
	if !ok {
		return 503, "stackCheck"
	}
	d.ingress.nativeTunnel = inner
	if failure := d.open(id, rt.active.General.IPv6); failure != "" {
		return 503, failure
	}
	if rt.active.usesTUNDevice(d.device.Name) {
		return 503, "guardExit"
	}
	if !managedGrant(id) {
		return 503, "leaseLost"
	}
	d.ingress.graph.Store(&tunGraph{id: id, epoch: rt.generation})
	d.stopped = make(chan struct{})
	rt.daily, rt.tunSession = d, id
	go func() {
		d.watch(ctx, id)
		rt.gate.Lock()
		defer rt.gate.Unlock()
		if rt.daily == d {
			rt.unmountDaily()
		}
	}()
	return 204, ""
}

func (rt *localRuntime) unmountDaily() string {
	if d := rt.daily; d != nil {
		failure := d.close()
		dailyResolver.current.Store(nil)
		if failure == "" {
			endManagedMount(rt.tunSession)
		}
		rt.tunSession = ""
		rt.daily = nil
		return failure
	}
	return ""
}

type tunDNSPolicy struct {
	Session, Version string
	Config           *dnsConfig
	Network          *dnsNetwork
	Routes           map[string]string
}

// Called under rt.gate after the app has checked the mounted DNS registration.
// Never replace Mihomo's process-wide resolvers while the tunnel is running.
func (rt *localRuntime) installTUNDNS(cmd tunDNSPolicy) int {
	id := cmd.Session
	d, session := rt.daily, dailyResolver.current.Load()
	if d == nil || session == nil || id != rt.tunSession || !managedGrant(id) ||
		cmd.Version == "" || cmd.Version != rt.dnsLinks.version || session.policy.Load() != nil {
		return 409
	}
	if cmd.Config == nil || cmd.Network == nil || cmd.Network.Conflict || cmd.Routes == nil || d.exit <= 0 {
		return 400
	}
	cfg := cmd.Config
	cfg.Version, cfg.Network, cfg.Routes = cmd.Version, *cmd.Network, cmd.Routes
	cfg.pool = &dohPool{}
	cfg.proxies = rt.dnsLinks.proxies
	engine := newDNS()
	cfg.egress = &dnsExit{index: d.exit, valid: func() bool {
		return session.policy.Load() == engine && session.lifetime.Err() == nil
	}}
	engine.install(cfg)
	session.policy.Store(engine)
	close(d.ready)
	return 204
}

func retireSessionDNS() {
	if s := dailyResolver.current.Load(); s != nil {
		if e := s.policy.Swap(nil); e != nil {
			e.pending.cancel()
			e.cfg.pool.close()
		}
	}
}
