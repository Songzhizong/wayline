package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http/httptest"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/quic-go"
	"github.com/metacubex/tls"
)

func endpointRequest(ctx context.Context, rt *localRuntime, check endpointCheck) (int, endpointResult) {
	body, _ := json.Marshal(check)
	w := httptest.NewRecorder()
	rt.handle(nil, w, httptest.NewRequestWithContext(ctx, "POST", "/wayline/endpoint", bytes.NewReader(body)))
	var reply endpointResult
	_ = json.Unmarshal(w.Body.Bytes(), &reply)
	return w.Code, reply
}

type endpointResolver struct{ resolver.Resolver }

func (endpointResolver) Invalid() bool { return true }
func (endpointResolver) LookupIPv4(_ context.Context, name string) ([]netip.Addr, error) {
	if name != "node.example.org" {
		return nil, resolver.ErrIPNotFound
	}
	return []netip.Addr{netip.MustParseAddr("127.0.0.1")}, nil
}
func (r endpointResolver) LookupIP(ctx context.Context, name string) ([]netip.Addr, error) {
	return r.LookupIPv4(ctx, name)
}

type endpointFinder struct{ hits atomic.Int32 }

func (f *endpointFinder) FindInterfaceName(ip netip.Addr) string {
	if ip.IsLoopback() {
		f.hits.Add(1)
	}
	return ""
}

func TestEndpointNativeDial(t *testing.T) {
	finder := &endpointFinder{}
	previous := dialer.DefaultInterfaceFinder.Swap(finder)
	defer dialer.DefaultInterfaceFinder.Store(previous)
	old := resolver.ProxyServerHostResolver
	resolver.ProxyServerHostResolver = endpointResolver{}
	defer func() { resolver.ProxyServerHostResolver = old }()
	for _, temporary := range []bool{false, true} {
		rt := delayRuntime(t, temporary, delayPlan(t, ""))
		ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()
		check := endpointCheck{Generation: 1, Timeout: 2, Host: "node.example.org", Port: uint16(ln.Addr().(*net.TCPAddr).Port), Transport: "tcp"}
		expect := func(code int, state string) {
			t.Helper()
			status, result := endpointRequest(t.Context(), rt, check)
			if status != code || result.State != state || state == "port" && result.IP != "127.0.0.1" || len(rt.measurements) != 0 || len(rt.delays) != 0 {
				t.Fatalf("temporary=%v got %d %q", temporary, status, result.State)
			}
		}
		check.Generation = 0
		expect(503, "")
		check.Generation = 1
		check.Transport = "udp"
		expect(400, "")
		check.Transport = "tcp"
		finder.hits.Store(0)
		expect(200, "port")
		if finder.hits.Load() != 1 {
			t.Fatal("did not use Mihomo interface finder")
		}
		ln.SetDeadline(time.Now().Add(time.Second))
		peer, err := ln.Accept()
		if err != nil {
			t.Fatal(err)
		}
		peer.SetReadDeadline(time.Now().Add(time.Second))
		n, err := peer.Read(make([]byte, 1))
		peer.Close()
		if n != 0 || err != io.EOF {
			t.Fatal("port check sent application data")
		}
		ln.Close()
		expect(200, "refused")
		check.Host = "missing.example.org"
		expect(200, "dns")
	}
}

func TestEndpointSOCKSAndReload(t *testing.T) {
	rt := delayRuntime(t, false, delayPlan(t, ""))
	ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	check := endpointCheck{Generation: 1, Timeout: 5, Host: "127.0.0.1", Port: uint16(ln.Addr().(*net.TCPAddr).Port), Transport: "socks5"}
	for _, mode := range []int{0, 2, 255, -1} {
		done := make(chan string, 1)
		go func() {
			code, reply := endpointRequest(t.Context(), rt, check)
			if code == 503 {
				done <- "cancelled"
			} else {
				done <- reply.State
			}
		}()
		ln.SetDeadline(time.Now().Add(2 * time.Second))
		peer, err := ln.Accept()
		if err != nil {
			t.Fatal(err)
		}
		defer peer.Close()
		peer.SetDeadline(time.Now().Add(2 * time.Second))
		var hello [4]byte
		if _, err := io.ReadFull(peer, hello[:]); err != nil || hello != [4]byte{5, 2, 0, 2} {
			t.Fatal("invalid greeting")
		}
		want := "reachable"
		if mode < 0 {
			rt.gate.Lock()
			for _, stop := range rt.measurements {
				stop()
			}
			rt.generation++
			rt.gate.Unlock()
			want = "cancelled"
		} else {
			if mode == 255 {
				want = "negotiation"
			}
			if _, err := peer.Write([]byte{5, byte(mode)}); err != nil {
				t.Fatal(err)
			}
		}
		if n, err := peer.Read(hello[:]); n != 0 || err != io.EOF {
			t.Fatal("expected close without authentication or target")
		}
		if got := <-done; got != want || len(rt.measurements) != 0 || len(rt.delays) != 0 {
			t.Fatalf("got %q, want %q", got, want)
		}
	}
}

func TestEndpointQUIC(t *testing.T) {
	cert, _ := dnsTestCert(t)
	ln, err := quic.ListenAddr("127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{{Certificate: cert.Certificate, PrivateKey: cert.PrivateKey}}, NextProtos: []string{"h3"}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	rt := delayRuntime(t, false, delayPlan(t, ""))
	finder := &endpointFinder{}
	previous := dialer.DefaultInterfaceFinder.Swap(finder)
	defer dialer.DefaultInterfaceFinder.Store(previous)
	check := endpointCheck{Generation: 1, Timeout: 3, Host: "127.0.0.1", Port: uint16(ln.Addr().(*net.UDPAddr).Port), Transport: "quic", ALPN: []string{"h3"}}
	if code, result := endpointRequest(t.Context(), rt, check); code != 200 || result.State != "quic" || result.IP != check.Host || finder.hits.Load() != 1 {
		t.Fatalf("QUIC negotiation: %d %q", code, result.State)
	}
	check.ServerName = "wrong.example.org"
	if _, result := endpointRequest(t.Context(), rt, check); result.State != "failed" {
		t.Fatalf("wrong server identity: %q", result.State)
	}
}
