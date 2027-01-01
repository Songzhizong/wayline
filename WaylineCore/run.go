package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/component/auth"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	authStore "github.com/metacubex/mihomo/listener/auth"
	LC "github.com/metacubex/mihomo/listener/config"
	httpProxy "github.com/metacubex/mihomo/listener/http"
	"github.com/metacubex/mihomo/listener/mixed"
	"github.com/metacubex/mihomo/listener/socks"
	"github.com/metacubex/mihomo/log"
	rules "github.com/metacubex/mihomo/rules/common"
	"github.com/metacubex/mihomo/tunnel"
	"golang.org/x/sys/unix"
)

const _ = tunnel.WaylineTCPDialTimeout
const serviceCapacity = 64 + 64 // One selection batch plus one overview batch.
const maxConfig = 16 << 20
const loopback = "127.0.0.1"

type ports struct{ HTTP, SOCKS, Mixed int }
type runtimePlan struct {
	dials *eventLog
	*config.Config
	fixed         [32]byte
	preview       bool
	ruleSources   map[string]*scopedVehicle
	external      map[string]*scopedVehicle
	choiceMu      sync.Mutex // serialize provider publication with controller choices
	choices       map[string]string
	defaults      map[string]string
	resets        map[string]string
	requiredExits []string
	restartOnly   bool
	country       bool
}
type localRuntime struct {
	C.Tunnel
	traffic      *trafficWindow
	delayOnly    bool
	tunSession   string
	dynamic      bool
	managed      bool
	daily        *dailyAttachment
	gate         sync.RWMutex
	ready        atomic.Bool
	delays       chan struct{}
	measurements map[context.Context]context.CancelFunc // guarded by gate
	services     chan struct{}
	generation   uint64
	dnsLinks     dnsRelays
	active       *runtimePlan
	ports        ports
	listeners    []io.Closer
	events       eventLog
}

func runtimeConfig(data []byte) (*runtimePlan, ports, string) {
	return runtimeConfigWithLogs(data, nil)
}

func runtimeConfigWithLogs(data []byte, events *eventLog) (*runtimePlan, ports, string) {
	cfg := new(runtimePlan)
	if len(data) == 0 || len(data) > maxConfig {
		return nil, ports{}, "invalid_input"
	}
	if d := checkedConfigWithLogs(data, cfg, nil, events); d != nil {
		return nil, ports{}, d.Code
	}
	g := cfg.General
	if g.Tun.Enable || g.Mode != tunnel.Rule || cfg.DNS.Enable || cfg.NTP.Enable || len(cfg.Listeners) != 0 || len(cfg.Tunnels) != 0 {
		return nil, ports{}, "unsafe_runtime"
	}
	if !g.AllowLan {
		g.BindAddress = loopback
		cfg.Users = nil
	} else if len(cfg.Users) != 0 {
		// Mihomo applies these native skip-auth-prefixes to the peer address.
		g.SkipAuthPrefixes = []netip.Prefix{netip.MustParsePrefix("127.0.0.0/8"), netip.MustParsePrefix("::1/128")}
	}
	for _, user := range cfg.Users {
		if user.User == "" || user.Pass == "" || len(user.User) > 255 || len(user.Pass) > 255 {
			return nil, ports{}, "invalid_authentication"
		}
	}
	p := ports{g.Port, g.SocksPort, g.MixedPort}
	seen := map[int]bool{}
	for _, port := range []int{p.HTTP, p.SOCKS, p.Mixed} {
		if port == 0 {
			continue
		}
		if port < 1 || port > 65535 || seen[port] {
			return nil, ports{}, "invalid_port"
		}
		seen[port] = true
	}
	if len(seen) == 0 {
		return nil, ports{}, "listener_required"
	}
	cfg.Profile.StoreSelected = false
	cfg.Profile.StoreFakeIP = false
	g.LogLevel = log.SILENT
	// The host owns the three listener pairs. Apply the rest of the graph
	// through the same official executor used by mihomo.
	g.Port, g.SocksPort, g.MixedPort = 0, 0, 0
	return cfg, p, ""
}

