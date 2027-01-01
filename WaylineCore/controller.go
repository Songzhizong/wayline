package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/hub/route"
	"github.com/metacubex/mihomo/tunnel"
	"golang.org/x/sys/unix"
)

const maxNodeTimeoutSeconds = 60

var unavailable = errors.New("controller unavailable")

// Upstream's Unix server ignores secret, chmods 0666, and exposes arbitrary
// reconfiguration and upgrades. Connect privately then unlink the path before
// publishing readiness. Only our supervising process can access the facade.
func privateController() (*http.Client, error) {
	var nonce [10]byte
	rand.Read(nonce[:])
	name := fmt.Sprintf(".%x", nonce)
	route.SetEmbedMode(true)
	route.ReCreateServer(&route.Config{UnixAddr: name})

	const capacity = 4
	pool := make(chan net.Conn, capacity)
	deadline := time.Now().Add(3 * time.Second)
	for len(pool) < capacity {
		if time.Now().After(deadline) {
			return nil, unavailable
		}
		conn, err := net.DialTimeout("unix", name, 100*time.Millisecond)
		if err != nil {
			time.Sleep(10 * time.Millisecond)
			continue
		}
		if !peerPID(conn.(*net.UnixConn), os.Getpid()) {
			conn.Close()
			return nil, unavailable
		}
		pool <- conn
	}
	if os.Remove(name) != nil {
		return nil, unavailable
	}
	client := &http.Client{Timeout: 35 * time.Second, Transport: &http.Transport{
		MaxConnsPerHost: capacity, MaxIdleConnsPerHost: capacity,
		DialContext: func(context.Context, string, string) (net.Conn, error) {
			select {
			case c := <-pool:
				return c, nil
			default:
				return nil, unavailable
			}
		},
	}}
	res, err := client.Get("http://core/version")
	if err != nil {
		return nil, unavailable
	}
	defer res.Body.Close()
	if _, err := io.Copy(io.Discard, res.Body); err != nil || res.StatusCode != 200 {
		return nil, unavailable
	}
	return client, nil
}

type parentSocket struct {
	*net.UnixListener
	parent int
}

func peerPID(c *net.UnixConn, expected int) bool {
	raw, err := c.SyscallConn()
	if err != nil || expected <= 1 {
		return false
	}
	var pid int
	err = raw.Control(func(fd uintptr) { pid, _ = unix.GetsockoptInt(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERPID) })
	return err == nil && pid == expected
}

func (l parentSocket) Accept() (net.Conn, error) {
	for {
		c, err := l.AcceptUnix()
		if err != nil {
			return nil, err
		}
		if os.Getppid() == l.parent && peerPID(c, desktopParent()) && (supervised == nil || supervised.alive()) {
			return c, nil
		}
		c.Close()
	}
}

func (rt *localRuntime) controller(parent int) (*http.Server, error) {
	client, err := privateController()
	if err != nil {
		return nil, err
	}
	path := "core.sock"
	if supervised != nil {
		path = supervised.root + "/" + path
	}
	s, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, err
	}
	if err = publishSocket(path); err != nil {
		s.Close()
		return nil, err
	}
	server := &http.Server{ReadTimeout: 10 * time.Second, WriteTimeout: (maxNodeTimeoutSeconds + 5) * time.Second, IdleTimeout: 15 * time.Second, MaxHeaderBytes: 8192,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { rt.handle(client, w, r) })}
	go func() {
		if err := server.Serve(parentSocket{s, parent}); err != nil && !errors.Is(err, http.ErrServerClosed) {
			os.Exit(1)
		}
	}()
	return server, nil
}

var proxyPath = regexp.MustCompile(`^/proxies/[A-Za-z0-9_-]+$`)
var connectionPath = regexp.MustCompile(`^/connections/[A-Fa-f0-9-]+$`)

