package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"reflect"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	mdns "github.com/metacubex/mihomo/dns"
	lc "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/tunnel"
	tun "github.com/metacubex/sing-tun"
	"github.com/miekg/dns"
	"go.yaml.in/yaml/v3"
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
	// Keep only the accepted preferences across proxy graph changes.
	settings *dnsConfig
	revision uint64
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
	if d.revision == 0 {
		d.settings = cmd.Config
	}
	engine := d.newResolver(session, cmd.Version, *cmd.Network, cmd.Routes, rt.dnsLinks.proxies)
	session.policy.Store(engine)
	close(d.ready)
	return 204
}

func (d *dailyAttachment) newResolver(session *sessionDNS, version string, network dnsNetwork, routes map[string]string, proxies map[string]C.Proxy) *dnsEngine {
	cfg := *d.settings
	cfg.Version, cfg.Network, cfg.Routes = version, network, routes
	cfg.pool, cfg.proxies = &dohPool{}, proxies
	engine := newDNS()
	cfg.egress = &dnsExit{index: d.exit, valid: func() bool {
		return session.policy.Load() == engine && session.lifetime.Err() == nil
	}}
	engine.install(&cfg)
	return engine
}

func retireSessionDNS() {
	if s := dailyResolver.current.Load(); s != nil {
		if e := s.policy.Swap(nil); e != nil {
			e.pending.cancel()
			e.cfg.pool.close()
		}
	}
}

type tunDNSCommand struct {
	Session, Version, Op string
	After                uint64
	Revision             uint64
	Config               *dnsConfig
}

type tunDNSStats struct {
	dnsResult
	Cursor, Revision uint64
	Recording        bool
}