func closeProviders(cfg *runtimePlan) {
	for _, p := range cfg.RuleProviders {
		if c, ok := p.(io.Closer); ok {
			_ = c.Close()
		}
	}
	for _, provider := range cfg.Providers {
		if c, ok := provider.(io.Closer); ok {
			_ = c.Close()
		}
	}
}

// Both a member change and a full graph swap invalidate DNS routing,
// outstanding probes and the previous UDP epoch. Called under rt.gate.
func (rt *localRuntime) beginGraphChange(cfg *runtimePlan) bool {
	if err := rt.dnsLinks.rotate(cfg.Proxies); err != nil {
		return false
	}
	rt.retireTUNGraph()
	// Abort outstanding manual tests before the new graph becomes visible.
	// A rejected replacement must leave the live samples alone.
	for _, cancel := range rt.measurements {
		cancel()
	}
	return true
}

// Full ApplyConfig rewrites global resolver and logging state concurrently
// with established connections. Use only the locked graph APIs after boot.
// By-name dialers consult the live proxy map outside the match lock, so a
// graph containing one must be retired by stopping the entire process.
func (rt *localRuntime) replace(cfg *runtimePlan) int {
	if rt.active.restartOnly || cfg.restartOnly || cfg.fixed != rt.active.fixed {
		return 409
	}
	// Only inline and compatible providers pass admission. Initialize before
	// publication so a failure leaves the previous graph untouched.
	for _, provider := range cfg.RuleProviders {
		if provider.Initial() != nil {
			closeProviders(cfg)
			return 400
		}
	}
	for _, provider := range cfg.Providers {
		if provider.Initial() != nil {
			closeProviders(cfg)
			return 400
		}
	}
	if cfg.applyChoices() != "" {
		closeProviders(cfg)
		return 400
	}
	cfg.dials = &rt.events
	cfg.observeServices()
	if !rt.permitsTUNReload(cfg) || !rt.beginGraphChange(cfg) {
		closeProviders(cfg)
		return 409
	}
	// Each swap is locked by mihomo, but the two swaps are not atomic
	// together. A worker already queued must never see old rules with new
	// names (a missing adapter can fall through to DIRECT).
	tunnel.UpdateRules([]C.Rule{rules.NewMatch("REJECT")}, nil, nil)
	cfg.guardDNS(rt.dnsLinks.version)
	tunnel.UpdateProxies(cfg.Proxies, cfg.Providers)
	tunnel.UpdateRules(cfg.Rules, cfg.SubRules, cfg.RuleProviders)
	closeProviders(rt.active)
	rt.active = cfg
	rt.generation++
	rt.advanceTUNGraph()
	return 204
}

// v1.19.36 indexes UDP NAT entries by packet.LocalAddr().String() alone.
// Metadata already holds the original peer for process lookup. Only namespace
// the NAT key; all matching, dialing and replies still go through mihomo.
type scopedAddr struct {
	net.Addr
	key string
}

func (a scopedAddr) String() string { return a.key }

type scopedPacket struct {
	C.UDPPacket
	addr  scopedAddr
	owner *localRuntime
	epoch uint64
}

func (p scopedPacket) LocalAddr() net.Addr { return p.addr }

// The upstream NAT entry can outlive its selection. A delayed response
// must not reach a client that already switched to the new route.
func (p scopedPacket) WriteBack(data []byte, addr net.Addr) (int, error) {
	rt := p.owner
	rt.gate.RLock()
	defer rt.gate.RUnlock()
	if !rt.ready.Load() || rt.generation != p.epoch {
		return 0, net.ErrClosed
	}
	return p.UDPPacket.WriteBack(data, addr)
}

func (rt *localRuntime) HandleTCPConn(conn net.Conn, m *C.Metadata) {
	if !rt.ready.Load() {
		_ = conn.Close()
		return
	}
	if m.Type != C.INNER {
		d := new(dialTrace)
		rt.events.pending.Store(m, d)
		defer rt.events.finishDial(m, d)
	}
	rt.Tunnel.HandleTCPConn(conn, m)
}

func (rt *localRuntime) HandleUDPPacket(p C.UDPPacket, m *C.Metadata) {
	rt.gate.RLock()
	defer rt.gate.RUnlock()
	if !rt.ready.Load() {
		p.Drop()
		return
	}
	rt.Tunnel.HandleUDPPacket(rt.scopePacket(p, m), m)
}

