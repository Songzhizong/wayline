package main

import (
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/process"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/rules/common"
	"github.com/metacubex/mihomo/rules/wrapper"
	"golang.org/x/sys/unix"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

func TestRuntimePolicy(t *testing.T) {
	C.SetHomeDir(t.TempDir())
	const base = "mode: rule\nrules: ['MATCH,REJECT']\n"
	for _, tc := range []struct{ name, body, want string }{
		{"no_listener", "", "listener_required"},
		{"zero", "port: 0", "listener_required"},
		{"range", "port: 65536", "invalid_port"},
		{"duplicate", "mixed-port: 8000\nsocks-port: 8000", "invalid_port"},
		{"lan", "port: 8000\nallow-lan: true", "unsafe_runtime"},
		{"bind", "port: 8000\nbind-address: '*'", "unsafe_listener"},
		{"interface", "mixed-port: 8000\ninterface-name: en0", ""},
		{"tun", "port: 8000\ntun: {enable: true, dns-hijack: []}", "unsafe_runtime"},
		{"external_fd", "port: 8000\ntun: {enable: false, file-descriptor: 7}", "offline_unsupported"},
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
}

func localPeerConnection(t *testing.T) *net.TCPConn {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	client, err := net.Dial("tcp4", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Close() })
	return client.(*net.TCPConn)
}

func TestLocalTCPPeer(t *testing.T) {
	client := localPeerConnection(t)
	source := client.LocalAddr().(*net.TCPAddr).AddrPort().Port()
	port := client.RemoteAddr().(*net.TCPAddr).AddrPort().Port()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	exe, err = filepath.EvalSymlinks(exe)
	if err != nil {
		t.Fatal(err)
	}
	if pid, path := localTCPPeer(source, port); pid != os.Getpid() || path != exe {
		t.Fatal("could not verify the live loopback pair")
	}
	if pid, path := localTCPPeer(source, source); pid != 0 || path != "" {
		t.Fatal("source port alone must never identify an application")
	}
	client.Close()
	if pid, path := localTCPPeer(source, port); pid != 0 || path != "" {
		t.Fatal("stale process after close")
	}
}

// Some updaters move the running image aside, install a replacement and
// unlink the old image. A plain rename over the executable misses this case.
func TestLocalTCPPeerAfterUpdate(t *testing.T) {
	if os.Getenv("WAYLINE_UPDATED_PEER") == "1" {
		source := localPeerConnection(t).LocalAddr().(*net.TCPAddr).AddrPort()
		checkPath := func() {
			_, path, err := process.FindProcessName(process.TCP, source.Addr(), int(source.Port()))
			if err != nil || path != os.Args[0] {
				t.Fatalf("incorrect process path: %v", err)
			}
		}
		checkPath()
		if _, err := os.Stdout.Write([]byte{1}); err != nil {
			t.Fatal(err)
		}
		var updated [1]byte
		if _, err := os.Stdin.Read(updated[:]); err != nil {
			t.Fatal(err)
		}
		checkPath()
		return
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	// proc_pidpath resolves the /var symlink, while KERN_PROCARGS2 keeps argv's launch path.
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "Example")
	if err := exec.Command("/bin/cp", exe, path).Run(); err != nil {
		t.Fatal(err)
	}
	child := exec.Command(path, "-test.run=^TestLocalTCPPeerAfterUpdate$")
	child.Env = append(os.Environ(), "WAYLINE_UPDATED_PEER=1")
	child.Stderr = os.Stderr
	ready, err := child.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	updated, err := child.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		updated.Close()
		if err := child.Wait(); err != nil {
			t.Error(err)
		}
	}()
	// Wait until the child has loaded its image and verified the initial path.
	var started [1]byte
	if _, err := ready.Read(started[:]); err != nil || started[0] != 1 {
		t.Fatal("child could not identify its initial process path")
	}
	if err := os.Rename(path, path+".old"); err != nil {
		t.Fatal(err)
	}
	if err := exec.Command("/bin/cp", exe, path).Run(); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(path + ".old"); err != nil {
		t.Fatal(err)
	}
	if _, err := updated.Write([]byte{1}); err != nil {
		t.Fatal(err)
	}
}

