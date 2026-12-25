package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/component/ca"
	native "github.com/metacubex/mihomo/dns"
	quic "github.com/metacubex/quic-go"
	qtls "github.com/metacubex/tls"
	"github.com/miekg/dns"
)

// Exercise only exported resolver APIs. A zero cache size is deliberately
// used here: v1.19.35 still caches the second request, even with DO/CD set.
func compareDNS(t *testing.T, ns native.NameServer, server dnsServer, calls *atomic.Int32) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	resolver := native.NewResolver(native.Config{Main: []native.NameServer{ns}})
	defer resolver.ResetConnection()
	c := dnsConfig{}
	q := new(dns.Msg).SetQuestion("probe.example.org.", dns.TypeA)
	for i := range 2 {
		if i > 0 {
			q.CheckingDisabled = true
			q.SetEdns0(1232, true)
		}
		reply, err := resolver.ExchangeContext(ctx, q.Copy())
		if err != nil || len(answerIPs(reply)) != 1 || calls.Load() != 1 {
			t.Fatalf("native %s request %d, replies=%d err=%v", ns.Net, i, calls.Load(), err)
		}
		// The second native call must see only the first native request.
	}
	for i := range 2 {
		report := new(dnsReport)
		reply, err := c.exchange(ctx, q, server, report)
		if err != nil || len(answerIPs(reply)) != 1 || len(report.Attempts) != 1 || calls.Load() != int32(i+2) {
			t.Fatalf("independent %s request %d, replies=%d attempts=%+v", ns.Net, i, calls.Load(), report.Attempts)
		}
	}
}

func TestDNSProtocolsPlain(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	address := listener.Addr().String()
	udp, err := net.ListenPacket("udp4", address)
	if err != nil {
		t.Fatal(err)
	}
	defer udp.Close()
	var truncated, answers atomic.Int32
	handler := dns.HandlerFunc(func(w dns.ResponseWriter, m *dns.Msg) {
		r := fixedDNS(m, []string{"192.0.2.12"}, 60)
		if w.RemoteAddr().Network() == "udp" {
			truncated.Add(1)
			r.Truncated = true
			r.Answer = nil
		} else {
			answers.Add(1)
		}
		_ = w.WriteMsg(r)
	})
	for _, srv := range []*dns.Server{{Listener: listener, Handler: handler}, {PacketConn: udp, Handler: handler}} {
		go srv.ActivateAndServe()
		defer srv.Shutdown()
	}
	for _, protocol := range []string{"UDP", "TCP"} {
		answers.Store(0)
		compareDNS(t, native.NameServer{Net: strings.ToLower(protocol), Addr: address}, dnsServer{Transport: protocol, Address: address, Route: "direct"}, &answers)
		if truncated.Load() != 3 {
			t.Fatal("unexpected UDP traffic", truncated.Load())
		}
	}

	// Exercise real UDP and TCP sockets on both paths, with the same
	// truncated answer. No external resolver or system DNS is involved.
	answers.Store(0)
	truncated.Store(0)
	q := new(dns.Msg).SetQuestion("egress.example.org.", dns.TypeA)
	rs := native.NewResolver(native.Config{Main: []native.NameServer{{Net: "udp", Addr: address, ProxyAdapter: outbound.NewDirect()}}})
	defer rs.ResetConnection()
	reply, err := rs.ExchangeContext(t.Context(), q.Copy())
	if err != nil || len(answerIPs(reply)) != 1 || truncated.Load() != 1 || answers.Load() != 1 {
		t.Fatal("native DIRECT did not complete UDP to TCP fallback")
	}
	loopback, err := net.InterfaceByName("lo0")
	if err != nil {
		t.Fatal(err)
	}
	reply, err = exchangePlain(t.Context(), q, address, dnsInterfaceDialer(loopback.Index, false), nil)
	if err != nil || len(answerIPs(reply)) != 1 || truncated.Load() != 2 || answers.Load() != 2 {
		t.Fatal("interface-bound DNS did not complete UDP to TCP fallback")
	}
}

