package main

import (
	"bytes"
	"context"
	"crypto/tls"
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
)

type dnsServer struct {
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

func (p *dohPool) transport(key dohKey, dial func(context.Context, string, string) (net.Conn, error)) *http.Transport {
	p.mu.Lock()
	defer p.mu.Unlock()
	if tr := p.transports[key]; tr != nil {
		return tr
	}
	tr := &http.Transport{
		DialContext: dial, TLSClientConfig: &tls.Config{ServerName: key.host, MinVersion: tls.VersionTLS12},
		ForceAttemptHTTP2: true, MaxConnsPerHost: 2, MaxIdleConnsPerHost: 2, IdleConnTimeout: 30 * time.Second,
		TLSHandshakeTimeout: dnsAttempt, MaxResponseHeaderBytes: 32768, DisableKeepAlives: p.closed,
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
	return strings.Fields(strings.NewReplacer(",", " ", "，", " ").Replace(strings.ToLower(s)))
}

func validReply(m, reply *dns.Msg) bool {
	return reply != nil && reply.Response && reply.Opcode == dns.OpcodeQuery && reply.Id == m.Id && len(reply.Question) == 1 &&
		strings.EqualFold(reply.Question[0].Name, m.Question[0].Name) && reply.Question[0].Qtype == m.Question[0].Qtype && reply.Question[0].Qclass == m.Question[0].Qclass
}

func plainDNS(ctx context.Context, m *dns.Msg, addr string) (*dns.Msg, error) {
	ctx, cancel := context.WithTimeout(ctx, dnsAttempt)
	defer cancel()
	for _, network := range []string{"udp", "tcp"} {
		r, _, err := (&dns.Client{Net: network, Timeout: dnsAttempt}).ExchangeContext(ctx, m, addr)
		if err != nil {
			return nil, err
		}
		if !validReply(m, r) {
			return nil, dnsFailure{kind: "invalid"}
		}
		if !r.Truncated {
			return r, nil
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
func (c *dnsConfig) serverIPs(ctx context.Context, host, pins string) []string {
	if ip, err := netip.ParseAddr(host); err == nil {
		return []string{ip.String()}
	}
	if ips := words(pins); len(ips) > 0 {
		return ips
	}
	servers := words(c.Bootstrap)
	if zone, special := c.private(host); special {
		servers = zone
	}
	for _, ip := range servers {
		if net.ParseIP(ip) == nil {
			continue
		}
		msg := new(dns.Msg).SetQuestion(dns.Fqdn(host), dns.TypeA)
		if reply, err := plainDNS(ctx, msg, net.JoinHostPort(ip, "53")); err == nil {
			if ips := answerIPs(reply); len(ips) > 0 {
				return ips
			}
		}
	}
	return nil
}
func (c *dnsConfig) exchange(ctx context.Context, m *dns.Msg, s dnsServer, report *dnsReport) (*dns.Msg, error) {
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
	ips := c.serverIPs(ctx, host, s.Bootstrap)
	if len(ips) == 0 {
		report.finish(bootstrap, dnsFailure{kind: "bootstrap"})
		return nil, unavailable
	}
	for _, ip := range ips {
		if ctx.Err() != nil {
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
		r, err := c.queryAddress(sub, m, s, host, address, trace)
		if err == nil {
			err = replyFailure(m, r)
		}
		if err != nil && ctx.Err() == context.DeadlineExceeded {
			err = dnsFailure{kind: "budget"}
		}
		report.finish(trace, err)
		cancel()
		if err == nil {
			return r, nil
		}
	}
	return nil, unavailable
}
func (c *dnsConfig) queryAddress(ctx context.Context, m *dns.Msg, s dnsServer, host, address string, trace *dnsTrace) (*dns.Msg, error) {
	if s.Transport == "UDP" || s.Transport == "DoQ" {
		if s.Route != "direct" {
			return nil, unavailable
		}
		if s.Transport == "UDP" {
			trace.stage("response")
			return plainDNS(ctx, m, address)
		}
		trace.stage("quic")
		return queryQUIC(ctx, m, host, address, trace)
	}
	dial := func(ctx context.Context, _, _ string) (net.Conn, error) {
		// net/http detaches dials from request cancellation for connection reuse.
		ctx, cancel := context.WithTimeout(ctx, dnsAttempt)
		defer cancel()
		if s.Route == "direct" {
			return new(net.Dialer).DialContext(ctx, "tcp", address)
		}
		return dialViaCore(ctx, address, s.Route, s.Transport == "DoH", trace)
	}
	if s.Transport == "DoH" {
		wire, err := m.Pack()
		if err != nil {
			return nil, err
		}
		req, err := http.NewRequestWithContext(ctx, "POST", s.Address, bytes.NewReader(wire))
		if err != nil {
			return nil, err
		}
		req.Header.Set("Content-Type", "application/dns-message")
		req.Header.Set("Accept", "application/dns-message")
		pool := c.pool
		if pool == nil {
			pool = &dohPool{}
			defer pool.close()
		}
		tr := pool.transport(dohKey{host, address, s.Route}, dial)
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
	conn, err := dial(ctx, "", "")
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	if s.Transport == "DoT" {
		trace.stage("tls")
		secured := tls.Client(conn, &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12})
		if err := secured.HandshakeContext(ctx); err != nil {
			return nil, err
		}
		conn = secured
	} else if s.Transport != "TCP" {
		return nil, unavailable
	}
	trace.stage("response")
	r, _, err := (&dns.Client{Net: "tcp", Timeout: dnsAttempt}).ExchangeWithConnContext(ctx, m, &dns.Conn{Conn: conn})
	return r, err
}
func queryQUIC(ctx context.Context, m *dns.Msg, host, address string, trace *dnsTrace) (*dns.Msg, error) {
	session, err := quic.DialAddr(ctx, address, &qtls.Config{ServerName: host, NextProtos: []string{"doq"}}, nil)
	if err != nil {
		return nil, err
	}
	defer session.CloseWithError(0, "")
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