func TestPeerLookup(t *testing.T) {
	const path = "/Applications/Example.app/Contents/MacOS/Example"
	ip := netip.MustParseAddr(loopback)
	peer := C.Metadata{NetWork: C.TCP, Type: C.SOCKS5, SrcIP: ip, InIP: ip, SrcPort: 50001, InPort: 8000}
	predicate, err := common.NewProcess(path, "A", C.ProcessPath)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name         string
		always, want bool
		calls        int
	}{
		{"always", true, true, 1},
		{"strict", false, true, 1},
		{"reported", true, false, 0},
		{"reported-on-demand", false, false, 0},
		{"unresolved", false, false, 1},
		{"inner", true, false, 0},
		{"udp", true, false, 0},
		{"nonlocal", true, false, 0},
		{"expired", true, false, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m, calls := peer, 0
			h := C.RuleMatchHelper{FindProcess: func() {}}
			switch tc.name {
			case "reported":
				m.ProcessPath = "/example/other"
			case "reported-on-demand":
				h.FindProcess = func() { m.ProcessPath = "/example/other" }
			case "inner":
				m.Type = C.INNER
			case "udp":
				m.NetWork = C.UDP
			case "nonlocal":
				m.InIP = netip.MustParseAddr("192.0.2.12")
			}
			p := &peerLookups{lookup: func(source, listener uint16) (int, string) {
				calls++
				if source != peer.SrcPort || listener != peer.InPort {
					t.Fatal("wrong socket pair")
				}
				if tc.name == "unresolved" {
					return 0, ""
				}
				return 42, path
			}}
			if tc.name != "expired" {
				p.pending.Store(&m, struct{}{})
			}
			if !tc.always {
				first := peerRule{wrapper.NewRuleWrapper(common.NewMatch("B")), false, p}
				first.Match(&m, h)
				if calls != 0 {
					t.Fatal("eager process lookup in strict mode")
				}
			}
			r := peerRule{wrapper.NewRuleWrapper(predicate), tc.always, p}
			for range 2 {
				if ok, _ := r.Match(&m, h); ok != tc.want || ok && m.Process != "Example" {
					t.Fatal("unexpected application match")
				}
			}
			if calls != tc.calls {
				t.Fatalf("expected %d fallback calls, got %d", tc.calls, calls)
			}
		})
	}
}

func TestBoundedEvents(t *testing.T) {
	var events eventLog
	for i := 0; i < 100; i++ {
		events.observe(log.Event{LogLevel: log.WARNING, Payload: "timeout"})
	}
	events.observe(log.Event{LogLevel: log.DEBUG, Payload: "lookup"})
	events.observe(log.Event{LogLevel: log.INFO, Payload: "connected"})
	events.observe(log.Event{LogLevel: log.ERROR, Payload: "failed"})
	rows := events.snapshot(0)
	if len(rows) != 66 || rows[0] != (coreEvent{38, "warning", "timeout"}) || rows[63].Code != "debug" || rows[64].Code != "info" || rows[65] != (coreEvent{103, "error", "failed"}) {
		t.Fatal("event retention or severity mismatch")
	}
	if delta := events.snapshot(101); len(delta) != 2 || delta[0] != rows[64] || delta[1] != rows[65] {
		t.Fatal("cursor lost or repeated events")
	}
	if idle := events.snapshot(103); idle == nil || len(idle) != 0 {
		t.Fatal("idle poll must encode an empty array")
	}
}

func TestSingleTargetGrantFormat(t *testing.T) {
	const session = "01234567-89AB-4CDE-8123-0123456789AB"
	if !singleTargetID.MatchString(session) {
		t.Fatal("valid session rejected")
	}
	for _, value := range []string{"", "7", "../" + session, session + "\n", "00000000-0000-0000-0000-000000000000"} {
		if singleTargetID.MatchString(value) {
			t.Error("invalid grant accepted")
		}
	}
}