// Serialize only the snapshot with graph retirement. Never use the DNS
// subprocess protocol here: the managed listener owns an in-process engine.
func (rt *localRuntime) tunDNSCommand(ctx context.Context, cmd tunDNSCommand) (tunDNSStats, int) {
	if cmd.Op == "update" {
		rt.gate.Lock()
		defer rt.gate.Unlock()
	} else {
		rt.gate.RLock()
		defer rt.gate.RUnlock()
	}
	session := dailyResolver.current.Load()
	if !rt.ready.Load() || rt.daily == nil || session == nil || cmd.Session != rt.tunSession ||
		cmd.Version == "" || cmd.Version != rt.dnsLinks.version || !managedGrant(cmd.Session) {
		return tunDNSStats{}, http.StatusConflict
	}
	e := session.policy.Load()
	if e == nil {
		return tunDNSStats{}, http.StatusConflict
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if ctx.Err() != nil || !e.cfg.egress.current() || cmd.After > e.cursor {
		return tunDNSStats{}, http.StatusConflict
	}
	if (cmd.Op == "update") != (cmd.Config != nil) {
		return tunDNSStats{}, http.StatusBadRequest
	}
	switch cmd.Op {
	case "stats":
	case "clear":
		e.clearLocked()
	case "update":
		d := rt.daily
		if cmd.Revision <= d.revision {
			return tunDNSStats{}, http.StatusConflict
		}
		if cmd.Config.Capacity < 32 || cmd.Config.Capacity > 65536 || cmd.Config.TTL < 0 || cmd.Config.TTL > 604800 {
			return tunDNSStats{}, http.StatusBadRequest
		}
		previous := *d.settings
		previous.Record = cmd.Config.Record
		d.settings, d.revision = cmd.Config, cmd.Revision
		if reflect.DeepEqual(previous, *cmd.Config) {
			// Recording preferences do not invalidate live queries or cache.
			e.recordLocked(cmd.Config.Record)
		} else {
			// Publish one immutable policy. dnsGuard compares engine identity
			// across a lookup, including same-graph DNS-only edits.
			next := d.newResolver(session, cmd.Version, e.cfg.Network, e.cfg.Routes, e.cfg.proxies)
			next.queries, next.hits, next.cursor = e.queries, e.hits, e.cursor
			if next.recording {
				next.entries = e.entries
			}
			session.policy.Store(next)
			e.pending.cancel()
			e.cfg.pool.close()
		}
		return tunDNSStats{dnsResult: dnsResult{OK: true}, Revision: d.revision, Recording: cmd.Config.Record}, http.StatusOK
	case "erase":
		e.recordEpoch++
		e.entries = nil
	default:
		return tunDNSStats{}, http.StatusBadRequest
	}
	// Only acknowledge previously delivered entries. A lost response can be
	// read again with the same cursor. The engine bounds the backlog to 512.
	skip := len(e.entries) - min(len(e.entries), int(e.cursor-cmd.After))
	clear(e.entries[:skip])
	e.entries = e.entries[skip:]
	return tunDNSStats{
		dnsResult: dnsResult{Count: e.queries, Hits: e.hits, Size: len(e.cache), Records: slices.Clone(e.entries), OK: true},
		Cursor:    e.cursor, Revision: rt.daily.revision, Recording: e.recording,
	}, http.StatusOK
}

// Snapshot the installed resolver, including its verified physical interface
// and live adapters. Never hold the graph lock across a network operation.
func (rt *localRuntime) probeSnapshot(id, version string, revision uint64) (dnsConfig, context.Context, uint64) {
	rt.gate.RLock()
	defer rt.gate.RUnlock()
	session := dailyResolver.current.Load()
	if !rt.ready.Load() || rt.daily == nil || session == nil || id != rt.tunSession ||
		version == "" || version != rt.dnsLinks.version || revision != rt.daily.revision || !managedGrant(id) {
		return dnsConfig{}, nil, 0
	}
	e := session.policy.Load()
	if e == nil {
		return dnsConfig{}, nil, 0
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	cfg := *e.cfg
	cfg.pool = nil
	return cfg, e.pending.Context, rt.generation
}

func (rt *localRuntime) probeTUNDNS(w http.ResponseWriter, r *http.Request) {
	var input struct {
		Session, Version, Proxy string
		Revision                uint64
		Query                   dnsCommand
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 2*maxConfig))
	if decoder.Decode(&input) != nil || decoder.Decode(&struct{}{}) != io.EOF {
		w.WriteHeader(400)
		return
	}
	q := input.Query
	web := q.Op == "https"
	if _, valid := dns.IsDomainName(q.Domain); !valid || !strings.Contains(q.Domain, ".") || strings.ContainsAny(q.Domain, " /\\\r\n") ||
		(web && input.Proxy != "") || (!web && ((q.Op != "measure" && q.Op != "probe") || len(q.Tests) == 0 || len(q.Tests) > 32)) {
		w.WriteHeader(400)
		return
	}
	// Without TUN only rule-routed HTTPS belongs in the live core.
	// Standalone DNS and direct verification use a short-lived worker.
	if web && q.Follow && input.Session == "" && input.Revision == 0 {
		ctx, cancel := context.WithCancel(r.Context())
		defer cancel()
		rt.gate.Lock()
		if !rt.ready.Load() || rt.delayOnly || rt.tunSession != "" || rt.daily != nil ||
			input.Version == "" || input.Version != rt.dnsLinks.version {
			rt.gate.Unlock()
			w.WriteHeader(409)
			return
		}
		generation := rt.generation
		if rt.measurements == nil {
			rt.measurements = make(map[context.Context]context.CancelFunc)
		}
		rt.measurements[ctx] = cancel
		rt.gate.Unlock()
		q.Config.Network = q.Network
		result := q.verifyHTTPS(ctx, rt, generation)
		rt.gate.Lock()
		delete(rt.measurements, ctx)
		current := rt.ready.Load() && rt.generation == generation && rt.tunSession == "" && ctx.Err() == nil
		rt.gate.Unlock()
		if !current {
			w.WriteHeader(409)
			return
		}
		_ = json.NewEncoder(w).Encode(result)
		return
	}
	cfg, pending, generation := rt.probeSnapshot(input.Session, input.Version, input.Revision)
	if pending == nil || pending.Err() != nil || !cfg.currentVersion() {
		w.WriteHeader(409)
		return
	}
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	stop := context.AfterFunc(pending, cancel)
	defer stop()
	// A Hosts editor can preview a draft without publishing it.
	if q.Config.Hosts != nil {
		cfg.Hosts = q.Config.Hosts
	}
	if input.Proxy != "" {
		route := q.Tests[0].Route
		if q.Op != "measure" || len(q.Tests) != 1 || route == "" || route == "main" || route == "direct" || cfg.Routes[route] != "" {
			w.WriteHeader(400)
			return
		}
		var doc yaml.Node
		var items []map[string]any
		if yaml.Unmarshal([]byte(input.Proxy), &doc) != nil || len(doc.Content) != 1 ||
			!safeTree(doc.Content[0], 0) || !safeProxies(doc.Content[0]) || len(doc.Content[0].Content) != 1 ||
			doc.Decode(&items) != nil || len(items) != 1 || items[0]["dialer-proxy"] != nil || items[0]["name"] == "direct" {
			w.WriteHeader(400)
			return
		}
		// Only independent source nodes are candidates. Never resolve a
		// temporary adapter's dependencies against the running graph.
		proxy, err := adapter.ParseProxy(items[0], adapter.WithTunnelForAPI(tunnel.Tunnel))
		if err != nil {
			w.WriteHeader(400)
			return
		}
		defer proxy.Close()
		cfg.proxies = map[string]C.Proxy{proxy.Name(): proxy}
		cfg.Routes = map[string]string{route: proxy.Name()}
	}
	q.Config = cfg
	var result dnsResult
	if web {
		var router *localRuntime
		if q.Follow {
			router = rt
		}
		result = q.verifyHTTPS(ctx, router, generation)
	} else if q.Op == "measure" {
		result = q.measureContext(ctx)
	} else {
		result = dnsResult{OK: true, Records: q.probeContext(ctx)}
	}
	if ctx.Err() != nil || pending.Err() != nil || !cfg.currentVersion() || !managedGrant(input.Session) {
		w.WriteHeader(409)
		return
	}
	_ = json.NewEncoder(w).Encode(result)
}
