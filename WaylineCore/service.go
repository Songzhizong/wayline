package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	N "github.com/metacubex/mihomo/common/net"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type serviceRequest struct {
	Address, Method, Proxy string
	Timeout                int
	Generation             uint64
	Follow, ExitLookup     bool
}

type serviceResponse struct {
	Code                         int
	Milliseconds                 int64
	Exit, Failure, Rule, Payload string
	Chain                        []string
	RelayMS                      int64  `json:",omitempty"`
	ExitMS                       int64  `json:",omitempty"`
	Body                         []byte `json:",omitempty"`
}

// Only the listener-free measurement process installs these wrappers. Mihomo
// looks up dialer-proxy by name for each dial. The context keeps concurrent
// requests through the same relay independent.
type measuredRelay struct{ C.Proxy }
type timingKey struct{}
type chainTiming struct {
	mu          sync.Mutex
	name        string
	boundary    time.Time
	relay, exit int64
	attempts    int
}

func instrumentRelays(proxies map[string]C.Proxy) {
	for _, proxy := range proxies {
		name := proxy.ProxyInfo().DialerProxy
		if relay := proxies[name]; name != "" && relay != nil {
			if _, wrapped := relay.(measuredRelay); !wrapped {
				proxies[name] = measuredRelay{relay}
			}
		}
	}
}

func (p measuredRelay) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	t, _ := ctx.Value(timingKey{}).(*chainTiming)
	if t == nil || t.name != p.Name() {
		return p.Proxy.DialContext(ctx, m)
	}
	start := time.Now()
	conn, err := p.Proxy.DialContext(ctx, m)
	end := time.Now()
	t.mu.Lock()
	defer t.mu.Unlock()
	t.attempts++
	// A deferred handshake or several competing dials have no single
	// observable boundary. Do not manufacture a split from the total.
	if err == nil && !N.NeedHandshake(conn) {
		t.boundary = end
		t.relay = max(1, end.Sub(start).Milliseconds())
	}
	return conn, err
}

func (t *chainTiming) finish(conn C.Conn, err error) {
	end := time.Now()
	t.mu.Lock()
	defer t.mu.Unlock()
	if err == nil && !t.boundary.IsZero() && !N.NeedHandshake(conn) {
		t.exit = max(1, end.Sub(t.boundary).Milliseconds())
	}
}

func (t *chainTiming) report(result *serviceResponse) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.attempts == 1 {
		result.RelayMS, result.ExitMS = t.relay, t.exit
	}
}

// Capture the exact tracker while forwarding its first response bytes, even
// for flows too short to appear in a periodic connection snapshot.
type serviceConn struct {
	net.Conn
	metadata *C.Metadata
	once     sync.Once
	route    chan serviceResponse
}

func (c *serviceConn) Write(p []byte) (int, error) {
	c.once.Do(func() {
		var result serviceResponse
		statistic.DefaultManager.Range(func(t statistic.Tracker) bool {
			info := t.Info()
			if info.Metadata != c.metadata {
				return true
			}
			if len(info.Chain) > 0 {
				result.Exit = info.Chain[0]
			}
			result.Rule = info.Rule
			result.Chain = info.Chain
			result.Payload = info.RulePayload
			return false
		})
		c.route <- result
	})
	return c.Conn.Write(p)
}

func validServiceURL(u *url.URL) bool {
	return u != nil && (u.Scheme == "https" || u.Scheme == "http") && u.Hostname() != "" &&
		u.User == nil && u.Fragment == "" && !strings.Contains(u.Host, "%")
}

func validExitLookup(u *url.URL, spec serviceRequest) bool {
	if u.Scheme != "https" || spec.Method != "GET" || spec.Follow || spec.Proxy != "" {
		return false
	}
	switch u.Host {
	case "api.ip.sb", "iplocate.io", "api.ipquery.io", "proxycheck.io", "api.ipapi.is":
		return true
	}
	return false
}

func (rt *localRuntime) checkService(w http.ResponseWriter, r *http.Request) {
	var spec serviceRequest
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16384))
	d.DisallowUnknownFields()
	if d.Decode(&spec) != nil || d.Decode(&struct{}{}) != io.EOF ||
		spec.Timeout < 1 || spec.Timeout > 30 || (spec.Method != "GET" && spec.Method != "HEAD") ||
		len(spec.Address) > 4096 || (spec.Proxy != "" && spec.Proxy != "DIRECT" && !strings.HasPrefix(spec.Proxy, "wl_")) {
		w.WriteHeader(400)
		return
	}
	u, err := url.Parse(spec.Address)
	if err != nil || !validServiceURL(u) || (spec.ExitLookup && !validExitLookup(u, spec)) {
		w.WriteHeader(400)
		return
	}
	// The listener-free process only accepts explicit non-redirecting checks on
	// compiled proxies. Never permit direct, rule-routed or exit-lookup requests.
	slots := rt.services
	if rt.delayOnly {
		if !strings.HasPrefix(spec.Proxy, "wl_") || spec.Method != "HEAD" || spec.Follow || spec.ExitLookup {
			w.WriteHeader(403)
			return
		}
		slots = rt.delays
	}
	select {
	case slots <- struct{}{}:
		defer func() { <-slots }()
	default:
		w.WriteHeader(503)
		return
	}
	result := rt.service(r.Context(), spec)
	_ = json.NewEncoder(w).Encode(result)
}