func allowedDelay(s string) bool {
	if len(s) > 4096 || strings.ContainsAny(s, "# \\") {
		return false
	}
	u, err := url.Parse(s)
	if err != nil || !validServiceURL(u) {
		return false
	}
	if u.Port() == "" {
		return true
	}
	port, err := strconv.ParseUint(u.Port(), 10, 16)
	return err == nil && port != 0
}

// A graph change cancels measurements before publishing new adapters.
// Endpoint checks borrow only the generation, without an outbound proxy.
func (rt *localRuntime) beginMeasurement(ctx context.Context, cancel context.CancelFunc, generation uint64, name string, path *measurementPath) (C.Proxy, int) {
	proxy, status := rt.registerMeasurement(ctx, cancel, generation, name, path)
	if status == http.StatusOK && !path.prepare(ctx) {
		rt.endMeasurement(ctx, generation)
		return nil, http.StatusServiceUnavailable
	}
	return proxy, status
}

func (rt *localRuntime) registerMeasurement(ctx context.Context, cancel context.CancelFunc, generation uint64, name string, path *measurementPath) (C.Proxy, int) {
	rt.gate.Lock()
	defer rt.gate.Unlock()
	if generation != rt.generation || !rt.ready.Load() || ctx.Err() != nil {
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return nil, http.StatusGatewayTimeout
		}
		return nil, http.StatusServiceUnavailable
	}
	var proxy C.Proxy
	if name != "" {
		if path != nil {
			proxy = path.nodes[name]
		} else {
			proxy = tunnel.Proxies()[name]
		}
		if proxy == nil {
			return nil, http.StatusNotFound
		}
	}
	if rt.measurements == nil {
		rt.measurements = make(map[context.Context]context.CancelFunc)
	}
	rt.measurements[ctx] = cancel
	return proxy, http.StatusOK
}

func (rt *localRuntime) endMeasurement(ctx context.Context, generation uint64) bool {
	rt.gate.Lock()
	defer rt.gate.Unlock()
	delete(rt.measurements, ctx)
	return rt.generation == generation && rt.ready.Load() && !errors.Is(ctx.Err(), context.Canceled)
}

// Measure the user-selected target through the selected outbound.
// A slow node must never hold a configuration lock or a private HTTP slot.
func (rt *localRuntime) delay(w http.ResponseWriter, r *http.Request, name string) {
	q := r.URL.Query()
	target := q.Get("url")
	ms, err := strconv.Atoi(q.Get("timeout"))
	if !allowedDelay(target) {
		w.WriteHeader(403)
		return
	}
	if err != nil || ms < 1 || ms > maxNodeTimeoutSeconds*1000 {
		w.WriteHeader(400)
		return
	}
	select {
	case rt.delays <- struct{}{}:
		defer func() { <-rt.delays }()
	default:
		w.WriteHeader(503)
		return
	}
	generation, err := strconv.ParseUint(q.Get("generation"), 10, 64)
	if err != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	var path *measurementPath
	if r.Method == http.MethodPost {
		payload, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxConfig))
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		path, err = rt.parsePath(r.Context(), name, payload)
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		defer path.close()
	}
	ctx, cancel := context.WithTimeout(r.Context(), time.Duration(ms)*time.Millisecond)
	defer cancel()
	proxy, status := rt.beginMeasurement(ctx, cancel, generation, name, path)
	if status != http.StatusOK {
		w.WriteHeader(status)
		return
	}
	// URLTest writes both overall and per-URL health, even on cancellation.
	// Give this sample its own history. The loaded adapter (including any
	// connection pool or group) is borrowed and must not be closed here.
	delay, err := adapter.NewProxy(proxy.Adapter()).URLTest(ctx, target, nil)
	var timeout net.Error
	switch {
	case !rt.endMeasurement(ctx, generation):
		w.WriteHeader(http.StatusServiceUnavailable)
	case errors.Is(ctx.Err(), context.DeadlineExceeded) || errors.Is(err, context.DeadlineExceeded) ||
		(errors.As(err, &timeout) && timeout.Timeout()):
		w.WriteHeader(http.StatusGatewayTimeout)
	case err != nil || delay == 0:
		w.WriteHeader(http.StatusBadGateway)
	default:
		_ = json.NewEncoder(w).Encode(map[string]uint16{"delay": delay})
	}
}

