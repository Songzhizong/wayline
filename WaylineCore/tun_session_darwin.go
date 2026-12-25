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
	ready    <-chan struct{}
	lifetime context.Context
}
type tunResolver struct {
	*mdns.ResolverEnhancer
	current atomic.Pointer[sessionDNS]
}

var dailyResolver = tunResolver{ResolverEnhancer: mdns.NewEnhancer(mdns.EnhancerConfig{})}

func (r *tunResolver) begin(upstream resolver.Resolver, ready <-chan struct{}, lifetime context.Context) {
	mapper := mdns.NewEnhancer(mdns.EnhancerConfig{EnhancedMode: C.DNSMapping})
	r.current.Store(&sessionDNS{mapper, mdns.NewService(upstream, mapper), ready, lifetime})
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
		// Native registration can deliver queries before the worker has
		// opened its rule socket. Share Mihomo's relay deadline, never retry.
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
	device   int
	exit     int
	listener *net.UnixListener
	lifetime context.Context
	ready    chan struct{}
	cancel   context.CancelFunc
	stopped  chan struct{}
}

func nativeTUNOptions() lc.Tun {
	defaults := config.DefaultRawConfig().Tun
	return lc.Tun{
		Enable: true, AutoRoute: true, AutoDetectInterface: true,
		Stack: defaults.Stack, RecvMsgX: defaults.RecvMsgX, SendMsgX: defaults.SendMsgX,
		ProcessorsPerChannel: defaults.ProcessorsPerChannel,
		MTU:                  1500, Inet4Address: []netip.Prefix{nativeTUNAddress},
		DNSMode: tun.DNSModeNative, DNSHijack: []string{"any:53"},
	}
}

// Explicit interface constraints take priority over automatic detection.
// A previously absent utunN can become this listener on the next mount.
func (cfg *runtimePlan) permitsNativeTUN() bool {
	if strings.HasPrefix(cfg.General.Interface, "utun") {
		return false
	}
	for _, p := range cfg.Proxies {
		if strings.HasPrefix(p.ProxyInfo().Interface, "utun") {
			return false
		}
	}
	for _, provider := range cfg.Providers {
		for _, p := range provider.Proxies() {
			if strings.HasPrefix(p.ProxyInfo().Interface, "utun") {
				return false
			}
		}
	}
	return true
}

func (rt *localRuntime) permitsTUNReload(next *runtimePlan) bool {
	return rt.tunSession == "" || (rt.managed && rt.daily != nil && next.permitsNativeTUN())
}

func (rt *localRuntime) retireTUNGraph() {
	if d := rt.daily; d != nil {
		d.ingress.retire()
	}
}

func (rt *localRuntime) advanceTUNGraph() {
	if d := rt.daily; d != nil {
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
		case "SIOCAIFADDR", "IoctlSetIfreqMTU", "SetNonblock", "SetsockoptInt UTUN_OPT_MAX_PENDING_PACKETS":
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
func (d *dailyAttachment) open(id string) string {
	lock, err := lockNativeTUN()
	if err != nil {
		return "conflict"
	}
	before, failure := nativeExit(0)
	if failure != "" {
		lock.Close()
		return failure
	}
	if !managedGrant(id) {
		lock.Close()
		return "leaseLost"
	}
	if _, err := lock.WriteAt([]byte(id), 0); err != nil || lock.Truncate(int64(len(id))) != nil {
		lock.Close()
		return "journal"
	}
	d.lock = lock
	d.exit = before.Index
	dailyResolver.begin(resolver.DefaultResolver, d.ready, d.lifetime)
	d.stack, err = sing_tun.New(nativeTUNOptions(), &d.ingress)
	if err != nil {
		return nativeListenerFailure(err)
	}
	name := d.stack.Config().Device
	dev, err := net.InterfaceByName(name)
	if err != nil || dev.Index <= 0 || !strings.HasPrefix(name, "utun") {
		return "deviceCheck"
	}
	d.device = dev.Index
	if failure := d.checkPath(); failure != "" {
		return failure
	}
	probe, problem := openHealth(d.ingress.nativeTunnel, name)
	if problem != "" {
		return string(problem)
	}
	d.ingress.probe.Store(probe)
	return string(probe.check())
}

func (d *dailyAttachment) checkPath() string {
	exit, failure := nativeExit(d.device)
	if failure != "" {
		return failure
	}
	if exit.Index != d.exit {
		return "exitChanged"
	}
	return ""
}

func (d *dailyAttachment) watch(ctx context.Context, id string, dnsLost <-chan struct{}) {
	defer close(d.stopped)
	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
	check := time.Now().Add(2 * time.Second)
	for {
		select {
		case <-ctx.Done():
			return
		case <-dnsLost:
			return
		case now := <-tick.C:
			if !managedGrant(id) {
				return
			}
			if !now.Before(check) {
				if d.checkPath() != "" || d.ingress.probe.Load().check() != "" {
					return
				}
				check = now.Add(2 * time.Second)
			}
		}
	}
}

func (d *dailyAttachment) close() string {
	d.ingress.retire()
	if d.cancel != nil {
		d.cancel()
	}
	if d.listener != nil {
		d.listener.Close()
	}
	if probe := d.ingress.probe.Load(); probe != nil {
		probe.socket.Close()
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
	if !rt.active.permitsNativeTUN() {
		return 503, "guardExit"
	}
	inner, ok := rt.Tunnel.(nativeTunnel)
	if !ok {
		return 503, "stackCheck"
	}
	d.ingress.nativeTunnel = inner
	if failure := d.open(id); failure != "" {
		return 503, failure
	}
	l, lost, err := serveDNSExit(ctx, id, rt.dnsLinks.version, d.ready, func() int {
		if !managedGrant(id) {
			return 0
		}
		return d.exit
	})
	if err != nil {
		return 503, "grantDNS"
	}
	d.listener = l
	if !managedGrant(id) {
		return 503, "leaseLost"
	}
	d.ingress.graph.Store(&tunGraph{id: id, epoch: rt.generation})
	d.stopped = make(chan struct{})
	rt.daily, rt.tunSession = d, id
	go func() {
		d.watch(ctx, id, lost)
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
