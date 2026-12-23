package main

import (
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"net"
	"net/netip"
	"testing"
)

func TestRuntimePolicy(t *testing.T) {
	C.SetHomeDir(t.TempDir())
	log.SetLevel(log.SILENT)
	const base = "mode: rule\nrules: ['MATCH,REJECT']\n"
	for _, tc := range []struct{ name, body, want string }{
		{"no_listener", "", "listener_required"},
		{"zero", "port: 0", "listener_required"},
		{"range", "port: 65536", "invalid_port"},
		{"duplicate", "mixed-port: 8000\nsocks-port: 8000", "invalid_port"},
		{"lan", "port: 8000\nallow-lan: true", "unsafe_runtime"},
		{"bind", "port: 8000\nbind-address: '*'", "unsafe_listener"},
		{"interface", "port: 8000\ninterface-name: en0", "unsafe_runtime"},
		{"tun", "port: 8000\ntun: {enable: true, dns-hijack: []}", "unsafe_runtime"},
		{"controller", "port: 8000\nexternal-controller: 127.0.0.1:9090", "offline_unsupported"},
		{"invalid_auth", "port: 8000\nauthentication: [invalid]", "invalid_authentication"},
		{"empty_password", "port: 8000\nauthentication: ['abc:']", "invalid_authentication"},
		{"mixed", "mixed-port: 8000\nbind-address: 127.0.0.1", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg, p, got := runtimeConfig([]byte(base + tc.body))
			if got != tc.want {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
			if got == "" && (cfg.General.MixedPort != 0 || p.Mixed != 8000 || cfg.Profile.StoreSelected) {
				t.Error("unmanaged listener or persistent selection")
			}
		})
	}
}

type testPacket struct{ C.UDPPacket }

func (testPacket) LocalAddr() net.Addr { return &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 7000} }

func TestUDPScope(t *testing.T) {
	p := testPacket{}
	m := C.Metadata{InPort: 8000, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: 8888, RawSrcAddr: p.LocalAddr()}
	key := func(epoch uint64) string {
		return C.NewPacketAdapter((&localRuntime{generation: epoch}).scopePacket(p, &m), &m).Key()
	}
	seen := map[string]bool{}
	record := func(epoch uint64) {
		k := key(epoch)
		if seen[k] || k != key(epoch) || m.RawSrcAddr.String() != p.LocalAddr().String() {
			t.Fatal("UDP session alias or changed attribution")
		}
		seen[k] = true
	}
	record(1)
	record(2)
	m.DstPort++
	record(2)
	m.InPort++
	record(2)
	m.DstIP = netip.MustParseAddr("::1")
	record(2)
	m.DstIP = netip.Addr{}
	m.Host = "a.invalid"
	record(2)
	m.Host = "b.invalid"
	record(2)
}

func TestProcessGuard(t *testing.T) {
	C.SetHomeDir(t.TempDir())
	const cfg = "mode: rule\nport: 8000\nfind-process-mode: off\nrules: ['AND,((PROCESS-NAME,example),(DST-PORT,81)),REJECT','MATCH,DIRECT']"
	if d := check([]byte(cfg)); d != nil {
		t.Fatal("offline path must never perform a live lookup")
	}
	if _, _, code := runtimeConfig([]byte(cfg)); code != "process_lookup_failed" {
		t.Fatalf("guard returned %q", code)
	}
	for _, s := range []string{"PROCESS-NAME,one", "AND,((PROCESS-PATH-REGEX,two),(NETWORK,TCP)),REJECT", "OR,((PROCESS-NAME-WILDCARD,test*),(DOMAIN,abc))"} {
		if !processPredicate.MatchString(s) {
			t.Fatal("missed process predicate")
		}
	}
}

func TestBoundedEvents(t *testing.T) {
	var events eventLog
	for i := 0; i < 100; i++ {
		events.observe(log.WARNING)
	}
	events.observe(log.DEBUG)
	events.observe(log.INFO)
	events.observe(log.ERROR)
	rows := events.snapshot()
	if len(rows) != 64 || rows[0] != (coreEvent{38, "warning"}) || rows[63] != (coreEvent{101, "error"}) {
		t.Fatal("event retention or severity mismatch")
	}
}
