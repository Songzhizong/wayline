package main

import (
	"bytes"
	"encoding/json"
	"net"
	"net/http/httptest"
	"net/netip"
	"strconv"
	"sync"
	"testing"

	"github.com/gofrs/uuid/v5"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type trafficTCP struct {
	C.Conn
	entered, release chan struct{}
}

func (*trafficTCP) Chains() C.Chain           { return C.Chain{"DIRECT"} }
func (*trafficTCP) ProviderChains() C.Chain   { return nil }
func (*trafficTCP) RemoteDestination() string { return "" }
func (*trafficTCP) Close() error              { return nil }
func (c *trafficTCP) Write(b []byte) (int, error) {
	if c.entered != nil {
		close(c.entered)
		<-c.release
	}
	return len(b), nil
}
func (*trafficTCP) Read(b []byte) (int, error) { return len(b), nil }

type trafficUDP struct{ C.PacketConn }

func (trafficUDP) Chains() C.Chain                           { return nil }
func (trafficUDP) ProviderChains() C.Chain                   { return nil }
func (trafficUDP) RemoteDestination() string                 { return "" }
func (trafficUDP) Close() error                              { return nil }
func (trafficUDP) WriteTo(b []byte, _ net.Addr) (int, error) { return len(b), nil }
func (trafficUDP) ReadFrom(b []byte) (int, net.Addr, error)  { return len(b), nil, nil }

func TestTrafficTrackerDelivery(t *testing.T) {
	rt := &localRuntime{}
	rt.ready.Store(true)
	defer rt.clearTraffic()
	call := func(method, path, token string, status int) []byte {
		body, _ := json.Marshal(map[string]string{"payload": token})
		w := httptest.NewRecorder()
		rt.handle(nil, w, httptest.NewRequest(method, "/wayline/traffic"+path, bytes.NewReader(body)))
		if w.Code != status {
			t.Fatalf("%s status %d", method, w.Code)
		}
		return w.Body.Bytes()
	}
	token := uuid.Must(uuid.NewV4()).String()
	query := "?token=" + token + "&after="
	call("GET", query+"0", "", 409)
	call("PUT", "", token, 204)
	manager := statistic.DefaultManager
	meta := &C.Metadata{NetWork: C.TCP, Type: C.HTTP, Host: "login.example.org", InUser: "private-test", SrcPort: 12345,
		SrcIP: netip.MustParseAddr("192.0.2.12"), InPort: 8080}
	tcp := statistic.NewTCPTracker(&trafficTCP{}, manager, meta, nil, 1, 2, true)
	tcp.Write(make([]byte, 79))
	tcp.Read(make([]byte, 98))
	var group sync.WaitGroup
	for range 20 {
		group.Add(1)
		go func() { defer group.Done(); tcp.Close() }()
	}
	group.Wait()
	meta.Host = ""
	udp := statistic.NewUDPTracker(trafficUDP{}, manager, &C.Metadata{NetWork: C.UDP}, nil, 0, 0, true)
	udp.WriteTo(make([]byte, 31), nil)
	udp.ReadFrom(make([]byte, 42))
	udp.Close()
	udp.Close()
	var batch struct {
		Cursor uint64
		Rows   []struct {
			ID               uuid.UUID
			Upload, Download int64
			Metadata         struct{ Host, SourceIP, InboundPort, SourcePort, Network string }
		}
	}
	read := func(after int) {
		data := call("GET", query+strconv.Itoa(after), "", 200)
		if bytes.Contains(data, []byte("private-test")) || json.Unmarshal(data, &batch) != nil {
			t.Fatal("unsafe or invalid batch")
		}
	}
	read(0)
	if batch.Cursor != 2 || len(batch.Rows) != 2 {
		t.Fatal("duplicate close")
	}
	a, b := batch.Rows[0], batch.Rows[1]
	if a.Metadata.SourceIP != "192.0.2.12" || a.Metadata.InboundPort != "8080" {
		t.Fatal("missing client attribution for short flow")
	}
	if a.ID.String() != tcp.ID() || a.Upload != 80 || a.Download != 100 || a.Metadata.Host != "login.example.org" || a.Metadata.SourcePort != "0" || a.Metadata.Network != "tcp" || b.Metadata.Network != "udp" || b.ID.String() != udp.ID() || b.Upload != 31 || b.Download != 42 {
		t.Fatal("incorrect attribution or counters")
	}
	read(1)
	if len(batch.Rows) != 1 || batch.Rows[0].ID != b.ID {
		t.Fatal("replay")
	}
	read(2)
	if len(batch.Rows) != 0 {
		t.Fatal("cursor")
	}
	call("GET", query+"3", "", 400)
	for range len(rt.traffic.ring) + 1 {
		rt.traffic.close(tcp.Info())
	}
	read(2)
	if len(batch.Rows) != len(rt.traffic.ring) || batch.Cursor-2-uint64(len(batch.Rows)) != 1 {
		t.Fatal("lost overflow signal")
	}
	old := statistic.WaylineObserver.Load()
	call("PUT", "", uuid.Must(uuid.NewV4()).String(), 204)
	(*old)(tcp.Info())
	if rt.traffic.cursor != 0 {
		t.Fatal("stale callback")
	}
	call("GET", query+"0", "", 409)
	call("PUT", "", "", 204)
	if statistic.WaylineObserver.Load() != nil {
		t.Fatal("still recording")
	}
}

// A forced close can precede a pending write's final counter increment.
// Keep this scenario explicit so consumers flag the interval as partial.
func TestTrafficForcedClose(t *testing.T) {
	rt := &localRuntime{}
	rt.resetTraffic(httptest.NewRecorder(), uuid.Must(uuid.NewV4()).String())
	defer rt.clearTraffic()
	conn := &trafficTCP{entered: make(chan struct{}), release: make(chan struct{})}
	tcp := statistic.NewTCPTracker(conn, statistic.DefaultManager, &C.Metadata{}, nil, 0, 0, true)
	done := make(chan struct{})
	go func() { tcp.Write([]byte("late")); close(done) }()
	<-conn.entered
	tcp.Close()
	close(conn.release)
	<-done
	tcp.Close()
	if rt.traffic.cursor != 1 || rt.traffic.ring[0].Upload != 0 || tcp.Info().UploadTotal.Load() != 4 {
		t.Fatal("review native close ordering")
	}
}