// httptest provides a short-lived server with a synthetic trust anchor.
// Neither system trust nor the user's DNS or network settings are changed.
func dnsTestCert(t *testing.T) (tls.Certificate, *x509.CertPool) {
	t.Helper()
	fixture := httptest.NewTLSServer(nil)
	defer fixture.Close()
	roots := x509.NewCertPool()
	roots.AddCert(fixture.Certificate())
	if err := ca.AddCertificate(string(fixture.Certificate().Raw)); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(ca.ResetCertificate)
	return fixture.TLS.Certificates[0], roots
}

func TestDNSProtocolsEncrypted(t *testing.T) {
	cert, roots := dnsTestCert(t)
	var dot, doq atomic.Int32
	listener, err := tls.Listen("tcp4", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	srv := &dns.Server{Listener: listener, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, m *dns.Msg) {
		dot.Add(1)
		_ = w.WriteMsg(fixedDNS(m, []string{"192.0.2.12"}, 60))
	})}
	go srv.ActivateAndServe()
	defer srv.Shutdown()
	ql, err := quic.ListenAddr("127.0.0.1:0", &qtls.Config{Certificates: []qtls.Certificate{{Certificate: cert.Certificate, PrivateKey: cert.PrivateKey}}, NextProtos: []string{"doq"}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer ql.Close()
	go func() {
		for {
			conn, err := ql.Accept(t.Context())
			if err != nil {
				return
			}
			go func() {
				for {
					stream, err := conn.AcceptStream(t.Context())
					if err != nil {
						return
					}
					data, err := io.ReadAll(io.LimitReader(stream, 65538))
					m := new(dns.Msg)
					if err != nil || len(data) < 2 || int(binary.BigEndian.Uint16(data)) != len(data)-2 || m.Unpack(data[2:]) != nil || m.Id != 0 {
						_ = conn.CloseWithError(1, "bad query")
						return
					}
					wire, _ := fixedDNS(m, []string{"192.0.2.12"}, 60).Pack()
					doq.Add(1)
					_, _ = stream.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(wire))), wire...))
					_ = stream.Close()
				}
			}()
		}
	}()
	for _, tc := range []struct {
		transport, network, address string
		calls                       *atomic.Int32
	}{
		{"DoT", "tls", listener.Addr().String(), &dot}, {"DoQ", "quic", ql.Addr().String(), &doq},
	} {
		t.Run(tc.transport, func(t *testing.T) {
			_, port, _ := net.SplitHostPort(tc.address)
			s := dnsServer{Transport: tc.transport, Address: "example.com:" + port, Bootstrap: "127.0.0.1", Route: "direct", roots: roots}
			compareDNS(t, native.NameServer{Net: tc.network, Addr: tc.address}, s, tc.calls)
			s.Address = "wrong.example.org:" + port
			report := new(dnsReport)
			_, err := new(dnsConfig).exchange(t.Context(), new(dns.Msg).SetQuestion("probe.example.org.", dns.TypeA), s, report)
			if err == nil || tc.calls.Load() != 3 || len(report.Attempts) != 1 || report.Attempts[0].Failure != "certificate" {
				t.Fatal("bad certificate not classified", report.Attempts)
			}
		})
	}
}