func (rt *localRuntime) scopePacket(p C.UDPPacket, m *C.Metadata) scopedPacket {
	return scopedPacket{p, packetAddr(p, m, rt.generation), rt, rt.generation}
}

func packetAddr(p C.UDPPacket, m *C.Metadata, epoch uint64) scopedAddr {
	src := p.LocalAddr()
	key := fmt.Sprintf("%d/%d/%s/%s/%d/%q", epoch, m.InPort, src, m.DstIP, m.DstPort, m.Host)
	return scopedAddr{src, key}
}

func listenerFailure(port int, err error) string {
	if errors.Is(err, syscall.EADDRINUSE) {
		return "port_occupied:" + strconv.Itoa(port)
	}
	return "listener_failed"
}

func (rt *localRuntime) bind() string {
	// Keep the authenticator immutable across reloads. The executor writes
	// authStore.Default even if the users are unchanged.
	store := authStore.NewAuthStore(auth.NewAuthenticator(rt.active.Users))
	host := loopback
	if rt.active.General.AllowLan {
		host = "" // Mihomo wildcard listener.
	}
	for _, port := range []int{rt.ports.HTTP, rt.ports.SOCKS, rt.ports.Mixed} {
		if port == 0 {
			continue
		}
		if rt.active.General.AllowLan {
			// On macOS a wildcard TCP bind can coexist with a more specific
			// listener. Check our local endpoint after retiring the old Core,
			// before the readiness probe could reach another process.
			local, err := net.Listen("tcp4", net.JoinHostPort(loopback, strconv.Itoa(port)))
			if err != nil {
				return listenerFailure(port, err)
			}
			_ = local.Close()
		}
		addr := net.JoinHostPort(host, strconv.Itoa(port))
		cfg := LC.AuthServer{Enable: true, Listen: addr, AuthStore: store}
		var tcp io.Closer
		var err error
		switch port {
		case rt.ports.HTTP:
			tcp, err = httpProxy.NewWithConfig(cfg, inbound.NewListenConfig(), rt)
		case rt.ports.SOCKS:
			tcp, err = socks.NewWithConfig(cfg, inbound.NewListenConfig(), rt)
		case rt.ports.Mixed:
			tcp, err = mixed.NewWithConfig(cfg, inbound.NewListenConfig(), rt)
		}
		if err != nil {
			return listenerFailure(port, err)
		}
		rt.listeners = append(rt.listeners, tcp)
		if port == rt.ports.HTTP {
			continue
		}
		// SOCKS UDP has no credentials. Keep native UDP on loopback when
		// the shared TCP listener requires a LAN login. TUN is independent.
		udpAddr := addr
		if len(rt.active.Users) != 0 {
			udpAddr = net.JoinHostPort(loopback, strconv.Itoa(port))
		}
		udp, err := socks.NewUDP(udpAddr, rt)
		if err != nil {
			return listenerFailure(port, err)
		}
		rt.listeners = append(rt.listeners, udp)
	}
	return ""
}

const workspaceID = `[A-Fa-f0-9]{8}(-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}$`

var swiftWorkspace = regexp.MustCompile(`^/private/tmp/wl-` + workspaceID)
var swiftLinks = regexp.MustCompile(`^/private/tmp/wld-` + workspaceID)

const managedCommand = "run-managed-v1"

// Set once, before reading the first configuration or starting any listeners.
// Helper authenticates the app over XPC. Its child is the only process writing
// Core files, under the protected directory created for that app instance.
type managedSession struct {
	root        string
	app, helper int
	uid         uint32
	start       unix.Timeval
}

var supervised *managedSession

func managedRoot(links string) string {
	if !swiftLinks.MatchString(links) {
		return ""
	}
	return "/private/var/run/wl-" + strings.TrimPrefix(links, "/private/tmp/wld-")
}

func ownedDirectory(path string, uid uint32, perm os.FileMode) bool {
	f, err := os.Lstat(path)
	return err == nil && f.IsDir() && f.Mode().Perm() == perm && f.Sys().(*syscall.Stat_t).Uid == uid
}

