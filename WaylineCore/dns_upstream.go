package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	quic "github.com/metacubex/quic-go"
	qtls "github.com/metacubex/tls"
	"github.com/miekg/dns"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"sync"
	"time"
	"unicode"
)

type dnsServer struct {
	// Nil for IPC requests. Loopback tests supply an isolated trust store.
	roots                                          *x509.CertPool
	ID, Name, Address, Bootstrap, Transport, Route string
	Enabled                                        bool
}

// One pool per immutable policy snapshot. Connections must never cross a
// change of proxy, bootstrap address, resolver identity or network.
type dohKey struct{ host, address, route string }
type dohPool struct {
	mu         sync.Mutex
	transports map[dohKey]*http.Transport
	closed     bool
}

const (
	dnsAttempt = 5 * time.Second
	// Leave room for both pinned addresses and bounded bootstrap/fallback work.
	dnsQueryBudget = 2*dnsAttempt + 2*time.Second
)

func (p *dohPool) transport(key dohKey, roots *x509.CertPool, dial func(context.Context, *dnsTrace) (net.Conn, error)) *http.Transport {
	p.mu.Lock()
	defer p.mu.Unlock()
	if tr := p.transports[key]; tr != nil {
		return tr
	}
	tr := &http.Transport{
		TLSClientConfig:   &tls.Config{ServerName: key.host, RootCAs: roots, MinVersion: tls.VersionTLS12},
		ForceAttemptHTTP2: true, MaxConnsPerHost: 2, MaxIdleConnsPerHost: 2, IdleConnTimeout: 30 * time.Second,
		MaxResponseHeaderBytes: 32768, DisableKeepAlives: p.closed,
	}
	// net/http detaches new dials from the request. Keep the attempt's
	// cancellation through the handshake, but never tie an established
	// HTTP/2 connection to the lifetime of the request that opened it.
	tr.DialTLSContext = func(ctx context.Context, _, _ string) (net.Conn, error) {
		attempt, ok := ctx.Value(dnsHTTPAttemptKey{}).(dnsHTTPAttempt)
		if !ok {
			return nil, unavailable
		}
		raw, err := dial(attempt.ctx, attempt.trace)
		if err != nil {
			return nil, err
		}
		attempt.trace.stage("tls")
		conn := tls.Client(raw, tr.TLSClientConfig)
		if err := conn.HandshakeContext(attempt.ctx); err != nil {
			raw.Close()
			return nil, err
		}
		if err := checkDNSSend(attempt.ctx, attempt.current); err != nil {
			raw.Close()
			return nil, err
		}
		return conn, nil
	}
	if !p.closed {
		if p.transports == nil {
			p.transports = make(map[dohKey]*http.Transport)
		}
		if len(p.transports) >= 128 {
			for victim, old := range p.transports {
				old.CloseIdleConnections()
				delete(p.transports, victim)
				break
			}
		}
		p.transports[key] = tr
	}
	return tr
}
func (p *dohPool) close() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.closed = true
	for _, tr := range p.transports {
		tr.CloseIdleConnections()
	}
	p.transports = nil
}

func words(s string) []string {
	return strings.FieldsFunc(strings.ToLower(s), func(r rune) bool {
		return r == ',' || r == '，' || unicode.IsSpace(r)
	})
}

func validReply(m, reply *dns.Msg) bool {
	return reply != nil && reply.Response && reply.Opcode == dns.OpcodeQuery && reply.Id == m.Id && len(reply.Question) == 1 &&
		strings.EqualFold(reply.Question[0].Name, m.Question[0].Name) && reply.Question[0].Qtype == m.Question[0].Qtype && reply.Question[0].Qclass == m.Question[0].Qclass
}

func (c *dnsConfig) plain(ctx context.Context, m *dns.Msg, addr string, current func() bool) (*dns.Msg, error) {
	if c.egress == nil {
		return exchangePlain(ctx, m, addr, nil, current)
	}
	d, err := c.egress.dialer(addr)
	if err != nil {
		return nil, err
	}
	if current == nil {
		current = c.egress.current // local resolver, without an upstream policy
	}
	return exchangePlain(ctx, m, addr, d, current)
}

func plainDNS(ctx context.Context, m *dns.Msg, addr string) (*dns.Msg, error) {
	return exchangePlain(ctx, m, addr, nil, nil)
}

// Dial, TLS negotiation and stream acquisition can outlive the policy
// that selected this upstream. Recheck before handing over query bytes.
func checkDNSSend(ctx context.Context, current func() bool) error {
	if current != nil && !current() {
		return dnsFailure{kind: "route"}
	}
	return ctx.Err()
}