func TestDNSProtocolsDoH(t *testing.T) {
	_, roots := dnsTestCert(t)
	var posts, gets, redirects atomic.Int32
	target := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		redirects.Add(1)
		w.WriteHeader(http.StatusForbidden)
	})
	other := httptest.NewServer(target)
	secure := httptest.NewTLSServer(target)
	defer secure.Close()
	defer other.Close()
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var data []byte
		if r.Method == http.MethodPost && r.URL.RawQuery == "" && r.Header.Get("Content-Type") == "application/dns-message" {
			posts.Add(1)
			data, _ = io.ReadAll(r.Body)
		} else if r.Method == http.MethodGet {
			gets.Add(1)
			data, _ = base64.RawURLEncoding.DecodeString(r.URL.Query().Get("dns"))
		}
		m := new(dns.Msg)
		if m.Unpack(data) != nil {
			w.WriteHeader(400)
			return
		}
		reply := fixedDNS(m, []string{"192.0.2.12"}, 60)
		w.Header().Set("Content-Type", "application/dns-message")
		switch r.URL.Path {
		case "/redirect":
			http.Redirect(w, r, other.URL, 302)
			return
		case "/cross":
			http.Redirect(w, r, secure.URL, 307)
			return
		case "/media":
			w.Header().Set("Content-Type", "text/plain")
		case "/id":
			reply.Id++
		case "/question":
			reply.Question[0].Name = "wrong.example.org."
		case "/post":
			if r.Method != "POST" {
				w.WriteHeader(405)
				return
			}
		}
		wire, _ := reply.Pack()
		if r.URL.Path == "/large" {
			wire = append(wire, make([]byte, 65536)...)
		}
		_, _ = w.Write(wire)
	}))
	defer srv.Close()
	p := new(dohPool)
	defer p.close()
	c := dnsConfig{pool: p}
	for path, want := range map[string]string{"post": "", "redirect": "http", "cross": "http", "media": "content", "id": "invalid", "question": "invalid", "large": "invalid"} {
		s := dnsServer{roots: roots, Transport: "DoH", Address: srv.URL + "/" + path, Route: "direct"}
		report := new(dnsReport)
		reply, _ := c.exchange(t.Context(), new(dns.Msg).SetQuestion("probe.example.org.", dns.TypeA), s, report)
		if len(report.Attempts) != 1 || report.Attempts[0].Failure != want || (reply != nil) != (want == "") {
			t.Fatal(path, report.Attempts)
		}
	}
	if posts.Load() != 7 || redirects.Load() != 0 || gets.Load() != 0 {
		t.Fatal("DoH request boundary")
	}
	// The native GET accepts a wrong media type, excess data and an unrelated
	// question. Never forward the test queries to an external service.
	for _, path := range []string{"media", "large", "question"} {
		resolver := native.NewResolver(native.Config{Main: []native.NameServer{{Net: "https", Addr: srv.URL + "/" + path}}})
		q := new(dns.Msg).SetQuestion("probe.example.org.", dns.TypeA)
		reply, err := resolver.ExchangeContext(t.Context(), q)
		resolver.ResetConnection()
		if err != nil || reply == nil {
			t.Fatalf("native %s behavior changed", path)
		}
	}
	if gets.Load() != 3 {
		t.Fatal("native GET count", gets.Load())
	}
	for _, path := range []string{"post", "redirect", "cross", "id"} {
		before, sent := redirects.Load(), gets.Load()
		resolver := native.NewResolver(native.Config{Main: []native.NameServer{{Net: "https", Addr: srv.URL + "/" + path}}})
		reply, err := resolver.ExchangeContext(t.Context(), new(dns.Msg).SetQuestion("probe.example.org.", dns.TypeA))
		resolver.ResetConnection()
		followed := redirects.Load() - before
		t.Logf("native %s GET=%d target=%d accepted=%v", path, gets.Load()-sent, followed, err == nil && reply != nil)
		if gets.Load() == sent || err == nil || ((path == "cross" || path == "redirect") && followed == 0) {
			t.Fatal("unexpected native DoH behavior", path)
		}
	}
}

// Drive the actual worker, which always creates an OPT RR. Pack mutates that
// record even when all callers use the same ID, flags and return code.
func TestDNSParallelWorkerEDNS(t *testing.T) {
	for _, fallback := range []bool{false, true} {
		arrived := make(chan struct{}, 2)
		release := make(chan struct{})
		c := &dnsConfig{Parallel: true, Plaintext: true, Primary: []string{"a", "b"}, Fallback: "backup"}
		for _, id := range c.Primary {
			l, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			srv := &dns.Server{Listener: l, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
				if opt := q.IsEdns0(); opt == nil || !opt.Do() || !q.CheckingDisabled {
					t.Error("lost DNSSEC flags")
				}
				arrived <- struct{}{}
				<-release
				r := new(dns.Msg).SetRcode(q, dns.RcodeServerFailure)
				if id == "a" && !fallback {
					r = fixedDNS(q, []string{"192.0.2.12"}, 30)
				}
				_ = w.WriteMsg(r)
			})}
			go srv.ActivateAndServe()
			t.Cleanup(func() { srv.Shutdown(); l.Close() })
			c.Servers = append(c.Servers, dnsServer{ID: id, Transport: "TCP", Address: l.Addr().String(), Route: "direct", Enabled: true})
		}
		var backups atomic.Int32
		c.Servers = append(c.Servers, dnsPolicyServer(t, "backup", func(q *dns.Msg) *dns.Msg {
			backups.Add(1)
			return fixedDNS(q, []string{"192.0.2.13"}, 30)
		}))
		e := newDNS()
		e.install(c)
		q := new(dns.Msg).SetQuestion("worker.example.org.", dns.TypeA)
		q.SetEdns0(1232, true)
		q.CheckingDisabled = true
		done := make(chan *dns.Msg, 1)
		go func() { done <- e.answer(q, "system") }()
		for range 2 {
			select {
			case <-arrived:
			case <-time.After(2 * time.Second):
				close(release)
				t.Fatal("parallel worker missing")
			}
		}
		close(release)
		result := answerIPs(<-done)
		want, count := "192.0.2.12", int32(0)
		if fallback {
			want, count = "192.0.2.13", 1
		}
		if len(result) != 1 || result[0] != want || backups.Load() != count {
			t.Fatal("unexpected answer or backup traffic")
		}
	}
}

