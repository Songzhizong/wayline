package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httptrace"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	quic "github.com/metacubex/quic-go"
	qtls "github.com/metacubex/tls"
	"github.com/miekg/dns"
)

// Run the real client against a loopback resolver. Hold the server in
// ClientHello, before any query can be delivered to the handler.
func gatedDNSServer(t *testing.T, protocol string, hello func(), answer func(*dns.Msg) *dns.Msg) dnsServer {
	t.Helper()
	cert, roots := dnsTestCert(t)
	s := dnsServer{roots: roots, Transport: protocol, Route: "direct", ID: "old", Enabled: true}
	cfg := &tls.Config{Certificates: []tls.Certificate{cert}, GetConfigForClient: func(*tls.ClientHelloInfo) (*tls.Config, error) {
		hello()
		return nil, nil
	}}
	switch protocol {
	case "DoH":
		srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			wire, err := io.ReadAll(r.Body)
			q := new(dns.Msg)
			if err != nil || r.Method != http.MethodPost || q.Unpack(wire) != nil {
				t.Error("invalid DNS POST")
				return
			}
			reply, _ := answer(q).Pack()
			w.Header().Set("Content-Type", "application/dns-message")
			w.Write(reply)
		}))
		srv.TLS = cfg
		srv.StartTLS()
		t.Cleanup(srv.Close)
		s.Address = srv.URL
	case "DoT":
		l, err := tls.Listen("tcp4", "127.0.0.1:0", cfg)
		if err != nil {
			t.Fatal(err)
		}
		srv := &dns.Server{Listener: l, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
			w.WriteMsg(answer(q))
		})}
		go srv.ActivateAndServe()
		t.Cleanup(func() { srv.Shutdown(); l.Close() })
		s.Address = l.Addr().String()
	case "DoQ":
		l, err := quic.ListenAddr("127.0.0.1:0", &qtls.Config{
			Certificates: []qtls.Certificate{{Certificate: cert.Certificate, PrivateKey: cert.PrivateKey}},
			NextProtos:   []string{"doq"},
			GetConfigForClient: func(*qtls.ClientHelloInfo) (*qtls.Config, error) {
				hello()
				return nil, nil
			},
		}, nil)
		if err != nil {
			t.Fatal(err)
		}
		done := make(chan struct{})
		go func() {
			defer close(done)
			conn, err := l.Accept(t.Context())
			if err != nil {
				return
			}
			stream, err := conn.AcceptStream(t.Context())
			if err != nil {
				return
			}
			wire, err := io.ReadAll(io.LimitReader(stream, 65538))
			q := new(dns.Msg)
			if err != nil || len(wire) < 2 || int(binary.BigEndian.Uint16(wire)) != len(wire)-2 || q.Unpack(wire[2:]) != nil || q.Id != 0 {
				t.Error("invalid DoQ query")
				return
			}
			reply, _ := answer(q).Pack()
			stream.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(reply))), reply...))
			stream.Close()
		}()
		t.Cleanup(func() { l.Close(); <-done })
		s.Address = l.Addr().String()
	}
	return s
}