// A stock v1.19.36 Selector writes the selected name without synchronization.
// Never compile this live update against a tree missing the pinned fix.
const _ = outboundgroup.WaylineSelectorRevision

// A PUT changes one validated selection, never the provider graph. Preserve
// the same adapter for nested groups, health history and by-name dialers.
func (rt *localRuntime) selectMember(ctx context.Context, group, member string) int {
	if group == "GLOBAL" || member == "" || rt.active.Proxies[group] == nil {
		return 400
	}
	selector, ok := rt.active.Proxies[group].Adapter().(*outboundgroup.Selector)
	if !ok {
		return 400
	}
	rt.active.choiceMu.Lock()
	defer rt.active.choiceMu.Unlock()
	resolve := rt.active.selection(selector, member)
	if resolve == nil || rt.active.checkExits(rt.active.exitStates(), group, member) != "" {
		return 400
	}
	if !rt.ready.Load() || ctx.Err() != nil {
		return 503
	}
	if !rt.permitsTUNReload(rt.active) || !rt.beginGraphChange(rt.active) {
		return 409
	}
	if rt.active.choices == nil {
		rt.active.choices = map[string]string{}
	}
	delete(rt.active.resets, group)
	rt.active.choices[group] = member
	selector.WaylineSelect(resolve)
	if version := rt.dnsLinks.version; version != "" {
		cfg := rt.active
		rules := slices.Clone(cfg.Rules)
		for i, rule := range rules {
			if guard, ok := rule.(dnsGuard); ok {
				guard.version = version
				rules[i] = guard
			}
		}
		cfg.Rules = rules
		// DNS guards were copied. Point rematches at this generation, too.
		if tail, ok := cfg.SubRules["wl_other"]; ok {
			cfg.SubRules = maps.Clone(cfg.SubRules)
			cfg.SubRules["wl_other"] = rules[len(rules)-len(tail):]
		}
		tunnel.UpdateRules(rules, cfg.SubRules, cfg.RuleProviders)
	}
	rt.generation++
	rt.advanceTUNGraph()
	rt.events.record("selected")
	return 204
}