// Hold a real ClientHello until a parallel DNS response wins. The same
// pool must be able to redial and reuse HTTP/2 after the stalled handshake.
func TestDNSDoHCancelHandshake(t *testing.T) {
	var requests, connections atomic.Int32
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, err := io.ReadAll(r.Body)
		q := new(dns.Msg)
		if err != nil || r.ProtoMajor != 2 || q.Unpack(b) != nil {
			t.Error("expected HTTP/2 query")
			return
		}
		requests.Add(1)
		wire, _ := fixedDNS(q, []string{"192.0.2.13"}, 60).Pack()
		w.Header().Set("Content-Type", "application/dns-message")
		w.Write(wire)
	}))
	srv.Config.ConnState = func(_ net.Conn, state http.ConnState) {
		if state == http.StateNew {
			connections.Add(1)
		}
	}
	l := srv.Listener
	defer l.Close()
	hello, closed := make(chan struct{}), make(chan struct{})
	go func() {
		conn, err := l.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		conn.SetDeadline(time.Now().Add(dnsAttempt + time.Second))
		var header [5]byte
		if _, err = io.ReadFull(conn, header[:]); err != nil || header[0] != 22 {
			return
		}
		if _, err = io.CopyN(io.Discard, conn, int64(binary.BigEndian.Uint16(header[3:]))); err != nil {
			return
		}
		close(hello)
		if _, err = io.Copy(io.Discard, conn); !os.IsTimeout(err) {
			close(closed)
		}
	}()
	other := dnsPolicyServer(t, "fast", func(q *dns.Msg) *dns.Msg {
		select {
		case <-hello:
		case <-time.After(2 * time.Second):
			t.Error("no TLS ClientHello")
		}
		return fixedDNS(q, []string{"192.0.2.12"}, 30)
	})
	_, roots := dnsTestCert(t)
	s := dnsServer{ID: "tls", Transport: "DoH", Address: "https://" + l.Addr().String() + "/dns-query", Route: "direct", Enabled: true, roots: roots}
	c := &dnsConfig{pool: &dohPool{}, Parallel: true, Plaintext: true, Primary: []string{"tls", "fast"}, Servers: []dnsServer{s, other}}
	defer c.pool.close()
	e := newDNS()
	e.install(c)
	q := new(dns.Msg).SetQuestion("worker.example.org.", dns.TypeA)
	if got := answerIPs(e.answer(q, "system")); len(got) != 1 || got[0] != "192.0.2.12" {
		t.Fatal("parallel winner missing")
	}
	select {
	case <-closed:
	case <-time.After(500 * time.Millisecond):
		t.Fatal("cancelled TLS handshake still active")
	}
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()
	for range 2 {
		r, err := c.exchange(t.Context(), q, s, nil)
		if got := answerIPs(r); err != nil || len(got) != 1 || got[0] != "192.0.2.13" {
			t.Fatal("redial failed")
		}
	}
	if requests.Load() != 2 || connections.Load() != 1 {
		t.Fatal("lost HTTP/2 reuse")
	}
}