// Resolve explicit overrides against the verified graph under the same
// lock as reload. Never hold that lock for the outbound network operation.
func (rt *localRuntime) serviceDial(ctx context.Context, spec serviceRequest, addr string, route chan serviceResponse) (net.Conn, error) {
	m := &C.Metadata{NetWork: C.TCP, Type: C.INNER, InName: "Wayline"}
	if m.SetRemoteAddress(addr) != nil || m.DstPort == 0 {
		return nil, unavailable
	}
	rt.gate.RLock()
	if !rt.ready.Load() || rt.generation != spec.Generation || ctx.Err() != nil {
		rt.gate.RUnlock()
		return nil, unavailable
	}
	if spec.Proxy == "" {
		client, server := net.Pipe()
		go rt.HandleTCPConn(&serviceConn{Conn: server, metadata: m, route: route}, m)
		rt.gate.RUnlock()
		return client, nil
	}
	proxy := rt.active.Proxies[spec.Proxy]
	rt.gate.RUnlock()
	if proxy == nil {
		return nil, unavailable
	}
	conn, err := proxy.DialContext(ctx, m)
	if timing, ok := ctx.Value(timingKey{}).(*chainTiming); ok {
		timing.finish(conn, err)
	}
	if err != nil {
		return nil, err
	}
	if chain := conn.Chains(); len(chain) > 0 {
		route <- serviceResponse{Exit: chain[0]}
	}
	return conn, nil
}

func (rt *localRuntime) service(parent context.Context, spec serviceRequest) serviceResponse {
	ctx, cancel := context.WithTimeout(parent, time.Duration(spec.Timeout)*time.Second)
	defer cancel()
	var timing *chainTiming
	if rt.delayOnly {
		// A measurement plan is immutable, with no reload endpoint.
		if p := rt.active.Proxies[spec.Proxy]; p != nil && p.ProxyInfo().DialerProxy != "" {
			timing = &chainTiming{name: p.ProxyInfo().DialerProxy}
			ctx = context.WithValue(ctx, timingKey{}, timing)
		}
	}
	start := time.Now()
	address := spec.Address
	for hop := 0; hop <= 5; hop++ {
		req, err := http.NewRequestWithContext(ctx, spec.Method, address, nil)
		if err != nil || !validServiceURL(req.URL) {
			return serviceResponse{Failure: "redirect"}
		}
		route := make(chan serviceResponse, 1)
		// A fresh transport per hop: no ambient HTTP proxy, cookies, system
		// fallback or connection pooling across routes. INNER has no app identity.
		transport := &http.Transport{DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 128 << 10,
			DialContext: func(_ context.Context, _, addr string) (net.Conn, error) {
				return rt.serviceDial(ctx, spec, addr, route)
			}}
		if spec.ExitLookup {
			req.Header.Set("User-Agent", "Wayline/1.0")
		}
		res, err := transport.RoundTrip(req)
		var result serviceResponse
		select {
		case result = <-route:
		default:
		}
		if timing != nil {
			timing.report(&result)
		}
		result.Milliseconds = max(1, time.Since(start).Milliseconds())
		if err != nil {
			var cert *tls.CertificateVerificationError
			switch {
			case ctx.Err() != nil:
				result.Failure = "timeout"
			case errors.As(err, &cert):
				result.Failure = "tls"
			default:
				result.Failure = "connection"
			}
			return result
		}
		if spec.ExitLookup && res.StatusCode == http.StatusOK {
			const limit = 64 << 10
			body, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
			if err == nil && len(body) <= limit {
				result.Body = body
			}
		}
		res.Body.Close()
		result.Code = res.StatusCode
		switch res.StatusCode {
		case 301, 302, 303, 307, 308:
			if spec.Follow {
				next, e := res.Location()
				if e != nil || !validServiceURL(next) || (req.URL.Scheme == "https" && next.Scheme != "https") {
					return serviceResponse{Failure: "redirect"}
				}
				address = next.String()
				continue
			}
		}
		return result
	}
	return serviceResponse{Failure: "redirect"}
}