func (rt *localRuntime) handle(client *http.Client, w http.ResponseWriter, r *http.Request) {
	path := r.URL.Path
	w.Header().Set("Content-Type", "application/json")
	if base, ok := strings.CutSuffix(path, "/delay"); ok && (r.Method == http.MethodGet || (r.Method == http.MethodPost && !rt.delayOnly)) && proxyPath.MatchString(base) && rt.ready.Load() {
		rt.delay(w, r, strings.TrimPrefix(base, "/proxies/"))
		return
	}
	if path == "/wayline/endpoint" && r.Method == http.MethodPost {
		rt.checkEndpoint(w, r)
		return
	}
	if (path == "/wayline/probe" || path == "/wayline/compare") && r.Method == http.MethodPost {
		rt.checkService(w, r)
		return
	}
	if rt.delayOnly && (r.Method != "GET" || (path != "/version" && path != "/configs")) {
		w.WriteHeader(403)
		return
	}
	if path == "/wayline/traffic" && r.Method == http.MethodGet {
		// Keep slow readers out of the forwarding and configuration gate.
		rt.gate.RLock()
		window := rt.traffic
		rt.gate.RUnlock()
		if !rt.ready.Load() {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		window.readTraffic(w, r)
		return
	}
	if path == "/wayline/tun/dns/probe" && r.Method == http.MethodPost {
		rt.probeTUNDNS(w, r)
		return
	}
	if path == "/wayline/tun/dns/session" && r.Method == http.MethodPost {
		var cmd tunDNSCommand
		decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
		if decoder.Decode(&cmd) != nil || decoder.Decode(&struct{}{}) != io.EOF {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		data, status := rt.tunDNSCommand(r.Context(), cmd)
		if status != http.StatusOK {
			w.WriteHeader(status)
			return
		}
		// A slow reader must never hold the graph or resolver lock.
		_ = json.NewEncoder(w).Encode(data)
		return
	}
	if path == "/wayline/check" && r.Method == http.MethodPost {
		rt.checkService(w, r)
		return
	}
	var input struct {
		Payload string `json:"payload"`
	}
	var policy tunDNSPolicy
	var selection struct {
		Name string `json:"name"`
	}
	if r.Method == http.MethodPut {
		// Never stall UDP forwarding while the client is still uploading.
		var dst any = &input
		limit := int64(6*maxConfig + 64)
		if proxyPath.MatchString(path) {
			dst, limit = &selection, 4096
		} else if path == "/wayline/tun/dns" {
			dst, limit = &policy, maxConfig
		} else if path == "/wayline/traffic" || path == "/wayline/tun" || path == "/wayline/tun/stop" {
			limit = 64
		} else if path != "/configs" {
			w.WriteHeader(403)
			return
		}
		d := json.NewDecoder(http.MaxBytesReader(w, r.Body, limit))
		if dst != &policy {
			d.DisallowUnknownFields()
		}
		if d.Decode(dst) != nil || d.Decode(&struct{}{}) != io.EOF {
			w.WriteHeader(400)
			return
		}
		rt.gate.Lock()
		defer rt.gate.Unlock()
	} else {
		rt.gate.RLock()
		defer rt.gate.RUnlock()
	}
	if !rt.ready.Load() || r.Context().Err() != nil {
		w.WriteHeader(503)
		return
	}
	switch r.Method + " " + path {
	case "PUT /wayline/traffic":
		rt.resetTraffic(w, input.Payload)
		return
	case "GET /wayline/events":
		var after uint64
		if value := r.URL.Query().Get("after"); value != "" {
			n, err := strconv.ParseUint(value, 10, 64)
			if err != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			after = n
		}
		_ = json.NewEncoder(w).Encode(map[string][]coreEvent{"events": rt.events.snapshot(after)})
		return
	case "GET /wayline/selections":
		rt.active.choiceMu.Lock()
		defer rt.active.choiceMu.Unlock()
		states := rt.active.exitStates()
		if code := rt.active.checkExits(states, "", ""); code != "" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		current := make(map[string]string)
		for name, state := range states {
			if rt.active.Proxies[name].Type() == C.Selector {
				current[name] = state.Current
			}
		}
		if r.URL.Query().Get("report") == "1" {
			_ = json.NewEncoder(w).Encode(map[string]any{"current": current, "resets": rt.active.resets})
			return
		}
		_ = json.NewEncoder(w).Encode(current)
		return
	case "GET /wayline/groups":
		_ = json.NewEncoder(w).Encode(rt.active.groupStates(r.URL.Query().Get("group")))
		return
	case "GET /wayline/stats":
		_ = json.NewEncoder(w).Encode(map[string]int{"goroutines": runtime.NumGoroutine()})
		return
	case "GET /configs":
		g := executor.GetGeneral()
		_ = json.NewEncoder(w).Encode(map[string]any{
			"mode": g.Mode, "allow-lan": rt.active.General.AllowLan, "bind-address": rt.active.General.BindAddress, "tun": map[string]any{"enable": g.Tun.Enable || rt.tunSession != "", "session": rt.tunSession},
			"port": rt.ports.HTTP, "socks-port": rt.ports.SOCKS, "mixed-port": rt.ports.Mixed,
			"wayline-generation":  rt.generation,
			"wayline-resets":      rt.active.resetSnapshot(),
			"wayline-dns-version": rt.dnsLinks.version,
			"wayline-udp":         len(rt.active.Users) == 0 && (rt.ports.SOCKS != 0 || rt.ports.Mixed != 0),
		})
		return
	case "PUT /wayline/tun/dns":
		w.WriteHeader(rt.installTUNDNS(policy))
		return
	case "PUT /wayline/tun":
		status, reason := rt.mountDaily(input.Payload)
		w.WriteHeader(status)
		if reason != "" {
			_, _ = w.Write([]byte(reason))
		}
		return
	case "PUT /wayline/tun/stop":
		if !rt.dynamic || !singleTargetID.MatchString(input.Payload) || (rt.tunSession != "" && input.Payload != rt.tunSession) {
			w.WriteHeader(409)
			return
		}
		if reason := rt.unmountDaily(); reason != "" {
			w.WriteHeader(503)
			_, _ = w.Write([]byte(reason))
			return
		}
		w.WriteHeader(204)
		return
	case "PUT /configs":
		cfg, status := rt.prepare([]byte(input.Payload))
		if status != 0 {
			w.WriteHeader(status)
			return
		}
		if !rt.ready.Load() || r.Context().Err() != nil {
			w.WriteHeader(503)
			return
		}
		if status := rt.replace(cfg); status != 204 {
			w.WriteHeader(status)
			return
		}
		rt.events.record("reload")
		w.WriteHeader(204)
		return
	case "GET /version", "GET /connections", "GET /rules", "GET /proxies":
	default:
		switch {
		case r.Method == "GET" && proxyPath.MatchString(path):
		case r.Method == "PUT" && proxyPath.MatchString(path):
			w.WriteHeader(rt.selectMember(r.Context(), strings.TrimPrefix(path, "/proxies/"), selection.Name))
			return
		case r.Method == "DELETE" && connectionPath.MatchString(path):
		default:
			w.WriteHeader(403)
			return
		}
	}
	if r.Context().Err() != nil {
		return
	}
	req, err := http.NewRequest(r.Method, "http://core"+path, nil)
	if err != nil {
		w.WriteHeader(400)
		return
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := client.Do(req)
	if err != nil {
		w.WriteHeader(502)
		return
	}
	defer res.Body.Close()
	if r.Method == "DELETE" && res.StatusCode == 204 {
		rt.events.record("close")
	}
	w.WriteHeader(res.StatusCode)
	if res.StatusCode == 200 {
		_, _ = io.Copy(w, res.Body)
	}
	// Drain even on cancellation. The private connections cannot be replaced.
	_, _ = io.Copy(io.Discard, res.Body)
}

// Probe only the protocol preamble, without generating an upstream request.
func (rt *localRuntime) probe() bool {
	auth := len(rt.active.Users) > 0
	for _, p := range []int{rt.ports.HTTP, rt.ports.Mixed, rt.ports.SOCKS} {
		if p == 0 {
			continue
		}
		if p != rt.ports.SOCKS && !probePort(p, true, auth) {
			return false
		}
		if p != rt.ports.HTTP && !probePort(p, false, auth) {
			return false
		}
	}
	return true
}

func probePort(port int, isHTTP, auth bool) bool {
	conn, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", port), time.Second)
	if err != nil {
		return false
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(time.Second))
	if isHTTP {
		_, err = io.WriteString(conn, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
		if err != nil {
			return false
		}
		r, err := http.ReadResponse(bufio.NewReader(conn), nil)
		if err != nil {
			return false
		}
		r.Body.Close()
		return auth && r.StatusCode == 407 || !auth && r.StatusCode == 400
	}
	if _, err = conn.Write([]byte{5, 2, 0, 2}); err != nil {
		return false
	}
	var response [2]byte
	_, err = io.ReadFull(conn, response[:])
	return err == nil && response[0] == 5 && (auth && response[1] == 2 || !auth && response[1] == 0)
}
