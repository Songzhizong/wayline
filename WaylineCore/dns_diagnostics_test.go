package main

import (
	"bytes"
	"context"
	"crypto/x509"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/miekg/dns"
)

func TestDNSProbeAllowsSlowRetry(t *testing.T) {
	if dnsAttempt != 5*time.Second {
		t.Fatal("wrong attempt timeout")
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var calls atomic.Int32
	server := &dns.Server{Listener: listener, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
		if calls.Add(1) == 1 {
			time.Sleep(5200 * time.Millisecond)
			return
		}
		time.Sleep(2600 * time.Millisecond)
		w.WriteMsg(fixedDNS(q, []string{"192.0.2.12"}, 60))
	})}
	go server.ActivateAndServe()
	defer server.Shutdown()
	_, port, _ := net.SplitHostPort(listener.Addr().String())
	s := dnsServer{ID: "test", Transport: "TCP", Address: "dns.example.org:" + port, Bootstrap: "127.0.0.1 127.0.0.1", Route: "direct"}
	cmd := dnsCommand{Domain: "example.org", Kind: "A", Tests: []dnsServer{s}}
	row := cmd.probe()[0]
	attempts := row.Probe.Attempts
	if len(attempts) != 2 || attempts[0].Failure != "timeout" || attempts[0].Stage != "response" || attempts[0].MS < 4900 ||
		attempts[1].Failure != "" || row.Status != "NOERROR" || row.MS < 7500 {
		t.Fatalf("incomplete retry: %+v", attempts)
	}
}

