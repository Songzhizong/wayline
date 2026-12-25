package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/miekg/dns"
)

// Only the utun transport is omitted. The DNS relay, redir-host mapping,
// tunnel metadata preprocessing, rules, and both TCP endpoints are real.
func TestDailyTUNDNSRouting(t *testing.T) {
	dnsTestDirectory(t)
	t.Setenv("WAYLINE_TUN_SESSION", "")
	dailyResolver.begin(linkedResolver{resolver.SystemResolver, "rule"})
	defer dailyResolver.current.Store(nil)
	oldService, oldMapper := resolver.DefaultService, resolver.DefaultHostMapper
	defer func() { resolver.DefaultService, resolver.DefaultHostMapper = oldService, oldMapper }()
	if _, ok := (dnsGuard{}).admission(); ok {
		t.Fatal("missing DNS worker admitted")
	}
	link, err := serveLink("rule", func(c *net.UnixConn) {
		client := &dns.Conn{Conn: c}
		if q, err := client.ReadMsg(); err == nil {
			_ = client.WriteMsg(fixedDNS(q, []string{"192.0.2.12"}, 60))
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer link.Close()
	resolver.DefaultService, resolver.DefaultHostMapper = &dailyResolver, &dailyResolver
	var direct, proxy atomic.Int32
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		direct.Add(1)
		fmt.Fprint(w, "direct")
	}))
	defer origin.Close()
	relay := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect {
			t.Error("expected CONNECT")
			return
		}
		proxy.Add(1)
		c, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(2 * time.Second))
		rw.WriteString("HTTP/1.1 200 OK\r\n\r\n")
		rw.Flush()
		if _, err := http.ReadRequest(rw.Reader); err == nil {
			rw.WriteString("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nproxy")
			rw.Flush()
		}
	}))
	defer relay.Close()
	cfg, _, code := runtimeConfig([]byte(fmt.Sprintf(`mode: rule
mixed-port: 8000
sniffer:
  enable: true
  override-destination: false
  sniff:
    HTTP: {ports: ["80", "8080"]}
    TLS: {ports: ["443", "8443"]}
    QUIC: {ports: ["443"]}
proxies: [{name: wl_n_test, type: http, server: 127.0.0.1, port: %d}]
rules: ['DOMAIN,blocked.example.org,REJECT', 'DOMAIN,direct.example.org,DIRECT', 'NETWORK,UDP,wl_n_test', 'NETWORK,UDP,REJECT', 'MATCH,wl_n_test']
`, relay.Listener.Addr().(*net.TCPAddr).Port)))
	if code != "" {
		t.Fatal(code)
	}
	addr := origin.Listener.Addr().(*net.TCPAddr).AddrPort()
	// The native mapper intentionally ignores loopback answers. Redirect
	// DIRECT only after rule selection so no test packet can leave the host.
	original := cfg.Proxies["DIRECT"]
	cfg.Proxies["DIRECT"] = dnsTestProxy{Proxy: original, dial: func(ctx context.Context) (C.Conn, error) {
		return original.DialContext(ctx, &C.Metadata{NetWork: C.TCP, DstIP: addr.Addr(), DstPort: addr.Port()})
	}}
	serviceTestRuntime(t, cfg)
	for _, label := range []string{"proxy", "direct", "blocked"} {
		domain := label + ".example.org"
		q := new(dns.Msg).SetQuestion(domain+".", dns.TypeA)
		payload, _ := q.Pack()
		answer, err := resolver.RelayDnsPacket(t.Context(), payload, make([]byte, 2048))
		var msg dns.Msg
		host, ok := resolver.FindHostByIP(singleTargetIP)
		if err != nil || msg.Unpack(answer) != nil || len(answerIPs(&msg)) != 1 || !ok || host != domain {
			t.Fatalf("missing real-IP mapping for %s", label)
		}
		client, conn := net.Pipe()
		client.SetDeadline(time.Now().Add(3 * time.Second))
		done := make(chan struct{})
		go func() {
			defer close(done)
			tunnel.Tunnel.HandleTCPConn(conn, &C.Metadata{Type: C.TUN, NetWork: C.TCP, DstIP: singleTargetIP, DstPort: addr.Port()})
		}()
		fmt.Fprintf(client, "GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", domain)
		data, err := io.ReadAll(client)
		client.Close()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Fatal("tunnel did not exit")
		}
		if err != nil || (label == "blocked" && len(data) != 0) || (label != "blocked" && !strings.Contains(string(data), label)) {
			t.Fatalf("wrong %s response: %d bytes, %v", label, len(data), err)
		}
	}
	if direct.Load() != 1 || proxy.Load() != 1 {
		t.Fatal("unexpected endpoint delivery")
	}
}