func TestManagedGrantOwnership(t *testing.T) {
	const session = "01234567-89AB-4CDE-8123-0123456789AB"
	const stale = "11234567-89AB-4CDE-8123-0123456789AB"
	const links = "/private/tmp/wld-" + session
	if managedRoot(links) != "/private/var/run/wl-"+session {
		t.Fatal("wrong controller namespace")
	}
	for _, path := range []string{session, links + "/", links + "/../" + stale, "/tmp/wld-" + session} {
		if managedRoot(path) != "" {
			t.Fatal("accepted an app-selected service workspace")
		}
	}
	if isTUNCommand(managedCommand) || managedGrant(session) {
		t.Fatal("ordinary mode could use a service grant")
	}
	if os.Geteuid() != 0 {
		t.Setenv("WAYLINE_DNS_DIR", links)
		if _, err := startManaged(managedRoot(links)+"/private", os.Getppid()); err == nil {
			t.Fatal("unauthenticated managed launch")
		}
	}
	root := t.TempDir()
	supervised = &managedSession{root: root, helper: os.Getppid()}
	defer func() { supervised = nil }()
	if beginManagedMount(session) || os.Symlink(session, root+"/grant") != nil ||
		beginManagedMount(stale) || !beginManagedMount(session) || beginManagedMount(session) {
		t.Fatal("missing, duplicate or stale grant accepted")
	}
	endManagedMount(stale)
	if marker, err := os.Readlink(root + "/mounted"); err != nil || marker != session {
		t.Fatal("stale stop cleared the active marker")
	}
	if os.Remove(root+"/grant") != nil || managedGrant(session) {
		t.Fatal("revoked grant remained valid")
	}
	endManagedMount(session)
	if _, err := os.Lstat(root + "/mounted"); !os.IsNotExist(err) {
		t.Fatal("mount marker survived detach")
	}
}

func testTUNChannel(t *testing.T) (*net.UnixConn, *net.UnixConn) {
	t.Helper()
	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	var ends [2]*net.UnixConn
	for i, fd := range pair {
		file := os.NewFile(uintptr(fd), "tun-test")
		defer file.Close()
		conn, err := net.FileConn(file)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		ends[i] = conn.(*net.UnixConn)
	}
	return ends[0], ends[1]
}

func TestSingleTargetRejectsMissingRights(t *testing.T) {
	client, peer := testTUNChannel(t)
	if _, err := peer.Write([]byte("F")); err != nil {
		t.Fatal(err)
	}
	if fd, err := receiveFD(client); err == nil || fd != -1 {
		t.Fatal("data without SCM_RIGHTS accepted")
	}
}

func TestSingleTargetRouteConfirmation(t *testing.T) {
	for _, tc := range []struct {
		name, reply string
		want        bool
	}{
		{"confirmed", "R", true},
		{"legacy", "!R", false},
		{"legacySubnet", "?R", false},
		{"unexpected", "h", false},
		{"disconnected", "", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			client, peer := testTUNChannel(t)
			target := singleTarget{channel: client, lease: -1}
			if err := peer.SetDeadline(time.Now().Add(2 * time.Second)); err != nil {
				t.Fatal(err)
			}
			if _, err := peer.Write([]byte(tc.reply)); err != nil {
				t.Fatal(err)
			}
			if err := peer.CloseWrite(); err != nil {
				t.Fatal(err)
			}
			if target.confirmRoutes() != tc.want {
				t.Fatal("unexpected route confirmation")
			}
			if len(tc.reply) > 1 {
				var next [1]byte
				if _, err := io.ReadFull(client, next[:]); err != nil || next[0] != 'R' {
					t.Fatal("consumed bytes after rejected prefix", err)
				}
			}
			target.close()
			var request [1]byte
			if n, err := peer.Read(request[:]); err != nil || n != 1 || request[0] != 'M' {
				t.Fatal("missing route request", err)
			}
			if n, err := peer.Read(request[:]); n != 0 || err != io.EOF {
				t.Fatal("channel still open after cleanup")
			}
		})
	}
}

type testExit string

func (f testExit) FindInterfaceName(dst netip.Addr) string {
	if dst != singleTargetIP {
		return ""
	}
	return string(f)
}

func TestSingleTargetEgress(t *testing.T) {
	defer dialer.DefaultInterfaceFinder.Store(dialer.DefaultInterfaceFinder.Swap(nil))
	defer dialer.DefaultInterface.Store(dialer.DefaultInterface.Swap(""))
	dev := net.Interface{Index: 5, Name: "en0", Flags: net.FlagUp}
	if validTUNExit(&dev, "utun5") {
		t.Fatal("missing automatic detection accepted")
	}
	for _, tc := range []struct {
		name, detected string
		flags          net.Flags
		ok             bool
	}{
		{"en0", "en0", net.FlagUp, true},
		{"en0", "en1", net.FlagUp, false},
		{"en0", "<invalid>", net.FlagUp, false},
		{"en0", "en0", 0, false},
		{"lo0", "lo0", net.FlagUp | net.FlagLoopback, false},
		{"utun5", "utun5", net.FlagUp, false},
		{"utun6", "utun6", net.FlagUp, false},
		{"ppp0", "ppp0", net.FlagUp | net.FlagPointToPoint, false},
	} {
		dev.Name, dev.Flags = tc.name, tc.flags
		dialer.DefaultInterfaceFinder.Store(testExit(tc.detected))
		if validTUNExit(&dev, "utun5") != tc.ok {
			t.Errorf("unexpected admission for %+v", tc)
		}
	}
	dev.Name, dev.Flags = "en0", net.FlagUp
	dialer.DefaultInterfaceFinder.Store(testExit(dev.Name))
	dialer.DefaultInterface.Store("en1")
	if validTUNExit(&dev, "utun5") {
		t.Fatal("explicit override bypassed automatic detection")
	}
}