func (s *managedSession) alive() bool {
	if os.Getppid() != s.helper {
		return false
	}
	app, err := unix.SysctlKinfoProc("kern.proc.pid", s.app)
	return err == nil && app.Proc.P_starttime == s.start && app.Eproc.Ucred.Uid == s.uid && app.Proc.P_stat != 5
}

func startManaged(dir string, parent int) (*managedSession, error) {
	links := os.Getenv("WAYLINE_DNS_DIR")
	root := managedRoot(links)
	pid, e1 := strconv.Atoi(os.Getenv("WAYLINE_APP_PID"))
	uid, e2 := strconv.ParseUint(os.Getenv("WAYLINE_APP_UID"), 10, 32)
	if e1 != nil || e2 != nil || uid < 501 || pid <= 1 || parent <= 1 || os.Getuid() != 0 || os.Geteuid() != 0 ||
		root == "" || dir != root+"/private" || !ownedDirectory(root, 0, 0711) ||
		!ownedDirectory(dir, 0, 0700) || !ownedDirectory(links, uint32(uid), 0700) {
		return nil, unavailable
	}
	app, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
	if err != nil || app.Eproc.Ucred.Uid != uint32(uid) {
		return nil, unavailable
	}
	s := &managedSession{root, pid, parent, uint32(uid), app.Proc.P_starttime}
	// DNS may already be running when the user starts the local proxy.
	// Publish the root peer in a namespace that the app cannot replace.
	if !s.alive() || s.newDNSLink("peer", fmt.Sprintf("%d:%d", pid, os.Getpid())) != nil {
		return nil, unavailable
	}
	return s, nil
}

func managedGrant(id string) bool {
	if supervised == nil || !singleTargetID.MatchString(id) {
		return false
	}
	grant, err := os.Readlink(supervised.root + "/grant")
	return err == nil && grant == id && os.Getppid() == supervised.helper
}

func beginManagedMount(id string) bool {
	if !managedGrant(id) || os.Symlink(id, supervised.root+"/mounted") != nil {
		return false
	}
	// A simultaneous lease stop must either see the marker or precede this check.
	if !managedGrant(id) {
		endManagedMount(id)
		return false
	}
	return true
}

func endManagedMount(id string) {
	if supervised != nil {
		path := supervised.root + "/mounted"
		if current, err := os.Readlink(path); err == nil && current == id {
			_ = os.Remove(path)
		}
	}
}

// A lost Helper cannot rely on application-side pipe shutdown. Allow a
// short graceful close, then exit even if the graph or a listener is stuck.
func (s *managedSession) supervise() <-chan struct{} {
	gone := make(chan struct{})
	go func() {
		for s.alive() {
			time.Sleep(500 * time.Millisecond)
		}
		close(gone)
		time.Sleep(3 * time.Second)
		os.Exit(1)
	}()
	return gone
}

// Normally the supervisor owns cleanup. If it died, remove only the known
// disposable cache under the same private directory and then try rmdir.
func removeOrphan(dir string, info, copyInfo os.FileInfo, parent int) {
	if os.Getppid() == parent || !swiftWorkspace.MatchString(dir) {
		return
	}
	now, err := os.Lstat(dir)
	if err != nil || !os.SameFile(info, now) || now.Mode().Perm() != 0700 || int(now.Sys().(*syscall.Stat_t).Uid) != os.Getuid() {
		return
	}
	if file, err := os.Lstat("WaylineCore"); err == nil && file.Mode().IsRegular() && copyInfo != nil && os.SameFile(file, copyInfo) {
		_ = os.Remove("WaylineCore")
	}
	for _, name := range []string{"cache.db", "geoip.metadb", "country.snapshot"} {
		if file, err := os.Lstat(name); err == nil && file.Mode().IsRegular() && int(file.Sys().(*syscall.Stat_t).Uid) == os.Getuid() {
			_ = os.Remove(name)
		}
	}
	_ = syscall.Rmdir(dir)
}

