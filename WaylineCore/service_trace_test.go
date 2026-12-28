package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/adapter/outbound"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener/socks"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/ssh"
)

// The fixture listener is reachable only through the live adapter.
type liveServiceProxy struct {
	C.Proxy
	address string
	calls   atomic.Int32
}

func (p *liveServiceProxy) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	p.calls.Add(1)
	c, err := (&net.Dialer{}).DialContext(ctx, "tcp", p.address)
	if err != nil {
		return nil, err
	}
	time.Sleep(25 * time.Millisecond)
	return outbound.NewConn(c, p), nil
}

func TestServiceUsesLiveAdapter(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		time.Sleep(30 * time.Millisecond)
		w.WriteHeader(204)
	}))
	defer server.Close()
	_, port, _ := net.SplitHostPort(server.Listener.Addr().String())
	cfg, _, code := runtimeConfig([]byte("mode: rule\nport: 7890\nproxies: [{name: wl_node, type: http, server: entry.example.org, port: " + port + "}]\nrules: ['MATCH,DIRECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	live := &liveServiceProxy{Proxy: cfg.Proxies["wl_node"], address: server.Listener.Addr().String()}
	cfg.Proxies["wl_node"] = live
	rt := serviceTestRuntime(t, cfg)
	report := rt.service(context.Background(), serviceRequest{Address: "http://example.org/check", Method: "GET", Timeout: 1, Proxy: "wl_node"})
	if live.calls.Load() != 1 || report.Code != 204 || len(report.Samples) != 1 {
		t.Fatalf("live adapter skipped: %+v", report)
	}
	steps := report.Samples[0].Steps
	if len(steps) != 5 || steps[1].Phase != "tcp" || steps[2].Phase != "tunnel" || steps[2].MS < 20 || steps[4].Phase != "headers" || steps[4].MS < 25 {
		t.Fatalf("unexpected timings: %+v", steps)
	}
	data, err := json.Marshal(report.Samples)
	if err != nil || strings.Contains(string(data), "example.org") || strings.Contains(string(data), "127.0.0.1") || strings.Contains(string(data), "wl_node") {
		t.Fatal("diagnostics exposed endpoint")
	}
}

type transientServiceProxy struct {
	C.Proxy
	calls atomic.Int32
}

func (p *transientServiceProxy) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	if p.calls.Add(1) == 1 {
		return nil, errors.New("temporary fixture failure")
	}
	return p.Proxy.DialContext(ctx, m)
}