func TestDNSHandshakeAdmission(t *testing.T) {
	for _, protocol := range []string{"DoH", "DoT", "DoQ"} {
		for _, test := range []string{"system", "direct", "stable", "explicit"} {
			t.Run(protocol+"/"+test, func(t *testing.T) {
				dnsTestDirectory(t)
				hello, release := make(chan struct{}), make(chan struct{})
				var old, fresh atomic.Int32
				allowed := test == "stable" || test == "explicit"
				// Check again after the listeners have drained.
				t.Cleanup(func() {
					if !allowed && old.Load() != 0 {
						t.Errorf("retired DNS queries=%d", old.Load())
					}
				})
				s := gatedDNSServer(t, protocol, sync.OnceFunc(func() {
					close(hello)
					<-release
				}), func(q *dns.Msg) *dns.Msg {
					old.Add(1)
					return fixedDNS(q, []string{loopback}, 60)
				})
				b := dnsPolicyServer(t, "foreign", func(q *dns.Msg) *dns.Msg {
					fresh.Add(1)
					return fixedDNS(q, []string{loopback}, 60)
				})
				c := dnsConfig{Strategy: "smart", Foreign: b.ID, ForeignWhenConnected: true, Plaintext: true,
					Servers: []dnsServer{s, b}, Primary: []string{s.ID}, Cache: true, Capacity: 4, pool: new(dohPool)}
				defer c.pool.close()
				role := "direct"
				if test == "system" {
					role = "system"
				} else if test == "explicit" {
					c.Direct = s.ID
				}
				e := newDNS()
				e.install(&c)
				q := new(dns.Msg).SetQuestion("pending.example.org.", dns.TypeA)
				done := make(chan *dns.Msg, 1)
				go func() { done <- e.answer(q, role) }()
				select {
				case <-hello:
				case <-time.After(dnsAttempt):
					close(release)
					t.Fatal("missing ClientHello")
				}
				if old.Load() != 0 {
					t.Error("query arrived before handshake")
				}
				d := dnsRelays{}
				defer d.close()
				if test != "stable" {
					if err := d.rotate(nil); err != nil {
						close(release)
						t.Fatal(err)
					}
				}
				close(release)
				r := <-done
				t.Logf("queries=%d rcode=%d cache=%d", old.Load(), r.Rcode, len(e.cache))
				if allowed {
					if old.Load() != 1 || len(answerIPs(r)) != 1 || len(e.cache) != 1 {
						t.Fatal("valid query blocked")
					}
					return
				}
				if old.Load() != 0 || fresh.Load() != 0 || r.Rcode != dns.RcodeServerFailure || len(e.cache) != 0 {
					t.Fatal("retired query sent, returned or cached")
				}
				next := c
				next.Version, next.Routes, next.pool = d.version, map[string]string{"main": "group"}, nil
				e.install(&next)
				if len(answerIPs(e.answer(q, role))) != 1 || fresh.Load() != 1 || old.Load() != 0 {
					t.Fatal("admitted policy did not recover")
				}
			})
		}
	}
}

// A shared HTTP/2 connection can carry a domestic and a disconnected
// foreign lookup at once. Only the latter loses eligibility at rotation.
func TestDNSDoHStreamAdmission(t *testing.T) {
	dnsTestDirectory(t)
	var calls, connections atomic.Int32
	started, release := make(chan struct{}), make(chan struct{})
	resume := sync.OnceFunc(func() { close(release) })
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		wire, err := io.ReadAll(r.Body)
		if err != nil && len(wire) == 0 {
			return // stream reset before any DNS data
		}
		q := new(dns.Msg)
		if r.ProtoMajor != 2 || q.Unpack(wire) != nil {
			t.Error("invalid HTTP/2 query")
			return
		}
		if calls.Add(1) == 1 {
			close(started)
			<-release
		}
		reply, _ := fixedDNS(q, []string{loopback}, 60).Pack()
		w.Header().Set("Content-Type", "application/dns-message")
		w.Write(reply)
	}))
	srv.Config.ConnState = func(_ net.Conn, state http.ConnState) {
		if state == http.StateNew {
			connections.Add(1)
		}
	}
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()
	defer resume()
	roots := x509.NewCertPool()
	roots.AddCert(srv.Certificate())
	s := dnsServer{roots: roots, Transport: "DoH", Route: "direct", ID: "default", Address: srv.URL, Enabled: true}
	c := dnsConfig{Strategy: "smart", ForeignWhenConnected: true, Foreign: "foreign", Primary: []string{s.ID}, Domestic: []string{s.ID}, Servers: []dnsServer{s}, pool: new(dohPool)}
	defer c.pool.close()
	lookup := func(ctx context.Context, name string) *dns.Msg {
		q := new(dns.Msg).SetQuestion(dns.Fqdn(name), dns.TypeA)
		r, _ := c.upstream(ctx, q, c.plan(name, "direct"), nil)
		return r
	}
	done := make(chan *dns.Msg, 1)
	go func() { done <- lookup(t.Context(), "active.example.cn") }()
	select {
	case <-started:
	case <-time.After(dnsAttempt):
		t.Fatal("missing active stream")
	}
	d := dnsRelays{}
	defer d.close()
	ctx := httptrace.WithClientTrace(t.Context(), &httptrace.ClientTrace{GotConn: func(info httptrace.GotConnInfo) {
		if !info.Reused {
			t.Error("not a reused connection")
		}
		if err := d.rotate(nil); err != nil {
			t.Error(err)
		}
	}})
	stale := lookup(ctx, "pending.example.org")
	resume()
	active, next := <-done, lookup(t.Context(), "next.example.cn")
	t.Logf("HTTP/2 queries=%d connections=%d", calls.Load(), connections.Load())
	if d.version == "" || stale != nil || len(answerIPs(active)) != 1 || len(answerIPs(next)) != 1 ||
		calls.Load() != 2 || connections.Load() != 1 {
		t.Fatal("stale lookup sent or domestic reuse lost")
	}
}