func orphanCleanup(dir string, info os.FileInfo, parent int) func() {
	var copyInfo os.FileInfo
	if exe, err := os.Executable(); err == nil {
		if canonical, err := filepath.EvalSymlinks(exe); err == nil && canonical == filepath.Join(dir, "WaylineCore") {
			copyInfo, _ = os.Lstat(canonical)
		}
	}
	links := os.Getenv("WAYLINE_DNS_DIR")
	var original os.FileInfo
	if os.Getenv("WAYLINE_TUN_SESSION") != "" && swiftLinks.MatchString(links) {
		original, _ = os.Lstat(links)
	}
	return func() {
		removeOrphan(dir, info, copyInfo, parent)
		// Both children try after closing their own sockets. Only the last
		// can remove the empty, per-app directory after a parent crash.
		if original != nil && os.Getppid() != parent {
			if now, err := os.Lstat(links); err == nil && os.SameFile(original, now) {
				_ = syscall.Rmdir(links)
			}
		}
	}
}

func (rt *localRuntime) serveCore(out *json.Encoder, delayOnly bool) string {
	dir, err := os.Getwd()
	if err != nil {
		return "workspace_failed"
	}
	info, err := os.Stat(".")
	if err != nil || info.Mode().Perm() != 0700 || int(info.Sys().(*syscall.Stat_t).Uid) != os.Getuid() || os.Geteuid() != os.Getuid() {
		return "workspace_failed"
	}
	managed := len(os.Args) == 2 && os.Args[1] == managedCommand
	if managed != (os.Geteuid() == 0) || (managed && delayOnly) {
		return "workspace_failed"
	}
	syscall.Umask(0077)
	C.SetHomeDir(dir)
	C.Version = moduleVersion()
	if C.Version != "v1.19.36" {
		return "unsupported_core"
	}
	parent := os.Getppid()
	if parent <= 1 {
		return "parent_missing"
	}
	if _, err := os.Lstat("cache.db"); !os.IsNotExist(err) {
		return "workspace_failed"
	}
	var gone <-chan struct{}
	var startup *time.Timer
	if managed {
		supervised, err = startManaged(dir, parent)
		if err != nil {
			return "workspace_failed"
		}
		defer os.Remove(supervised.root + "/peer")
		gone = supervised.supervise()
		// Proxy and rule downloads can each use the native 20 second deadline.
		startup = time.AfterFunc(55*time.Second, func() { os.Exit(1) })
		defer startup.Stop()
	} else {
		defer orphanCleanup(dir, info, parent)()
	}
	var grant string
	if len(os.Args) == 2 && isTUNCommand(os.Args[1]) {
		var id [36]byte
		if _, err := io.ReadFull(os.Stdin, id[:]); err != nil || delayOnly || !singleTargetID.Match(id[:]) {
			return "invalid_input"
		}
		grant = string(id[:])
	}
	if grant != os.Getenv("WAYLINE_TUN_SESSION") {
		return "invalid_input"
	}
	var n uint32
	if binary.Read(os.Stdin, binary.BigEndian, &n) != nil || n == 0 || n > maxConfig {
		return "invalid_input"
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(os.Stdin, buf); err != nil {
		return "invalid_input"
	}
	sig, stopSignals := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stopSignals()
	owner, revoke := context.WithCancel(sig)
	defer revoke()
	done := owner.Done()
	go func() {
		var b [1]byte
		_, _ = os.Stdin.Read(b[:])
		revoke()
		// A suspended service cannot escalate a stalled listener close.
		if managed {
			time.Sleep(4 * time.Second)
			os.Exit(1)
		}
	}()
	rt.Tunnel, rt.delayOnly, rt.managed = tunnel.Tunnel, delayOnly, managed
	rt.delays, rt.services = make(chan struct{}, 64), make(chan struct{}, serviceCapacity)
	cfg, p, code := runtimeConfigWithLogs(buf, &rt.events)
	if code != "" {
		return code
	}
	if sig.Err() != nil {
		return ""
	}
	if owner.Err() != nil {
		return "parent_missing"
	}
	// runtimeConfig has already cleared all executor listeners. A probe
	// owns no inbound sockets, even if the configured ports are occupied.
	if delayOnly {
		p = ports{}
	}
	instrumentRelays(cfg.Proxies)
	rt.ports = p
	unsubscribe := rt.events.subscribe()
	defer unsubscribe()
	if !delayOnly {
		cfg.dials = &rt.events
		cfg.observeServices()
	}
	// ApplyConfig resets all global resolvers before calling Initial, which
	// can start native health checks immediately. Install resolvers and
	// proxy providers before loading rules that use those exits.
	linked := !delayOnly && os.Getenv("WAYLINE_DNS_DIR") != ""
	nodeOnly := delayOnly && os.Getenv("WAYLINE_NODE_DNS_SOCKET") != ""
	if err := rt.dnsLinks.rotate(cfg.Proxies); err != nil {
		return "controller_failed"
	}
	defer rt.dnsLinks.close()
	if linked {
		cfg.guardDNS(rt.dnsLinks.version)
	}
	deferProviders := linked || nodeOnly || len(cfg.external) > 0 || len(cfg.ruleSources) > 0
	bootstrap := *cfg.Config
	if len(cfg.ruleSources) > 0 {
		bootstrap.RuleProviders = nil
	}
	if deferProviders {
		bootstrap.Providers = nil
	}
	executor.ApplyConfig(&bootstrap, true)
	defer executor.Shutdown()
	defer func() { closeProviders(rt.active) }()
	if len(cfg.ruleSources) > 0 {
		tunnel.UpdateRules(cfg.Rules, cfg.SubRules, cfg.RuleProviders)
	}
	rt.active, rt.generation = cfg, 1
	if os.Getenv("WAYLINE_DNS_DIR") != "" {
		var link *net.UnixListener
		var err error
		if delayOnly {
			// A private sibling-only dial socket, with no resolver or listener takeover.
			link, err = serveLink("dial", rt.dnsDial)
		} else {
			link, err = linkDNS(rt)
		}
		if err != nil {
			return "controller_failed"
		}
		defer link.Close()
	}
	if nodeOnly {
		resolver.ProxyServerHostResolver = linkedResolver{resolver.SystemResolver, "node"}
	}
	if deferProviders {
		tunnel.UpdateProxies(cfg.Proxies, cfg.Providers)
		// Initial can block before the main loop can call closeProviders.
		for _, v := range cfg.external {
			v.owner = owner
		}
		for _, v := range cfg.ruleSources {
			v.owner = owner
		}
		if code := cfg.startProviders(); code != "" {
			return code
		}
	} else if code := cfg.applyChoices(); code != "" {
		return code
	}
	if owner.Err() != nil {
		return "parent_missing"
	}
	defer func() {
		for _, l := range rt.listeners {
			_ = l.Close()
		}
	}()
	if !delayOnly {
		if code := rt.bind(); code != "" {
			return code
		}
		if !rt.probe() {
			return "listener_failed"
		}
		rt.events.record("listeners_ready")
	}
	rt.dynamic = linked && grant == "" && managed
	rt.tunSession = grant
	controller, err := rt.controller(parent)
	if err != nil {
		return "controller_failed"
	}
	defer func() {
		rt.ready.Store(false)
		_ = controller.Close()
		// Close interrupts sockets but does not join a running ApplyConfig.
		rt.gate.Lock()
		rt.clearTraffic()
		rt.unmountDaily()
		rt.gate.Unlock()
	}()
	if sig.Err() != nil {
		return ""
	}
	if owner.Err() != nil {
		return "parent_missing"
	}
	ready := map[string]string{"event": "ready", "version": C.Version}
	var lost, dnsLost <-chan struct{}
	if grant != "" {
		target, _ := rt.attach(grant)
		if target == nil {
			return "tun_failed"
		}
		defer target.close()
		lost = target.lost
		listener, closed, err := rt.grantDNS(target)
		if err != nil {
			return "dns_grant_failed"
		}
		defer listener.Close()
		dnsLost = closed
		ready["tunSession"] = grant
	}
	if cfg.country {
		ready["countrySHA256"] = os.Getenv("WAYLINE_COUNTRY_SHA256")
	}
	rt.ready.Store(true)
	if out.Encode(ready) != nil {
		return "output_failed"
	}
	if startup != nil {
		startup.Stop()
	}
	select {
	case <-gone:
	case <-lost:
	case <-dnsLost:
	case <-done:
	}
	return ""
}