func TestDNSProbeReportsActualChainAndPolicy(t *testing.T) {
	dir, err := os.MkdirTemp("/private/tmp", "wld-test-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	t.Setenv("WAYLINE_DNS_DIR", dir)
	listener, err := serveLink("dial", func(c *net.UnixConn) {
		var req dnsDial
		if json.NewDecoder(c).Decode(&req) != nil || req.Route != "group" {
			return
		}
		if (dnsDialReply{Chain: []string{"exit", "group"}}).write(c) != nil {
			return
		}
		conn := dns.Conn{Conn: c}
		if q, err := conn.ReadMsg(); err == nil {
			conn.WriteMsg(fixedDNS(q, []string{"192.0.2.12"}, 60))
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	s := dnsServer{ID: "test", Name: "Example", Enabled: true, Transport: "TCP", Address: "192.0.2.12", Route: "main"}
	cfg := dnsConfig{Servers: []dnsServer{s}, Primary: []string{"test"}, Plaintext: true, Routes: map[string]string{"main": "group"}}
	cmd := dnsCommand{Config: cfg, Domain: "example.org", Kind: "A", Tests: []dnsServer{{ID: "policy"}, s}}
	for i, row := range cmd.probe() {
		if row.Status != "NOERROR" || row.Probe.Policy != (i == 0) || len(row.Probe.Attempts) != 1 {
			t.Fatal("missing probe", i, row.Status)
		}
		a := row.Probe.Attempts[0]
		if strings.Join(a.Chain, ",") != "exit,group" || a.Route != "group" {
			t.Fatal("incorrect outbound", a)
		}
	}
	cmd.Config.Routes = nil
	for _, row := range cmd.probe() {
		if len(row.Probe.Attempts) != 1 || row.Probe.Attempts[0].Failure != "route" || row.Probe.Attempts[0].Route == "direct" {
			t.Fatal("missing route was not reported")
		}
	}
}

func TestDNSProbeFailureClassification(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(503) }))
	defer srv.Close()
	s := dnsServer{ID: "test", Transport: "DoH", Address: srv.URL, Route: "direct"}
	cmd := dnsCommand{Domain: "example.org", Kind: "A", Tests: []dnsServer{s}}
	row := cmd.probe()[0]
	a := row.Probe.Attempts[0]
	if a.Stage != "tls" || a.Failure != "certificate" {
		t.Fatal(a)
	}
	cmd.Tests[0].roots = x509.NewCertPool()
	cmd.Tests[0].roots.AddCert(srv.Certificate())
	a = cmd.probe()[0].Probe.Attempts[0]
	if a.Failure != "http" || a.Code != 503 {
		t.Fatal(a)
	}
	q := new(dns.Msg).SetQuestion("example.org.", dns.TypeA)
	f := classifyDNSFailure(replyFailure(q, new(dns.Msg).SetRcode(q, dns.RcodeServerFailure)))
	if f.kind != "rcode" || f.code != 2 {
		t.Fatal(f)
	}
	if classifyDNSFailure(context.DeadlineExceeded).kind != "timeout" {
		t.Fatal("timeout")
	}
	report := &dnsReport{}
	report.finish(report.begin(s, "tcp"), errors.New("sensitive error from login.example.org"))
	data, _ := json.Marshal(report)
	if bytes.Contains(data, []byte("sensitive")) || bytes.Contains(data, []byte("login.example.org")) {
		t.Fatal("raw errors must never be exported")
	}
}

func TestDNSDialReplyPreservesTunnelBytes(t *testing.T) {
	var buf bytes.Buffer
	if err := (dnsDialReply{Chain: []string{"exit"}}).write(&buf); err != nil {
		t.Fatal(err)
	}
	buf.WriteString("payload")
	reply, err := readDNSDialReply(&buf)
	rest, _ := io.ReadAll(&buf)
	if err != nil || len(reply.Chain) != 1 || string(rest) != "payload" {
		t.Fatal("reply consumed tunnel data")
	}
}

func TestDNSHTTPSIsolation(t *testing.T) {
	cmd := dnsCommand{Op: "https", Domain: "verify.example.org", Addresses: []string{"127.0.0.1", "::1", "::ffff:127.0.0.1", "192.168.0.1", "fe80::1", "invalid"}}
	got := cmd.verifyHTTPS(t.Context(), nil, 0)
	if !got.OK || len(got.Web) != len(cmd.Addresses) || len(got.Records) != 0 {
		t.Fatal("incomplete independent results")
	}
	for _, item := range got.Web {
		if item.Failure != "skipped" || item.Code != 0 || item.MS != 0 {
			t.Fatal("non-public target was dialed")
		}
	}
	cmd.Follow = true
	if cmd.verifyHTTPS(t.Context(), nil, 0).OK {
		t.Fatal("missing live graph fell back to direct")
	}
	cmd.Follow = false
	cmd.Config.Protected = "example.org"
	if cmd.verifyHTTPS(t.Context(), nil, 0).OK {
		t.Fatal("private name admitted")
	}
	cmd.Config.Protected = ""
	cmd.Config.egress = &dnsExit{index: 1, valid: func() bool { return false }}
	cmd.Addresses = []string{"192.0.2.10", "2001:db8::1"}
	for _, item := range cmd.verifyHTTPS(t.Context(), nil, 0).Web {
		if item.Failure == "" || item.Stage != "tcp" {
			t.Fatal("revoked direct exit was used")
		}
	}
}

func TestDNSHTTPSResponse(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.Method != http.MethodHead || r.URL.Path != "/" {
			t.Error("unexpected request")
		}
		w.Header().Set("Location", "/redirect")
		w.WriteHeader(http.StatusFound)
	}))
	defer server.Close()
	req, err := http.NewRequestWithContext(t.Context(), http.MethodHead, server.URL+"/", nil)
	if err != nil {
		t.Fatal(err)
	}
	info := httpsResponse(server.Client().Transport.(*http.Transport), req)
	if calls.Load() != 1 || info.Code != 302 || info.Failure != "" {
		t.Fatalf("redirect followed or lost: %+v", info)
	}
	info = httpsResponse(&http.Transport{}, req)
	if calls.Load() != 1 || info.Failure != "certificate" || info.Stage != "tls" {
		t.Fatalf("certificate failure lost: %+v", info)
	}
}