func TestTUNNetworkContinuity(t *testing.T) {
	n := tunNetwork{index: 4, name: "en0", gateway: netip.MustParseAddr("192.0.2.1"),
		addresses: []netip.Prefix{netip.MustParsePrefix("192.0.2.3/24")}}
	if !n.matches(n) {
		t.Fatal("stable network rejected")
	}
	for _, change := range []func(*tunNetwork){
		func(v *tunNetwork) { v.index++ },
		func(v *tunNetwork) { v.name = "utun1" },
		func(v *tunNetwork) { v.gateway = netip.MustParseAddr("192.0.2.2") },
		func(v *tunNetwork) { v.addresses = nil },
		func(v *tunNetwork) { v.addresses = []netip.Prefix{netip.MustParsePrefix("192.0.2.4/24")} },
		func(v *tunNetwork) { v.addresses = []netip.Prefix{netip.MustParsePrefix("192.0.2.3/25")} },
	} {
		next := n
		change(&next)
		if n.matches(next) {
			t.Fatal("network change accepted")
		}
	}
}

func TestTUNExitGuardRetires(t *testing.T) {
	defer dialer.DefaultInterfaceFinder.Store(dialer.DefaultInterfaceFinder.Swap(nil))
	defer dialer.DefaultInterface.Store(dialer.DefaultInterface.Swap(""))
	for _, name := range []string{"", "utun1", "en1", "<invalid>"} {
		g := &tunExitGuard{network: tunNetwork{name: "en0"}, native: testExit(name)}
		dialer.DefaultInterfaceFinder.Store(g)
		if g.FindInterfaceName(singleTargetIP) != "<invalid>" || !g.retired.Load() {
			t.Fatal("lost exit allowed")
		}
		g.native = testExit("en0")
		if g.FindInterfaceName(singleTargetIP) != "<invalid>" || g.current() {
			t.Fatal("old grant revived")
		}
	}
}

func TestTUNCommandScope(t *testing.T) {
	for _, s := range []struct {
		command, claim string
		version        uint8
	}{
		{"run-single-target-v2", "WLT3", 2}, {"run-dual-target-v1", "WLT6", 3},
		{"run-scoped-ipv4-v1", "WLT9", 5}, {"run-scoped-ipv4", "", 0},
		{"run-daily-ipv4-v1", "", 0}, {"run-daily-ipv4", "", 0},
		{"run-default-ipv4-v1", "WLT7", 6}, {"check-default-ipv4-v1", "WLT8", 0},
		{"run", "", 0}, {"run-default-ipv4", "", 0}, {"run-default-ipv4-v1 extra", "", 0},
	} {
		if !debugTUN {
			s.claim, s.version = "", 0
		}
		claim, version := tunProtocol(s.command)
		if claim != s.claim || version != s.version || isTUNCommand(s.command) != (s.claim != "") {
			t.Fatal("wrong TUN scope", s.command)
		}
	}
}

func TestLocalLogPrivacy(t *testing.T) {
	var events eventLog
	_, _, code := runtimeConfigWithLogs([]byte("mode: rule\nmixed-port: 8000\nauthentication: ['example:fixture-pass']\nrules: ['MATCH,REJECT']\n"), &events)
	if code != "" {
		t.Fatal(code)
	}
	for _, payload := range []string{"rejected fixture-pass", "Authorization: Bearer example", "https://example.org/path", "password = sample", "-----BEGIN PRIVATE KEY-----\nexample", "token: example", "private_key: example"} {
		events.observe(log.Event{LogLevel: log.WARNING, Payload: payload})
	}
	for _, row := range events.snapshot(0) {
		if row.Message != "[redacted]" {
			t.Fatal("credential leaked")
		}
	}
	const message = "[TCP] dial wl_g_0123456789abcdef0123456789abcdef example.org:443: i/o timeout"
	events.observe(log.Event{LogLevel: log.WARNING, Payload: message})
	rows := events.snapshot(0)
	if rows[len(rows)-1].Message != message {
		t.Fatal("lost diagnostic")
	}
}