func TestServiceNativeRetry(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/start" {
			http.Redirect(w, r, "/finish", 302)
			return
		}
		if r.URL.Path == "/blocked" {
			http.Redirect(w, r, "http://127.0.0.1:1/", 302)
			return
		}
		w.WriteHeader(204)
	}))
	defer server.Close()
	cfg, _, code := runtimeConfig([]byte("mode: rule\nport: 7890\nproxies: [{name: wl_node, type: http, server: 127.0.0.1, port: 9}]\nrules: ['DST-PORT,9,wl_node','MATCH,REJECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	live := &liveServiceProxy{Proxy: cfg.Proxies["wl_node"], address: server.Listener.Addr().String()}
	adapter := &transientServiceProxy{Proxy: live}
	cfg.Proxies["wl_node"] = adapter
	rt := serviceTestRuntime(t, cfg)
	for _, proxy := range []string{"", "wl_node"} {
		adapter.calls.Store(0)
		got := rt.service(context.Background(), serviceRequest{Address: "http://127.0.0.1:9/start", Method: "GET", Timeout: 2, Proxy: proxy, Follow: true})
		if got.Code != 204 || got.Exit != "wl_node" || adapter.calls.Load() != 3 || len(got.Samples) != 3 ||
			!got.Samples[0].Failed || got.Samples[0].Retry || !got.Samples[1].Retry || got.Samples[1].Failed ||
			got.Samples[2].Hop != 1 || got.Samples[2].Retry || (proxy == "" && got.Rule == "") {
			t.Fatalf("native retry and redirect not preserved: calls=%d report=%+v", adapter.calls.Load(), got)
		}
	}
	blocked := rt.service(context.Background(), serviceRequest{Address: "http://127.0.0.1:9/blocked", Method: "GET", Timeout: 2, Follow: true})
	if blocked.Failure == "" || adapter.calls.Load() != 4 {
		t.Fatal("redirect bypassed rule matching")
	}
}

// Each ephemeral SSH server accepts only direct-tcpip channels for one loopback
// destination. Counting both hops detects a successful request that skipped one.
type sshFixture struct {
	address                    string
	proxy                      map[string]any
	sessions, channels, active atomic.Int32
}

func testSSHServer(t *testing.T, name, destination, auth string) *sshFixture {
	t.Helper()
	key := func() (ed25519.PrivateKey, ssh.Signer) {
		_, k, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		signer, err := ssh.NewSignerFromKey(k)
		if err != nil {
			t.Fatal(err)
		}
		return k, signer
	}
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	_, host := key()
	cfg := &ssh.ServerConfig{}
	cfg.AddHostKey(host)
	proxy := map[string]any{"name": name, "type": "ssh", "username": "example", "server": "127.0.0.1",
		"port": l.Addr().(*net.TCPAddr).Port, "host-key": []string{strings.TrimSpace(string(ssh.MarshalAuthorizedKey(host.PublicKey())))}}
	if auth == "password" {
		proxy["password"] = "fixture"
		cfg.PasswordCallback = func(_ ssh.ConnMetadata, p []byte) (*ssh.Permissions, error) {
			if string(p) != "fixture" {
				return nil, errors.New("unexpected password")
			}
			return nil, nil
		}
	} else {
		k, signer := key()
		var block *pem.Block
		if auth == "encrypted" {
			block, err = ssh.MarshalPrivateKeyWithPassphrase(k, "fixture", []byte("fixture"))
			proxy["private-key-passphrase"] = "fixture"
		} else {
			block, err = ssh.MarshalPrivateKey(k, "fixture")
		}
		if err != nil {
			t.Fatal(err)
		}
		proxy["private-key"] = string(pem.EncodeToMemory(block))
		cfg.PublicKeyCallback = func(_ ssh.ConnMetadata, p ssh.PublicKey) (*ssh.Permissions, error) {
			if !bytes.Equal(p.Marshal(), signer.PublicKey().Marshal()) {
				return nil, errors.New("unexpected public key")
			}
			return nil, nil
		}
	}
	h := &sshFixture{address: l.Addr().String(), proxy: proxy}
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				h.active.Add(1)
				defer h.active.Add(-1)
				server, chs, requests, err := ssh.NewServerConn(c, cfg)
				if err != nil {
					return
				}
				defer server.Close()
				h.sessions.Add(1)
				go ssh.DiscardRequests(requests)
				for r := range chs {
					var msg struct {
						Host       string
						Port       uint32
						Origin     string
						OriginPort uint32
					}
					if r.ChannelType() != "direct-tcpip" || ssh.Unmarshal(r.ExtraData(), &msg) != nil || fmt.Sprintf("%s:%d", msg.Host, msg.Port) != destination {
						r.Reject(ssh.Prohibited, "unexpected target")
						continue
					}
					dst, err := net.DialTimeout("tcp4", destination, time.Second)
					if err != nil {
						r.Reject(ssh.ConnectionFailed, "unavailable")
						continue
					}
					ch, reqs, err := r.Accept()
					if err != nil {
						dst.Close()
						continue
					}
					h.channels.Add(1)
					go ssh.DiscardRequests(reqs)
					go func() { io.Copy(dst, ch); dst.Close() }()
					go func() { io.Copy(ch, dst); ch.Close() }()
				}
			}()
		}
	}()
	return h
}

