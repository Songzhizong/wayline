//go:build wayline_loopback

package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	"github.com/miekg/dns"
)

// Run the real cold-start sequence in a child. Both resolver paths and
// the HTTP proxy terminate here, including on the pre-link failure path.
func TestDNSColdHealth(t *testing.T) {
	if os.Getenv("WAYLINE_TEST_COLD_HEALTH") == "" {
		ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestDNSColdHealth$", "-test.v")
		dir, err := os.MkdirTemp("/private/tmp", "wl-test-")
		if err != nil {
			t.Fatal(err)
		}
		defer os.RemoveAll(dir)
		cmd.Dir = dir
		cmd.Env = append(os.Environ(), "WAYLINE_TEST_COLD_HEALTH=1")
		if output, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("startup failed: %v\n%s", err, output)
		} else {
			t.Log(string(output))
		}
		return
	}
	dnsTestDirectory(t)
	resolver.SystemResolver = linkedResolver{resolver.SystemResolver, "system"}
	var node, system atomic.Int32
	e := newDNS()
	old := &dnsConfig{Version: "retired"}
	e.install(old)
	nodeQuery := make(chan struct{}, 8)
	nodeLink, err := serveLink("node", func(c *net.UnixConn) {
		nodeQuery <- struct{}{}
		e.handleCore("node")(c)
	})
	if err != nil {
		t.Fatal(err)
	}
	defer nodeLink.Close()
	standin, err := serveLink("system", func(c *net.UnixConn) {
		system.Add(1)
		stream := &dns.Conn{Conn: c}
		if q, err := stream.ReadMsg(); err == nil {
			_ = stream.WriteMsg(fixedDNS(q, []string{loopback}, 1))
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer standin.Close()
	upstream := dnsPolicyServer(t, "local", func(q *dns.Msg) *dns.Msg {
		if len(q.Question) != 1 || q.Question[0].Name != "node.example.org." || q.Question[0].Qtype != dns.TypeA {
			t.Error("unexpected node lookup")
			return nil
		}
		node.Add(1)
		return fixedDNS(q, []string{loopback}, 1)
	})
	heads := make(chan struct{}, 8)
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect || r.Host != "127.0.0.1:8080" {
			t.Error("unexpected target")
			return
		}
		conn, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.Close()
		conn.SetDeadline(time.Now().Add(3 * time.Second))
		rw.WriteString("HTTP/1.1 200 OK\r\n\r\n")
		rw.Flush()
		req, err := http.ReadRequest(rw.Reader)
		if err != nil || req.Method != http.MethodHead || req.URL.Path != "/204" {
			t.Error("unexpected probe")
			return
		}
		io.WriteString(conn, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
		heads <- struct{}{}
	}))
	defer proxy.Close()
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := l.Addr().(*net.TCPAddr).Port
	l.Close()
	payload := fmt.Sprintf(`
mode: rule
port: %d
ipv6: false
unified-delay: false
proxies:
  - {name: Domain, type: http, server: node.example.org, port: %[2]d}
  - {name: Numeric, type: http, server: 127.0.0.1, port: %[2]d}
proxy-providers:
  Pool:
    type: inline
    health-check: {enable: true, url: 'http://127.0.0.1:8080/204', interval: 60}
    payload:
      - {name: Pooled, type: http, server: node.example.org, port: %[2]d}
proxy-groups:
  - {name: Speed, type: url-test, proxies: [Domain, Numeric], empty-fallback: REJECT, url: 'http://127.0.0.1:8080/204', interval: 60}
  - {name: Fallback, type: fallback, proxies: [Domain, Numeric], empty-fallback: REJECT, url: 'http://127.0.0.1:8080/204', interval: 60}
  - {name: Select, type: select, use: [Pool], empty-fallback: REJECT}
rules: ['MATCH,REJECT']
`, port, proxy.Listener.Addr().(*net.TCPAddr).Port)
	in, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stdin = in
	defer in.Close()
	defer w.Close()
	if _, err = w.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(payload))), payload...)); err != nil {
		t.Fatal(err)
	}
	ready, out := io.Pipe()
	done := make(chan string, 1)
	go func() { done <- serveCore(json.NewEncoder(out), false); out.Close() }()
	var event map[string]string
	if json.NewDecoder(ready).Decode(&event) != nil || event["event"] != "ready" {
		t.Fatal("not ready", <-done)
	}
	// The parent must receive ready before it can authorize this graph.
	select {
	case <-nodeQuery:
	case <-time.After(2 * time.Second):
		t.Fatal("no linked health request")
	}
	version, err := os.Readlink(linkPath("dns-version"))
	if err != nil || version == "" {
		t.Fatal("missing graph version")
	}
	e.install(&dnsConfig{Version: version, Node: "local", Servers: []dnsServer{upstream}, Plaintext: true})
	for range 5 {
		select {
		case <-heads:
		case <-time.After(3 * time.Second):
			t.Fatalf("missing cold health request, node=%d system=%d", node.Load(), system.Load())
		}
	}
	w.Close()
	if code := <-done; code != "" || node.Load() != 3 || system.Load() != 0 || len(heads) != 0 {
		t.Fatalf("cold startup %s node=%d system=%d extra=%d", code, node.Load(), system.Load(), len(heads))
	}
}
