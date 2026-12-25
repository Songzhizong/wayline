package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"sync"
	"sync/atomic"
	"syscall"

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
)

const maxConfig = 16 << 20
const loopback = "127.0.0.1"

type ports struct{ HTTP, SOCKS, Mixed int }
type runtimePlan struct {
	*config.Config
	fixed        [32]byte
	restartOnly  bool
	country      bool
	processRules bool
}
type localRuntime struct {
	C.Tunnel
	delayOnly    bool
	tunSession   string
	dynamic      bool
	daily        *dailyAttachment
	gate         sync.RWMutex
	ready        atomic.Bool
	delays       chan struct{}
	measurements map[context.Context]context.CancelFunc // guarded by gate
	services     chan struct{}
	generation   uint64
	dnsLinks     dnsRelays
	source       []byte
	active       *runtimePlan
	ports        ports
	listeners    []io.Closer
	events       eventLog
	peers        peerLookups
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
	if g.AllowLan || g.Tun.Enable || g.Mode != tunnel.Rule || cfg.DNS.Enable || cfg.NTP.Enable || len(cfg.Listeners) != 0 || len(cfg.Tunnels) != 0 {
		return nil, ports{}, "unsafe_runtime"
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
	g.BindAddress = loopback
	g.LanAllowedIPs = []netip.Prefix{netip.MustParsePrefix("127.0.0.1/32")}
	g.SkipAuthPrefixes = nil
	return cfg, p, ""
}

func closeProviders(cfg *runtimePlan) {
	for _, provider := range cfg.Providers {
		if c, ok := provider.(io.Closer); ok {
			_ = c.Close()
		}
	}
}

// Full ApplyConfig rewrites global resolver and logging state concurrently
// with established connections. Use only the locked graph APIs after boot.
// By-name dialers consult the live proxy map outside the match lock, so a
// graph containing one must be retired by stopping the entire process.
func (rt *localRuntime) replace(cfg *runtimePlan) int {
	if rt.tunSession != "" || rt.active.restartOnly || cfg.restartOnly || cfg.fixed != rt.active.fixed {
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
	cfg.observeServices()
	if err := rt.dnsLinks.rotate(cfg.Proxies); err != nil {
		closeProviders(cfg)
		return 409
	}
	// Abort outstanding manual tests before the new graph becomes visible.
	// A rejected replacement must leave the live samples alone.
	for _, cancel := range rt.measurements {
		cancel()
	}
	// Each swap is locked by mihomo, but the two swaps are not atomic
	// together. A worker already queued must never see old rules with new
	// names (a missing adapter can fall through to DIRECT).
	tunnel.UpdateRules([]C.Rule{rules.NewMatch("REJECT")}, nil, nil)
	rt.peers.install(cfg)
	cfg.guardDNS(rt.dnsLinks.version)
	tunnel.UpdateProxies(cfg.Proxies, cfg.Providers)
	tunnel.UpdateRules(cfg.Rules, cfg.SubRules, cfg.RuleProviders)
	closeProviders(rt.active)
	rt.active = cfg
	rt.generation++
	return 204
}

// v1.19.35 indexes UDP NAT entries by packet.LocalAddr().String() alone.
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
	rt.peers.pending.Store(m, struct{}{})
	defer rt.peers.pending.Delete(m)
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

func (rt *localRuntime) bind() bool {
	// Keep the authenticator immutable across reloads. The executor writes
	// authStore.Default even if the users are unchanged.
	store := authStore.NewAuthStore(auth.NewAuthenticator(rt.active.Users))
	for _, port := range []int{rt.ports.HTTP, rt.ports.SOCKS, rt.ports.Mixed} {
		if port == 0 {
			continue
		}
		addr := fmt.Sprintf("%s:%d", loopback, port)
		cfg := LC.AuthServer{Enable: true, Listen: addr, AuthStore: store}
		var tcp, udp io.Closer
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
			return false
		}
		rt.listeners = append(rt.listeners, tcp)
		if port == rt.ports.HTTP {
			continue
		}
		if len(rt.active.Users) == 0 {
			udp, err = socks.NewUDP(addr, rt)
		} else {
			// Upstream ASSOCIATE advertises the TCP listener's address but
			// the UDP path does not check authentication. Reserve the port
			// so no other process can receive those datagrams. Never forward.
			udp, err = net.ListenPacket("udp4", addr)
		}
		if err != nil {
			return false
		}
		rt.listeners = append(rt.listeners, udp)
	}
	return true
}

const workspaceID = `[A-Fa-f0-9]{8}(-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}$`

var swiftWorkspace = regexp.MustCompile(`^/private/tmp/wl-` + workspaceID)
var swiftLinks = regexp.MustCompile(`^/private/tmp/wld-` + workspaceID)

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

func serveCore(out *json.Encoder, delayOnly bool) string {
	dir, err := os.Getwd()
	if err != nil {
		return "workspace_failed"
	}
	info, err := os.Stat(".")
	if err != nil || info.Mode().Perm() != 0700 || int(info.Sys().(*syscall.Stat_t).Uid) != os.Getuid() || os.Geteuid() == 0 {
		return "workspace_failed"
	}
	syscall.Umask(0077)
	C.SetHomeDir(dir)
	C.Version = moduleVersion()
	if C.Version != "v1.19.35" {
		return "unsupported_core"
	}
	parent := os.Getppid()
	if parent <= 1 {
		return "parent_missing"
	}
	if _, err := os.Lstat("cache.db"); !os.IsNotExist(err) {
		return "workspace_failed"
	}
	defer orphanCleanup(dir, info, parent)()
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
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	defer signal.Stop(sig)
	done := make(chan struct{})
	go func() { var b [1]byte; _, _ = os.Stdin.Read(b[:]); close(done) }()
	rt := &localRuntime{Tunnel: tunnel.Tunnel, delayOnly: delayOnly, source: buf,
		delays: make(chan struct{}, 64), services: make(chan struct{}, 6)}
	cfg, p, code := runtimeConfigWithLogs(buf, &rt.events)
	if code != "" {
		return code
	}
	select {
	case <-done:
		return "parent_missing"
	case <-sig:
		return ""
	default:
	}
	// runtimeConfig has already cleared all executor listeners. A probe
	// owns no inbound sockets, even if the configured ports are occupied.
	if delayOnly {
		p = ports{}
		instrumentRelays(cfg.Proxies)
	}
	rt.ports = p
	unsubscribe := rt.events.subscribe()
	defer unsubscribe()
	if !delayOnly {
		cfg.observeServices()
		rt.peers.lookup = localTCPPeer
		rt.peers.install(cfg)
	}
	// ApplyConfig resets all global resolvers before calling Initial, which
	// can start native health checks immediately. Defer only proxy provider
	// initialization until the final resolver set has been installed.
	linked := !delayOnly && os.Getenv("WAYLINE_DNS_DIR") != ""
	nodeOnly := delayOnly && os.Getenv("WAYLINE_NODE_DNS_SOCKET") != ""
	if err := rt.dnsLinks.rotate(cfg.Proxies); err != nil {
		return "controller_failed"
	}
	defer rt.dnsLinks.close()
	if linked {
		cfg.guardDNS(rt.dnsLinks.version)
	}
	bootstrap := *cfg.Config
	if linked || nodeOnly {
		bootstrap.Providers = nil
	}
	executor.ApplyConfig(&bootstrap, true)
	defer executor.Shutdown()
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
	if linked || nodeOnly {
		tunnel.UpdateProxies(cfg.Proxies, cfg.Providers)
		for _, provider := range cfg.Providers {
			if err := provider.Initial(); err != nil {
				closeProviders(cfg)
				return "controller_failed"
			}
		}
	}
	defer func() {
		for _, l := range rt.listeners {
			_ = l.Close()
		}
	}()
	if !delayOnly && (!rt.bind() || !rt.probe()) {
		return "listener_failed"
	}
	if !delayOnly {
		rt.events.record("listeners_ready")
	}
	rt.dynamic = linked && grant == "" && len(os.Args) == 2 && os.Args[1] == "run"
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
		rt.unmountDaily()
		rt.gate.Unlock()
	}()
	select {
	case <-done:
		return "parent_missing"
	case <-sig:
		return ""
	default:
	}
	ready := map[string]string{"event": "ready", "version": C.Version}
	var lost, dnsLost <-chan struct{}
	if grant != "" {
		target := rt.attach(grant)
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
	select {
	case <-sig:
	case <-lost:
	case <-dnsLost:
	case <-done:
	}
	return ""
}