func TestServiceSSHRoutes(t *testing.T) {
	defer inbound.SetAllowedIPs(inbound.AllowedIPs())
	inbound.SetAllowedIPs([]netip.Prefix{netip.MustParsePrefix("127.0.0.1/32")})
	for _, tc := range []struct{ first, second, failure string }{
		{"password", "", ""}, {"key", "", ""}, {"password", "encrypted", ""}, {"key", "password", ""},
		{"password", "key", "host"}, {"key", "password", "password"},
		{"key", "password", "relay-host"}, {"password", "key", "forward"},
	} {
		t.Run(tc.first+"/"+tc.second+"/"+tc.failure, func(t *testing.T) {
			var hits atomic.Int32
			target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				hits.Add(1)
				w.WriteHeader(204)
			}))
			defer target.Close()
			next := target.Listener.Addr().String()
			var b *sshFixture
			if tc.second != "" {
				b = testSSHServer(t, "B", next, tc.second)
				b.proxy["dialer-proxy"] = "A"
				next = b.address
				if tc.failure == "forward" {
					next = "" // Refuse every forwarding request on A.
				}
			}
			a := testSSHServer(t, "A", next, tc.first)
			proxies := []map[string]any{a.proxy}
			exit := "A"
			if b != nil {
				if tc.failure == "relay-host" {
					a.proxy["host-key"] = b.proxy["host-key"]
				}
				if tc.failure == "host" {
					b.proxy["host-key"] = a.proxy["host-key"]
				}
				if tc.failure == "password" {
					b.proxy["password"] = "incorrect"
				}
				proxies = append(proxies, b.proxy)
				exit = "B"
			}
			data, err := json.Marshal(map[string]any{"mode": "rule", "port": 7890, "proxies": proxies,
				"rules": []string{"IP-CIDR,127.0.0.1/32," + exit + ",no-resolve", "MATCH,REJECT"}})
			if err != nil {
				t.Fatal(err)
			}
			cfg, _, code := runtimeConfig(data)
			if code != "" {
				t.Fatal(code)
			}
			defer closeProviders(cfg)
			rt := serviceTestRuntime(t, cfg)
			for _, name := range []string{"A", "B"} {
				if p := cfg.Proxies[name]; p != nil {
					defer p.Close()
				}
			}
			listener, err := socks.New("127.0.0.1:0", rt)
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()
			client := http.Client{Timeout: 15 * time.Second, Transport: &http.Transport{
				Proxy: http.ProxyURL(&url.URL{Scheme: "socks5", Host: listener.Address()}), DisableKeepAlives: true,
			}}
			if tc.failure != "" {
				meta := &C.Metadata{NetWork: C.TCP}
				if err := meta.SetRemoteAddress(target.Listener.Addr().String()); err != nil {
					t.Fatal(err)
				}
				ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
				defer cancel()
				c, err := cfg.Proxies[exit].DialContext(ctx, meta)
				if err == nil {
					c.Close()
					t.Fatal("unexpected SSH connection")
				}
				var events eventLog
				events.observe(log.Event{LogLevel: log.WARNING, Payload: err.Error()})
				want, channels := "[TCP] SSH host mismatch", int32(1)
				switch tc.failure {
				case "relay-host":
					channels = 0
				case "password":
					want = "[TCP] SSH login failed"
				case "forward":
					want, channels = "[TCP] SSH channel rejected", 0
				}
				if events.snapshot(0)[0].Message != want {
					t.Fatal("expected a sanitized failure stage", want)
				}
				if a.channels.Load() != channels || b.sessions.Load() != 0 || hits.Load() != 0 {
					t.Fatal("unexpected path on failed login")
				}
				if resp, err := client.Head(target.URL); err == nil {
					resp.Body.Close()
					t.Fatal("failed SSH path unexpectedly reached target via SOCKS")
				}
				if b.sessions.Load() != 0 || hits.Load() != 0 {
					t.Fatal("SOCKS request bypassed a failed hop")
				}
				return
			}
			resp, err := client.Head(target.URL)
			if err != nil {
				t.Fatal(err)
			}
			resp.Body.Close()
			result := rt.service(t.Context(), serviceRequest{Method: "HEAD", Address: target.URL, Timeout: 4})
			if resp.StatusCode != 204 || result.Code != 204 {
				t.Fatalf("SSH service failed: %s (%d)", result.Failure, result.Code)
			}
			expected := int32(2)
			if b != nil {
				expected = 1
				if b.sessions.Load() != 1 || b.channels.Load() != 2 {
					t.Fatal("expected a reused second hop")
				}
			}
			if hits.Load() != 2 || a.sessions.Load() != 1 || a.channels.Load() != expected {
				t.Fatal("unexpected first hop or target")
			}
		})
	}
}
