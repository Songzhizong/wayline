package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/component/process"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

type dialFixture struct {
	C.Proxy
	seen sync.Map
}

func (f *dialFixture) DialContext(_ context.Context, m *C.Metadata) (C.Conn, error) {
	switch m.SrcPort {
	case 1:
		return nil, resolver.ErrIPNotFound
	case 2: // success on first attempt
	default:
		if _, seen := f.seen.LoadOrStore(m, true); !seen {
			return nil, fmt.Errorf("fixture-private: %w", syscall.ECONNREFUSED)
		}
	}
	a, b := net.Pipe()
	b.Close()
	return outbound.NewConn(a, f), nil
}

func TestLocalDialEvidence(t *testing.T) {
	cfg, _, code := runtimeConfig([]byte("mode: rule\nport: 7890\nproxies: [{name: wl_node, type: http, server: 127.0.0.1, port: 9}]\nrules: ['DST-PORT,443,wl_node','MATCH,REJECT']\n"))
	if code != "" {
		t.Fatal(code)
	}
	cfg.Proxies["wl_node"] = &dialFixture{Proxy: cfg.Proxies["wl_node"]}
	rt := serviceTestRuntime(t, cfg)
	cfg.dials = &rt.events
	defer tunnel.SetFindProcessMode(tunnel.FindProcessMode())
	tunnel.SetFindProcessMode(process.FindProcessOff)
	var wg sync.WaitGroup
	for port := 1; port <= 10; port++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			a, b := net.Pipe()
			b.Close()
			rt.HandleTCPConn(a, &C.Metadata{NetWork: C.TCP, Type: C.HTTP, SrcPort: uint16(port), Host: "login.example.org", DstPort: 443, InUser: "fixture-private", Process: fmt.Sprint(port)})
		}()
	}
	wg.Wait()
	rt.events.pending.Range(func(_, _ any) bool { t.Fatal("trace retained after return"); return false })
	rows := rt.events.snapshot(0)
	if len(rows) != 9 {
		t.Fatalf("expected 9 issues, got %d", len(rows))
	}
	seen := map[string]bool{}
	for _, row := range rows {
		d := row.Dial
		if d == nil || d.At.IsZero() || d.Outlet != "wl_node" || d.Metadata.Host != "login.example.org" || seen[d.Metadata.Process] {
			t.Fatal("missing or duplicated attribution")
		}
		seen[d.Metadata.Process] = true
		switch d.Metadata.Process {
		case "1":
			if d.Attempts != 1 || d.Retried || d.Failure != "resolution" {
				t.Fatal("wrong resolution result")
			}
		case "2":
			t.Fatal("success reported as issue")
		default:
			if d.Attempts != 2 || !d.Retried || d.Failure != "refused" {
				t.Fatal("wrong retry grouping")
			}
		}
	}
	data, err := json.Marshal(rows)
	if err != nil || bytes.Contains(data, []byte("fixture-private")) {
		t.Fatal("raw failure or credential exposed")
	}
}

func TestDialEvidenceScope(t *testing.T) {
	var l eventLog
	m := &C.Metadata{Type: C.HTTP}
	d := new(dialTrace)
	l.pending.Store(m, d)
	l.observeDial(m.Clone(), nil, errors.New("unrelated"))
	l.finishDial(m, d)
	if len(l.snapshot(0)) != 0 {
		t.Fatal("copied metadata was attributed")
	}
}

func TestDialEventRetention(t *testing.T) {
	var log eventLog
	log.record("listeners_ready")
	for i := 0; i < 80; i++ {
		log.finishDial(&C.Metadata{}, &dialTrace{Issue: &dialIssue{At: time.Now(), Failure: "timeout"}})
	}
	log.finishDial(&C.Metadata{}, &dialTrace{Issue: &dialIssue{At: time.Now(), Failure: "cancelled"}})
	log.finishDial(&C.Metadata{}, &dialTrace{Issue: &dialIssue{At: time.Now().Add(-time.Hour), Failure: "failed"}})
	rows := log.snapshot(0)
	if len(rows) != 65 || rows[0].Code != "listeners_ready" || rows[1].ID != 18 || len(log.snapshot(81)) != 0 {
		t.Fatal("diagnostics displaced lifecycle events, repeated a read or retained stale attempts")
	}
}
