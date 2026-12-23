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

const dnsAttempt = 2300 * time.Millisecond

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
	for _, network := range []string{"udp", "tcp"} {
		r, _, err := (&dns.Client{Net: network, Timeout: 1800 * time.Millisecond}).ExchangeContext(ctx, m, addr)
		if err != nil || !validReply(m, r) {
			return nil, unavailable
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
func (c *dnsConfig) exchange(ctx context.Context, m *dns.Msg, s dnsServer) (*dns.Msg, error) {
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
	for _, ip := range c.serverIPs(ctx, host, s.Bootstrap) {
		if net.ParseIP(ip) == nil {
			continue
		}
		address := net.JoinHostPort(ip, port)
		sub, cancel := context.WithTimeout(ctx, dnsAttempt)
		r, e := c.queryAddress(sub, m, s, host, address)
		cancel()
		if e == nil && validReply(m, r) && !r.Truncated && (r.Rcode == dns.RcodeSuccess || r.Rcode == dns.RcodeNameError) {
			return r, nil
		}
	}
	return nil, unavailable
}
func (c *dnsConfig) queryAddress(ctx context.Context, m *dns.Msg, s dnsServer, host, address string) (*dns.Msg, error) {
	if s.Transport == "UDP" || s.Transport == "DoQ" {
		if s.Route != "direct" {
			return nil, unavailable
		}
		if s.Transport == "UDP" {
			return plainDNS(ctx, m, address)
		}
		return queryQUIC(ctx, m, host, address)
	}
	dial := func(ctx context.Context, _, _ string) (net.Conn, error) {
		// net/http detaches dials from request cancellation for connection reuse.
		ctx, cancel := context.WithTimeout(ctx, dnsAttempt)
		defer cancel()
		if s.Route == "direct" {
			return new(net.Dialer).DialContext(ctx, "tcp", address)
		}
		return dialViaCore(ctx, address, s.Route, s.Transport == "DoH")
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
		res, err := tr.RoundTrip(req)
		if err != nil {
			return nil, err
		}
		defer res.Body.Close()
		if res.StatusCode != 200 || !strings.HasPrefix(res.Header.Get("Content-Type"), "application/dns-message") {
			return nil, unavailable
		}
		data, err := io.ReadAll(io.LimitReader(res.Body, 65536))
		if err != nil || len(data) > 65535 {
			return nil, unavailable
		}
		r := new(dns.Msg)
		err = r.Unpack(data)
		return r, err
	}
	conn, err := dial(ctx, "", "")
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	if s.Transport == "DoT" {
		conn = tls.Client(conn, &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12})
	} else if s.Transport != "TCP" {
		return nil, unavailable
	}
	r, _, err := (&dns.Client{Net: "tcp"}).ExchangeWithConnContext(ctx, m, &dns.Conn{Conn: conn})
	return r, err
}
func queryQUIC(ctx context.Context, m *dns.Msg, host, address string) (*dns.Msg, error) {
	session, err := quic.DialAddr(ctx, address, &qtls.Config{ServerName: host, NextProtos: []string{"doq"}}, nil)
	if err != nil {
		return nil, err
	}
	defer session.CloseWithError(0, "")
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
	_, err = stream.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(wire))), wire...))
	if err != nil || stream.Close() != nil {
		return nil, unavailable
	}
	var n uint16
	if binary.Read(stream, binary.BigEndian, &n) != nil {
		return nil, unavailable
	}
	data := make([]byte, n)
	if _, err = io.ReadFull(stream, data); err != nil {
		return nil, err
	}
	r := new(dns.Msg)
	if r.Unpack(data) != nil || r.Id != 0 {
		return nil, unavailable
	}
	r.Id = m.Id
	return r, nil
}
