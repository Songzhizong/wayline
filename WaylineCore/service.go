package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptrace"
	"net/url"
	"strings"
	"sync"
	"time"

	N "github.com/metacubex/mihomo/common/net"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type serviceRequest struct {
	Address, Method, Proxy        string
	Adapters                      *string `json:",omitempty"`
	Timeout                       int
	Generation                    uint64
	Follow, ExitLookup, Reference bool
	standaloneComparison          bool
}

type serviceHop struct {
	Code          int
	Chain         []string
	Rule, Payload string
}

type serviceResponse struct {
	Hops                         []serviceHop    `json:",omitempty"`
	Samples                      []serviceSample `json:",omitempty"`
	Code                         int
	Milliseconds                 int64
	Exit, Failure, Rule, Payload string
	Chain                        []string
	RelayMS                      int64  `json:",omitempty"`
	ExitMS                       int64  `json:",omitempty"`
	Body                         []byte `json:",omitempty"`
}

// Only explicit hop diagnostics attach a timing key to their context. Mihomo
// looks up dialer-proxy by name for each dial. The context keeps concurrent
// requests through the same relay independent.
type measuredRelay struct{ C.Proxy }
type timingKey struct{}
type chainTiming struct {
	proxy       C.Proxy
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
	compare := r.URL.Path == "/wayline/compare"
	probe := r.URL.Path == "/wayline/probe"
	limit := int64(16384)
	if (probe || compare) && !rt.delayOnly {
		limit += 2 * maxConfig
	}
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, limit))
	d.DisallowUnknownFields()
	maxTimeout := 30
	if probe {
		maxTimeout = maxNodeTimeoutSeconds
	}
	if d.Decode(&spec) != nil || d.Decode(&struct{}{}) != io.EOF ||
		(spec.Adapters != nil && (!(probe || compare) || rt.delayOnly)) || spec.Timeout < 1 || spec.Timeout > maxTimeout || (spec.Method != "GET" && spec.Method != "HEAD") ||
		len(spec.Address) > 4096 || (spec.Proxy != "" && spec.Proxy != "DIRECT" && !strings.HasPrefix(spec.Proxy, "wl_")) {
		w.WriteHeader(400)
		return
	}
	// A measurement core already owns the compiled nodes. Only the live
	// core resolves references or accepts per-request adapter definitions.
	spec.standaloneComparison = compare && rt.delayOnly
	if spec.standaloneComparison {
		if spec.Reference || spec.ExitLookup || !strings.HasPrefix(spec.Proxy, "wl_") {
			w.WriteHeader(http.StatusForbidden)
			return
		}
	} else if (!compare && spec.Reference) || (compare && (spec.ExitLookup ||
		spec.Reference == (spec.Adapters != nil) || (!spec.Reference && !strings.HasPrefix(spec.Proxy, "wl_")))) {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	u, err := url.Parse(spec.Address)
	if err != nil || !validServiceURL(u) || (compare && !validComparisonURL(u, spec.Address)) || (spec.ExitLookup && !validExitLookup(u, spec)) {
		w.WriteHeader(400)
		return
	}
	// Probes only accept explicit, non-redirecting HEAD requests.
	slots := rt.services
	if spec.standaloneComparison {
		slots = rt.delays
	} else if probe {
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
	if (probe || compare) && !rt.delayOnly {
		ctx, cancel := context.WithCancel(r.Context())
		defer cancel()
		var path *measurementPath
		if spec.Adapters != nil {
			path, err = rt.parsePath(ctx, spec.Proxy, []byte(*spec.Adapters))
			if err != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			defer path.close()
		}
		if compare {
			if path != nil && !fixedPath(path) {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			result, status := rt.compare(ctx, spec, path)
			if status != http.StatusOK {
				w.WriteHeader(status)
				return
			}
			_ = json.NewEncoder(w).Encode(result)
			return
		}
		proxy, status := rt.beginMeasurement(ctx, cancel, spec.Generation, spec.Proxy, path)
		if status != http.StatusOK {
			w.WriteHeader(status)
			return
		}
		relay := proxy.ProxyInfo().DialerProxy
		if relay == "" {
			rt.endMeasurement(ctx, spec.Generation)
			w.WriteHeader(http.StatusForbidden)
			return
		}
		result := rt.service(context.WithValue(ctx, timingKey{}, &chainTiming{name: relay, proxy: proxy}), spec)
		if !rt.endMeasurement(ctx, spec.Generation) {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		_ = json.NewEncoder(w).Encode(result)
		return
	}
	_ = json.NewEncoder(w).Encode(rt.service(r.Context(), spec))
}

// The live tunnel owns both rule routing and explicit SpecialProxy routing.
// Explicit hop diagnostics use the installed adapter to observe both dial boundaries.
func (rt *localRuntime) serviceDial(ctx context.Context, spec serviceRequest, addr string, route chan serviceResponse, trace *serviceTrace) (net.Conn, error) {
	m := &C.Metadata{NetWork: C.TCP, Type: C.INNER, InName: "Wayline", SpecialProxy: spec.Proxy}
	if m.SetRemoteAddress(addr) != nil || m.DstPort == 0 {
		return nil, unavailable
	}
	rt.gate.RLock()
	if !rt.ready.Load() || rt.generation != spec.Generation || ctx.Err() != nil {
		rt.gate.RUnlock()
		return nil, unavailable
	}
	timing, _ := ctx.Value(timingKey{}).(*chainTiming)
	if !rt.delayOnly && timing == nil {
		if trace != nil {
			trace.cfg = rt.active
			m.RawSrcAddr = trace
			if trace.target.IsValid() {
				m.DstIP = trace.target
			}
		}
		client, server := net.Pipe()
		conn := &serviceConn{Conn: server, metadata: m, route: route}
		if job, ok := ctx.Value(comparisonKey{}).(*comparison); ok {
			if trace == nil || (spec.Proxy == "") != (job.exit == nil) || !job.acquire() {
				rt.gate.RUnlock()
				client.Close()
				server.Close()
				return nil, unavailable
			}
			trace.comparison = job
			trace.reference = spec.Reference
			if job.exit != nil {
				m.SpecialProxy = "@wayline:service"
			}
			rt.gate.RUnlock()
			go func() {
				defer job.tunnels.Done()
				defer context.AfterFunc(ctx, func() { client.Close() })()
				rt.HandleTCPConn(conn, m)
			}()
		} else if spec.Proxy != "" {
			// v1.19.36 reads SpecialProxy from the global map without its
			// config lock. Protect lookup only, releasing before any dial.
			if trace == nil || rt.active.Proxies[spec.Proxy] == nil {
				rt.gate.RUnlock()
				client.Close()
				server.Close()
				return nil, unavailable
			}
			release := sync.OnceFunc(rt.gate.RUnlock)
			trace.selected = release
			go func() {
				defer release()
				rt.HandleTCPConn(conn, m)
			}()
		} else {
			rt.gate.RUnlock()
			go rt.HandleTCPConn(conn, m)
		}
		return client, nil
	}
	var proxy C.Proxy
	if timing != nil && timing.proxy != nil {
		proxy = timing.proxy
	} else {
		proxy = rt.active.Proxies[spec.Proxy]
	}
	rt.gate.RUnlock()
	if proxy == nil {
		return nil, unavailable
	}
	conn, err := proxy.DialContext(ctx, m)
	if timing != nil {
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
	timing, _ := ctx.Value(timingKey{}).(*chainTiming)
	if rt.delayOnly {
		// A measurement plan is immutable, with no reload endpoint.
		if p := rt.active.Proxies[spec.Proxy]; p != nil && p.ProxyInfo().DialerProxy != "" {
			timing = &chainTiming{name: p.ProxyInfo().DialerProxy}
			ctx = context.WithValue(ctx, timingKey{}, timing)
		}
	}
	start := time.Now()
	address := spec.Address
	var samples []serviceSample
	var hops []serviceHop
	job, _ := ctx.Value(comparisonKey{}).(*comparison)
	redirectFailure := func() serviceResponse {
		return serviceResponse{Failure: "redirect", Hops: hops, Samples: samples, Milliseconds: max(1, time.Since(start).Milliseconds())}
	}
	sampleStart := start
	for hop := 0; hop <= 5; hop++ {
		req, err := http.NewRequestWithContext(ctx, spec.Method, address, nil)
		if err != nil || !validServiceURL(req.URL) {
			return redirectFailure()
		}
		route := make(chan serviceResponse, 1)
		// A fresh transport per hop: no ambient HTTP proxy, cookies, system
		// fallback or connection pooling across routes. INNER has no app identity.
		var trace *serviceTrace
		if !spec.ExitLookup && !rt.delayOnly && timing == nil {
			trace = &serviceTrace{ctx: ctx, start: sampleStart, secure: req.URL.Scheme == "https"}
			req = req.WithContext(httptrace.WithClientTrace(req.Context(), &httptrace.ClientTrace{
				TLSHandshakeDone: func(_ tls.ConnectionState, e error) {
					if e == nil {
						trace.mark(&trace.tlsDone)
					}
				},
				WroteRequest: func(info httptrace.WroteRequestInfo) {
					if info.Err == nil {
						trace.mark(&trace.written)
					}
				},
			}))
		}
		transport := &http.Transport{DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 128 << 10,
			DialContext: func(_ context.Context, _, addr string) (net.Conn, error) {
				conn, err := rt.serviceDial(ctx, spec, addr, route, trace)
				if err == nil && trace != nil && trace.secure {
					conn = &serviceTLSConn{Conn: conn, trace: trace}
				}
				return conn, err
			}}
		// Identify service checks and exit lookups on every hop. Leave
		// the separate chain measurement path unchanged.
		if spec.standaloneComparison || (!rt.delayOnly && timing == nil) {
			req.Header.Set("User-Agent", "Wayline/1.0")
		}
		res, err := transport.RoundTrip(req)
		var result serviceResponse
		select {
		case result = <-route:
		default:
		}
		if job != nil {
			h := serviceHop{Chain: result.Chain, Rule: result.Rule, Payload: result.Payload}
			if res != nil {
				h.Code = res.StatusCode
			}
			hops = append(hops, h)
			result.Hops = hops
		}
		if timing != nil {
			timing.report(&result)
		}
		if trace != nil {
			samples = append(samples, trace.samples(hop, err != nil)...)
			result.Samples = samples
			sampleStart = time.Now()
		}
		result.Milliseconds = max(1, time.Since(start).Milliseconds())
		if err != nil {
			// RoundTrip can return on cancellation while its detached TLS dial
			// is still waiting for the peer. Each hop owns this transport.
			var timeout net.Error
			timedOut := errors.Is(ctx.Err(), context.DeadlineExceeded) || (errors.As(err, &timeout) && timeout.Timeout())
			transport.CloseIdleConnections()
			var cert *tls.CertificateVerificationError
			switch {
			case timedOut:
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
				if e != nil || !validServiceURL(next) || ((job != nil || spec.standaloneComparison) && !validComparisonURL(next, res.Header.Get("Location"))) || (req.URL.Scheme == "https" && next.Scheme != "https") {
					return redirectFailure()
				}
				address = next.String()
				continue
			}
		}
		return result
	}
	return redirectFailure()
}
