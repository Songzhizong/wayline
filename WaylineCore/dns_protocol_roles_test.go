package main

import (
	"context"
	"net"
	"os"
	"sync/atomic"
	"testing"
	"time"

	native "github.com/metacubex/mihomo/dns"
	"github.com/miekg/dns"
)

// A real loopback upstream per role. Even lookup of a nameserver host
// must stay in the lab, so the default resolver returns only loopback.
func nativeUDP(t *testing.T, handler func(*dns.Msg) *dns.Msg) []native.NameServer {
	t.Helper()
	pc, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := &dns.Server{PacketConn: pc, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
		_ = w.WriteMsg(handler(q))
	})}
	go srv.ActivateAndServe()
	t.Cleanup(func() { srv.Shutdown(); pc.Close() })
	return []native.NameServer{{Net: "udp", Addr: pc.LocalAddr().String()}}
}

func TestDNSProtocolResolverRoles(t *testing.T) {
	var requests [4]atomic.Int32
	config := native.Config{}
	for i, servers := range []*[]native.NameServer{&config.Default, &config.Main, &config.ProxyServer, &config.DirectServer} {
		*servers = nativeUDP(t, func(q *dns.Msg) *dns.Msg {
			requests[i].Add(1)
			return fixedDNS(q, []string{"127.0.0.1"}, 30)
		})
	}
	_, port, _ := net.SplitHostPort(config.Main[0].Addr)
	config.Main[0].Addr = "ns.example.org:" + port
	rs := native.NewResolver(config)
	defer rs.ResetConnection()
	for _, r := range []*native.Resolver{rs.Resolver, rs.ProxyResolver, rs.DirectResolver} {
		if _, err := r.LookupIPv4(t.Context(), "127.0.0.1"); err != nil {
			t.Fatal(err)
		}
		if _, err := r.LookupIPv4(t.Context(), "probe.example.org"); err != nil {
			t.Fatal(err)
		}
	}
	for i := range requests {
		if requests[i].Load() != 1 {
			t.Errorf("role %d queries: %d", i, requests[i].Load())
		}
	}
}

func TestDNSProtocolDualStack(t *testing.T) {
	// Hold one family behind a barrier. An A result starts the AAAA
	// wait timer; a ready AAAA result cannot end a pending A lookup.
	for _, slow := range []uint16{dns.TypeA, dns.TypeAAAA} {
		arrived := make(chan uint16, 4)
		release := make(chan struct{})
		finished := make(chan struct{}, 2)
		servers := nativeUDP(t, func(q *dns.Msg) *dns.Msg {
			kind := q.Question[0].Qtype
			arrived <- kind
			if kind == slow {
				<-release
			}
			finished <- struct{}{}
			return fixedDNS(q, []string{"192.0.2.12", "2001:db8::1"}, 30)
		})
		r := native.NewResolver(native.Config{Main: servers, IPv6: true, IPv6Timeout: 40})
		result := make(chan int, 1)
		go func() { ips, _ := r.LookupIP(t.Context(), "probe.example.org"); result <- len(ips) }()
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		for range 2 {
			select {
			case <-arrived:
			case <-ctx.Done():
				close(release)
				cancel()
				t.Fatal("dual-stack request missing")
			}
		}
		if slow == dns.TypeAAAA {
			select {
			case n := <-result:
				if n != 1 {
					t.Error("late AAAA included")
				}
			case <-ctx.Done():
				t.Error("AAAA timeout ignored")
			}
			close(release)
		} else {
			select {
			case <-result:
				close(release)
				cancel()
				t.Fatal("A wait skipped")
			case <-time.After(80 * time.Millisecond):
			}
			close(release)
			if <-result != 2 {
				t.Error("ready AAAA omitted")
			}
		}
		<-finished
		<-finished
		cancel()
		r.ResetConnection()
	}
}

type observedDNSClient struct {
	entered chan context.Context
	release chan struct{}
	done    chan struct{}
}

func (*observedDNSClient) Address() string  { return "example.org" }
func (*observedDNSClient) ResetConnection() {}
func (c *observedDNSClient) ExchangeContext(ctx context.Context, q *dns.Msg) (*dns.Msg, error) {
	c.entered <- ctx
	select {
	case <-c.release:
	case <-ctx.Done():
	}
	c.done <- struct{}{}
	return fixedDNS(q, []string{"192.0.2.12"}, 30), nil
}
func TestDNSProtocolNativeCancellation(t *testing.T) {
	c := &observedDNSClient{make(chan context.Context, 4), make(chan struct{}), make(chan struct{}, 4)}
	r := native.NewResolverFromClient(c)
	ctx, cancel := context.WithCancel(t.Context())
	returned := make(chan error, 1)
	go func() { _, err := r.LookupIPv4(ctx, "probe.example.org"); returned <- err }()
	underlying := <-c.entered
	cancel()
	if <-returned != context.Canceled {
		t.Error("caller was not cancelled")
	}
	select {
	case <-underlying.Done():
		t.Error("underlying behavior changed")
	case <-time.After(50 * time.Millisecond):
	}
	close(c.release)
	select {
	case <-c.done:
	case <-time.After(time.Second):
		t.Fatal("worker stuck")
	}
}

func TestDNSProtocolECH(t *testing.T) {
	var calls atomic.Int32
	servers := nativeUDP(t, func(q *dns.Msg) *dns.Msg {
		calls.Add(1)
		r := new(dns.Msg).SetReply(q)
		r.Answer = []dns.RR{&dns.HTTPS{SVCB: dns.SVCB{
			Hdr:      dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeHTTPS, Class: dns.ClassINET, Ttl: 60},
			Priority: 1, Target: ".", Value: []dns.SVCBKeyValue{&dns.SVCBECHConfig{ECH: []byte{1, 2, 3}}},
		}}}
		return r
	})
	r := native.NewResolver(native.Config{Main: servers})
	data, err := r.ResolveECH(t.Context(), "probe.example.org")
	if err != nil || len(data) != 3 || calls.Load() != 1 {
		t.Fatal("native HTTPS query failed")
	}
	// A linked resolver must not bypass the Wayline policy for ECH.
	dir, err := os.MkdirTemp("/private/tmp", "wl-ech-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	t.Setenv("WAYLINE_DNS_DIR", dir)
	listener, err := serveLink("rule", func(c *net.UnixConn) { t.Error("unexpected ECH query") })
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	link := linkedResolver{Resolver: r.Resolver, role: "rule"}
	if _, err := link.ResolveECH(t.Context(), "private.example.org"); err == nil || calls.Load() != 1 {
		t.Fatal("linked ECH escaped")
	}
}
