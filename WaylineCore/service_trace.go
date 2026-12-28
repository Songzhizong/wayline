package main

import (
	"context"
	"net"
	"net/http/httptrace"
	"net/netip"
	"strings"
	"sync"
	"time"

	N "github.com/metacubex/mihomo/common/net"
	C "github.com/metacubex/mihomo/constant"
)

// Only durations and fixed phase names cross the control socket. One record
// per native dial keeps retries separate from HTTP redirects.
type serviceStep struct {
	Phase string `json:"phase"`
	MS    int64  `json:"ms"`
}
type serviceSample struct {
	Hop    int           `json:"hop"`
	Retry  bool          `json:"retry"`
	Failed bool          `json:"failed"`
	Steps  []serviceStep `json:"steps"`
}

// INNER hands net/http a pipe before routing or dialing. TLSHandshakeStart
// would include both. Observe the adapter's socket and return separately.
// Detached dials may outlive RoundTrip, so snapshot under the same lock.
type serviceTrace struct {
	comparison *comparison
	reference  bool
	ctx        context.Context
	cfg        *runtimePlan
	selected   func()
	target     netip.Addr
	start      time.Time
	secure     bool

	mu                         sync.Mutex
	dials                      []*serviceDialTrace
	firstTLS, tlsDone, written time.Time
}

func (*serviceTrace) Network() string { return "pipe" }
func (*serviceTrace) String() string  { return "Wayline" }

type serviceDialTrace struct {
	tcp, connected, ready, failed time.Time
	deferred                      bool
	// Only used to identify a winning socket during a concurrent dial.
	sockets map[string]time.Time
}

func (t *serviceTrace) dial(ctx context.Context, p C.Proxy, m *C.Metadata) (C.Conn, error) {
	d := &serviceDialTrace{}
	t.mu.Lock()
	t.dials = append(t.dials, d)
	t.mu.Unlock()
	ctx = httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{
		ConnectStart: func(network, _ string) {
			if !strings.HasPrefix(network, "tcp") {
				return
			}
			t.mu.Lock()
			defer t.mu.Unlock()
			if d.tcp.IsZero() {
				d.tcp = time.Now()
			}
		},
		ConnectDone: func(network, addr string, err error) {
			if err != nil || !strings.HasPrefix(network, "tcp") {
				return
			}
			t.mu.Lock()
			defer t.mu.Unlock()
			if !d.ready.IsZero() || !d.failed.IsZero() {
				return
			}
			now := time.Now()
			if d.sockets == nil {
				d.sockets = make(map[string]time.Time)
				d.connected = now
			}
			d.sockets[addr] = now
		},
	})
	conn, err := p.DialContext(ctx, m)
	t.mu.Lock()
	defer t.mu.Unlock()
	if err != nil {
		d.failed = time.Now()
	} else {
		d.ready = time.Now()
		d.deferred = N.NeedHandshake(conn)
		if addr := conn.RemoteAddr(); addr != nil {
			if when, ok := d.sockets[addr.String()]; ok {
				d.connected = when
			}
		}
	}
	d.sockets = nil
	return conn, err
}

func (t *serviceTrace) mark(dst *time.Time) {
	t.mu.Lock()
	defer t.mu.Unlock()
	*dst = time.Now()
}

func (t *serviceTrace) samples(hop int, failed bool) []serviceSample {
	t.mu.Lock()
	defer t.mu.Unlock()
	end := time.Now()
	if len(t.dials) == 0 {
		return []serviceSample{t.sample(&serviceDialTrace{}, t.start, end, hop, false, failed)}
	}
	result := make([]serviceSample, 0, len(t.dials))
	start := t.start
	for i, d := range t.dials {
		last := i == len(t.dials)-1
		until := end
		if !last {
			until = d.failed
			if until.IsZero() {
				until = d.ready
			}
		}
		result = append(result, t.sample(d, start, until, hop, i > 0, !last || failed))
		start = until
	}
	return result
}

func (t *serviceTrace) sample(d *serviceDialTrace, start, end time.Time, hop int, retry, failed bool) serviceSample {
	s := serviceSample{Hop: hop, Retry: retry, Failed: failed}
	var elapsed int64
	add := func(phase string, until time.Time) bool {
		stop := until.IsZero() || until.After(end)
		if stop {
			until = end
		}
		ms := max(elapsed, until.Sub(start).Milliseconds())
		s.Steps = append(s.Steps, serviceStep{phase, ms - elapsed})
		elapsed = ms
		return stop
	}
	if d.tcp.IsZero() {
		if add("connect", d.ready) {
			return s
		}
	} else {
		add("prepare", d.tcp)
		if add("tcp", d.connected) || add("tunnel", d.ready) {
			return s
		}
	}
	if t.secure {
		phase := "tlsReply"
		if d.deferred {
			phase = "tunnelTLS"
		}
		if add(phase, t.firstTLS) || add("tls", t.tlsDone) {
			return s
		}
	}
	if add("send", t.written) {
		return s
	}
	add("headers", end)
	return s
}

// Capture only the arrival time of the first byte read by the target TLS
// client, including on rule-routed pipes. Never inspect or retain its data.
type serviceTLSConn struct {
	net.Conn
	trace *serviceTrace
	once  sync.Once
}

func (c *serviceTLSConn) Read(buf []byte) (int, error) {
	n, err := c.Conn.Read(buf)
	if n > 0 {
		c.once.Do(func() { c.trace.mark(&c.trace.firstTLS) })
	}
	return n, err
}