// Rotate synchronously as the TCP dial completes, including the retry
// after a truncated UDP reply.
func TestDNSTCPAdmission(t *testing.T) {
	for _, protocol := range []string{"TCP", "UDP"} {
		t.Run(protocol, func(t *testing.T) {
			dnsTestDirectory(t)
			var udp, tcp atomic.Int32
			// Reserve the pair before starting either server. A free UDP
			// port alone can still be in use by an unrelated TCP client.
			var l net.Listener
			var pc net.PacketConn
			var err error
			for i := 0; ; i++ {
				l, err = net.Listen("tcp4", "127.0.0.1:0")
				if err != nil {
					t.Fatal(err)
				}
				if protocol == "TCP" {
					break
				}
				pc, err = net.ListenPacket("udp4", l.Addr().String())
				if err == nil {
					break
				}
				l.Close()
				if i >= 4 || !errors.Is(err, syscall.EADDRINUSE) {
					t.Fatal(err)
				}
			}
			if pc != nil {
				defer pc.Close()
				datagram := &dns.Server{PacketConn: pc, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
					udp.Add(1)
					r := new(dns.Msg).SetReply(q)
					r.Truncated = true
					w.WriteMsg(r)
				})}
				go datagram.ActivateAndServe()
				defer datagram.Shutdown()
			}
			s := dnsServer{ID: "a", Enabled: true, Route: "direct", Transport: protocol, Address: l.Addr().String()}
			defer l.Close()
			srv := &dns.Server{Listener: l, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
				tcp.Add(1)
				w.WriteMsg(fixedDNS(q, []string{loopback}, 60))
			})}
			go srv.ActivateAndServe()
			defer srv.Shutdown()
			d := dnsRelays{}
			defer d.close()
			ctx := httptrace.WithClientTrace(t.Context(), &httptrace.ClientTrace{ConnectDone: func(network, _ string, err error) {
				if network == "tcp" && err == nil {
					if err := d.rotate(nil); err != nil {
						t.Error(err)
					}
				}
			}})
			c := dnsConfig{Strategy: "smart", ForeignWhenConnected: true, Foreign: "foreign", Primary: []string{s.ID}, Servers: []dnsServer{s}, Plaintext: true}
			var entry dnsEntry
			r := c.resolve(ctx, new(dns.Msg).SetQuestion("pending.example.org.", dns.TypeA), "pending.example.org", "direct", &entry)
			var wantUDP int32
			if protocol == "UDP" {
				wantUDP = 1
			}
			t.Logf("rotated=%t udp=%d tcp=%d", d.version != "", udp.Load(), tcp.Load())
			if d.version == "" || r != nil || tcp.Load() != 0 || udp.Load() != wantUDP {
				t.Fatal("unexpected DNS send at TCP connect")
			}
		})
	}
}