func exchangePlain(ctx context.Context, m *dns.Msg, addr string, dialer *net.Dialer, current func() bool) (*dns.Msg, error) {
	ctx, cancel := context.WithTimeout(ctx, dnsAttempt)
	defer cancel()
	for _, network := range []string{"udp", "tcp"} {
		if dnsBudgetExpired(ctx) {
			return nil, context.DeadlineExceeded
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		client := &dns.Client{Net: network, Dialer: dialer, Timeout: dnsAttempt}
		conn, err := client.DialContext(ctx, addr)
		if err != nil {
			return nil, err
		}
		if err := checkDNSSend(ctx, current); err != nil {
			conn.Close()
			return nil, err
		}
		stop := context.AfterFunc(ctx, func() { conn.Close() })
		r, _, err := client.ExchangeWithConnContext(ctx, m, conn)
		stop()
		conn.Close()
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if err != nil {
			return nil, err
		}
		if !validReply(m, r) {
			return nil, dnsFailure{kind: "invalid"}
		}
		if !r.Truncated {
			return r, nil
		}
		// A truncated UDP response can arrive after the graph changed.
		if current != nil && !current() {
			return nil, dnsFailure{kind: "route"}
		}
	}
	return nil, unavailable
}

func answerIPs(r *dns.Msg) []string {
	if r == nil || len(r.Question) != 1 {
		return nil
	}
	owner := strings.ToLower(r.Question[0].Name)
	for i := 0; i < 16; i++ {
		next := ""
		var ips []string
		for _, rr := range r.Answer {
			if !strings.EqualFold(rr.Header().Name, owner) {
				continue
			}
			switch a := rr.(type) {
			case *dns.A:
				if r.Question[0].Qtype == dns.TypeA {
					ips = append(ips, a.A.String())
				}
			case *dns.AAAA:
				if r.Question[0].Qtype == dns.TypeAAAA {
					ips = append(ips, a.AAAA.String())
				}
			case *dns.CNAME:
				next = a.Target
			}
		}
		if len(ips) > 0 || next == "" {
			return ips
		}
		owner = next
	}
	return nil
}

// Bootstrap never calls the resolver being configured. Keep the original
// hostname for certificate verification even when connecting by numeric IP.
func (c *dnsConfig) serverIPs(ctx context.Context, host, pins string, current func() bool) []string {
	if ip, err := netip.ParseAddr(host); err == nil {
		return []string{ip.String()}
	}
	if ips := words(pins); len(ips) > 0 {
		return ips
	}
	query := c.bootstrapQuery
	if query == nil {
		query = func(ctx context.Context, q *dns.Msg, addr string) (*dns.Msg, error) {
			return c.plain(ctx, q, addr, current)
		}
	}
	servers := words(c.Bootstrap)
	if zone, special := c.private(host); special {
		servers = zone
	}
	for _, ip := range servers {
		if ctx.Err() != nil || dnsBudgetExpired(ctx) || !current() {
			break
		}
		msg := new(dns.Msg).SetQuestion(dns.Fqdn(host), dns.TypeA)
		var reply *dns.Msg
		var err error
		if strings.HasPrefix(ip, "vpn:") {
			if c.egress != nil {
				continue
			}
			reply, err = vpnDNS(ctx, msg, ip[4:])
		} else if net.ParseIP(ip) != nil {
			reply, err = query(ctx, msg, net.JoinHostPort(ip, "53"))
		} else {
			continue
		}
		if err == nil {
			if ips := answerIPs(reply); len(ips) > 0 {
				return ips
			}
		}
	}
	return nil
}

// A socket deadline can fire just before the context timer runs. Check the
// shared deadline itself before starting another address or fallback.
func dnsBudgetExpired(ctx context.Context) bool {
	deadline, ok := ctx.Deadline()
	return ok && !time.Now().Before(deadline)
}

// A TUN grant already owns its graph version and retires on a mismatch.
func (c *dnsConfig) currentVersion() bool {
	if c.egress != nil {
		return c.egress.current()
	}
	return currentDNSVersion(c.Version)
}

func (c *dnsConfig) exchange(ctx context.Context, m *dns.Msg, s dnsServer, report *dnsReport) (*dns.Msg, error) {
	// Explicit direct diagnostics do not rely on the running proxy graph.
	return c.exchangeIfCurrent(ctx, m, s, report, func() bool {
		return (c.egress == nil && s.Route == "direct") || c.currentVersion()
	})
}

func (c *dnsConfig) exchangeIfCurrent(ctx context.Context, m *dns.Msg, s dnsServer, report *dnsReport, current func() bool) (*dns.Msg, error) {
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if !current() || (s.Route != "direct" && (s.Transport == "UDP" || s.Transport == "DoQ")) {
		report.finish(report.begin(s, "proxy"), dnsFailure{kind: "route"})
		return nil, dnsFailure{kind: "route"}
	}
	addr := s.Address
	if s.Transport != "DoH" {
		if net.ParseIP(addr) != nil && strings.Contains(addr, ":") {
			addr = "[" + addr + "]"
		}
		addr = "dns://" + addr
	}
	u, err := url.Parse(addr)
	if err != nil || u.Hostname() == "" || (s.Transport == "DoH" && u.Scheme != "https") {
		return nil, unavailable
	}
	host, port := u.Hostname(), u.Port()
	if port == "" {
		switch s.Transport {
		case "DoH":
			port = "443"
		case "DoT", "DoQ":
			port = "853"
		default:
			port = "53"
		}
	}
	bootstrap := report.begin(s, "bootstrap")
	ips := c.serverIPs(ctx, host, s.Bootstrap, current)
	if len(ips) == 0 {
		var fail error = dnsFailure{kind: "bootstrap"}
		if dnsBudgetExpired(ctx) {
			fail = dnsFailure{kind: "budget"}
		} else if ctx.Err() != nil {
			fail = ctx.Err()
		}
		report.finish(bootstrap, fail)
		return nil, fail
	}
	var last error = unavailable
	for _, ip := range ips {
		if ctx.Err() != nil || dnsBudgetExpired(ctx) || !current() {
			break
		}
		if net.ParseIP(ip) == nil {
			continue
		}
		address := net.JoinHostPort(ip, port)
		sub, cancel := context.WithTimeout(ctx, dnsAttempt)
		trace := report.begin(s, "tcp")
		if s.Route != "direct" {
			trace.stage("proxy")
		}
		r, err := c.queryAddress(sub, m, s, host, address, trace, current)
		if sub.Err() != nil {
			err = sub.Err()
		} else if !current() {
			err = dnsFailure{kind: "route"}
		} else if err == nil {
			err = replyFailure(m, r)
		}
		if dnsBudgetExpired(ctx) {
			err = dnsFailure{kind: "budget"}
		}
		last = err
		report.finish(trace, err)
		cancel()
		if err == nil {
			return r, nil
		}
	}
	return nil, last
}

type dnsHTTPAttemptKey struct{}
type dnsHTTPAttempt struct {
	ctx     context.Context
	trace   *dnsTrace
	current func() bool
}

// A pooled connection can serve concurrent requests with different
// policies. Check each POST (including replays) when net/http reads it.
type dnsHTTPBody struct {
	reader  *bytes.Reader
	attempt dnsHTTPAttempt
}

func (b dnsHTTPBody) Read(p []byte) (int, error) {
	if err := checkDNSSend(b.attempt.ctx, b.attempt.current); err != nil {
		return 0, err
	}
	return b.reader.Read(p)
}

func (c *dnsConfig) queryAddress(ctx context.Context, m *dns.Msg, s dnsServer, host, address string, trace *dnsTrace, current func() bool) (*dns.Msg, error) {
	if s.Transport == "UDP" || s.Transport == "DoQ" {
		if s.Route != "direct" {
			return nil, unavailable
		}
		if s.Transport == "UDP" {
			trace.stage("response")
			return c.plain(ctx, m, address, current)
		}
		trace.stage("quic")
		return c.queryQUIC(ctx, m, host, address, trace, s.roots, current)
	}
	dial := func(ctx context.Context, probe *dnsTrace) (net.Conn, error) {
		if s.Route == "direct" {
			d, err := c.egress.dialer(address)
			if err != nil {
				return nil, err
			}
			conn, err := d.DialContext(ctx, "tcp", address)
			if err == nil {
				probe.connected(nil)
			}
			return conn, err
		}
		if c.proxies != nil {
			proxy := c.proxies[s.Route]
			addr, err := netip.ParseAddrPort(address)
			if err != nil || addr.Port() == 0 || proxy == nil || !c.currentVersion() {
				return nil, unavailable
			}
			out, err := dialDNSProxy(ctx, proxy, addr)
			if err != nil {
				return nil, err
			}
			probe.connected(out.Chains())
			return out, nil
		}
		return dialViaCore(ctx, address, s.Route, c.Version, s.Transport == "DoH", probe)
	}
	if s.Transport == "DoH" {
		wire, err := m.Pack()
		if err != nil {
			return nil, err
		}
		attempt := dnsHTTPAttempt{ctx, trace, current}
		ctx = context.WithValue(ctx, dnsHTTPAttemptKey{}, attempt)
		req, err := http.NewRequestWithContext(ctx, "POST", s.Address, nil)
		if err != nil {
			return nil, err
		}
		req.ContentLength = int64(len(wire))
		req.GetBody = func() (io.ReadCloser, error) {
			return io.NopCloser(dnsHTTPBody{bytes.NewReader(wire), attempt}), nil
		}
		req.Body, _ = req.GetBody()
		req.Header.Set("Content-Type", "application/dns-message")
		req.Header.Set("Accept", "application/dns-message")
		pool := c.pool
		if pool == nil {
			pool = &dohPool{}
			defer pool.close()
		}
		tr := pool.transport(dohKey{host, address, s.Route}, s.roots, dial)
		res, err := tr.RoundTrip(trace.request(req))
		if err != nil {
			return nil, err
		}
		defer res.Body.Close()
		if res.StatusCode != 200 {
			return nil, dnsFailure{"http", res.StatusCode}
		}
		if !strings.EqualFold(strings.TrimSpace(strings.SplitN(res.Header.Get("Content-Type"), ";", 2)[0]), "application/dns-message") {
			return nil, dnsFailure{kind: "content"}
		}
		data, err := io.ReadAll(io.LimitReader(res.Body, 65536))
		if err != nil {
			return nil, err
		}
		if len(data) > 65535 {
			return nil, dnsFailure{kind: "invalid"}
		}
		r := new(dns.Msg)
		if r.Unpack(data) != nil {
			return nil, dnsFailure{kind: "invalid"}
		}
		return r, nil
	}
	conn, err := dial(ctx, trace)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	raw := conn
	stop := context.AfterFunc(ctx, func() { raw.Close() })
	defer stop()
	if s.Transport == "DoT" {
		trace.stage("tls")
		secured := tls.Client(conn, &tls.Config{ServerName: host, RootCAs: s.roots, MinVersion: tls.VersionTLS12})
		if err := secured.HandshakeContext(ctx); err != nil {
			return nil, err
		}
		conn = secured
	} else if s.Transport != "TCP" {
		return nil, unavailable
	}
	trace.stage("response")
	if err := checkDNSSend(ctx, current); err != nil {
		return nil, err
	}
	r, _, err := (&dns.Client{Net: "tcp", Timeout: dnsAttempt}).ExchangeWithConnContext(ctx, m, &dns.Conn{Conn: conn})
	return r, err
}
func (c *dnsConfig) queryQUIC(ctx context.Context, m *dns.Msg, host, address string, trace *dnsTrace, roots *x509.CertPool, current func() bool) (*dns.Msg, error) {
	tlsConfig := &qtls.Config{ServerName: host, RootCAs: roots, NextProtos: []string{"doq"}}
	var session *quic.Conn
	var err error
	if c.egress == nil {
		session, err = quic.DialAddr(ctx, address, tlsConfig, nil)
	} else {
		d, err := c.egress.dialer(address)
		if err != nil {
			return nil, err
		}
		remote, err := net.ResolveUDPAddr("udp4", address)
		if err != nil {
			return nil, err
		}
		lc := net.ListenConfig{Control: d.Control}
		pc, err := lc.ListenPacket(ctx, "udp4", ":0")
		if err != nil {
			return nil, err
		}
		defer pc.Close()
		session, err = quic.Dial(ctx, pc, remote, tlsConfig, nil)
		if err != nil {
			return nil, err
		}
	}
	if err != nil {
		return nil, err
	}
	defer session.CloseWithError(0, "")
	stop := context.AfterFunc(ctx, func() { session.CloseWithError(0, "") })
	defer stop()
	trace.connected(nil)
	trace.stage("response")
	stream, err := session.OpenStreamSync(ctx)
	if err != nil {
		return nil, err
	}
	if d, ok := ctx.Deadline(); ok {
		stream.SetDeadline(d)
	}
	q := m.Copy()
	q.Id = 0
	wire, err := q.Pack()
	if err != nil {
		return nil, err
	}
	if err := checkDNSSend(ctx, current); err != nil {
		return nil, err
	}
	if _, err = stream.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(wire))), wire...)); err != nil {
		return nil, err
	}
	if err = stream.Close(); err != nil {
		return nil, err
	}
	var n uint16
	if err := binary.Read(stream, binary.BigEndian, &n); err != nil {
		return nil, err
	}
	data := make([]byte, n)
	if _, err = io.ReadFull(stream, data); err != nil {
		return nil, err
	}
	r := new(dns.Msg)
	if r.Unpack(data) != nil || r.Id != 0 {
		return nil, dnsFailure{kind: "invalid"}
	}
	r.Id = m.Id
	return r, nil
}
