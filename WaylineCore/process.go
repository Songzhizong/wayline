package main

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sync"
	"time"

	"github.com/metacubex/mihomo/component/process"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rules/wrapper"
	"go.yaml.in/yaml/v3"
)

// v1.19.36 has no public method to inspect nested conditional rules.
// Check the already decoded scalar values, including subrules and inline sets.
var processPredicate = regexp.MustCompile(`(?i)(^|[(,])[[:space:]]*PROCESS-(NAME|PATH)(-REGEX|-WILDCARD)?[[:space:]]*,`)

func needsProcess(root *yaml.Node) bool {
	var visit func(*yaml.Node) bool
	visit = func(node *yaml.Node) bool {
		if node.Kind == yaml.ScalarNode {
			return processPredicate.MatchString(node.Value)
		}
		for _, child := range node.Content {
			if visit(child) {
				return true
			}
		}
		return false
	}
	sets := field(root, "rule-providers").Content
	for i := 1; i < len(sets); i += 2 {
		if field(sets[i], "type").Value == "inline" && field(sets[i], "behavior").Value == "classical" && visit(field(sets[i], "payload")) {
			return true
		}
	}
	return visit(field(root, "rules")) || visit(field(root, "sub-rules"))
}

// Mihomo runs its process lookup before matching in always mode, or via
// FindProcess inside a predicate in strict mode. Preserve both behaviours,
// including short-circuiting inside logical rules and sub-rules.
type peerRule struct {
	C.RuleWrapper
	always bool
	peers  *peerLookups
}

func (r peerRule) Match(m *C.Metadata, h C.RuleMatchHelper) (bool, string) {
	if m.NetWork == C.TCP && m.Type != C.INNER && m.ProcessPath == "" && m.Process == "" {
		if r.always {
			r.peers.fill(m)
		} else if find := h.FindProcess; find != nil {
			h.FindProcess = func() {
				find()
				r.peers.fill(m)
			}
		}
	}
	return r.RuleWrapper.Match(m, h)
}

// One opportunity per live inbound connection, even for a failed lookup
// followed by many more PROCESS predicates. Never cache a port or PID.
type peerLookups struct {
	pending sync.Map
	lookup  func(uint16, uint16) (int, string)
}

func (p *peerLookups) fill(m *C.Metadata) {
	if m.ProcessPath != "" || m.Process != "" || m.SrcIP != netip.MustParseAddr(loopback) || m.InIP != m.SrcIP {
		return
	}
	if _, ok := p.pending.LoadAndDelete(m); !ok {
		return
	}
	if pid, path := p.lookup(m.SrcPort, m.InPort); pid > 0 && filepath.IsAbs(path) {
		m.ProcessPath, m.Process = path, filepath.Base(path)
	}
}

func (p *peerLookups) install(cfg *runtimePlan) {
	if !cfg.processRules {
		return
	}
	always := cfg.General.FindProcessMode == process.FindProcessAlways
	for i, rule := range cfg.Rules {
		wrapped, ok := rule.(C.RuleWrapper)
		if !ok {
			wrapped = wrapper.NewRuleWrapper(rule)
		}
		cfg.Rules[i] = peerRule{wrapped, always, p}
		if always {
			break // The first rule runs before any process predicate.
		}
	}
}

// A macOS caller can see its own TCP sockets yet miss peers from other
// processes. The child has no configuration or destination input: it opens
// its own loopback pair and reports both ports through a private pipe.
func probeChild(out io.Writer) {
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return
	}
	defer listener.Close()
	conn, err := net.DialTimeout("tcp4", listener.Addr().String(), time.Second)
	if err != nil {
		return
	}
	defer conn.Close()
	pair := [2]uint16{
		conn.LocalAddr().(*net.TCPAddr).AddrPort().Port(),
		conn.RemoteAddr().(*net.TCPAddr).AddrPort().Port(),
	}
	if binary.Write(out, binary.BigEndian, pair) != nil {
		return
	}
	done := make(chan struct{})
	go func() { var b [1]byte; _, _ = os.Stdin.Read(b[:]); close(done) }()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
	}
}

// This is a capability check; it cannot identify every live flow.
func canIdentifyPeer() bool {
	path, err := os.Executable()
	if err != nil {
		return false
	}
	exe, err := filepath.EvalSymlinks(path)
	if err != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, exe, "process-probe")
	cmd.Env = []string{"HOME=" + os.Getenv("HOME"), "TMPDIR=" + os.Getenv("TMPDIR")}
	input, err := cmd.StdinPipe()
	if err != nil {
		return false
	}
	defer input.Close()
	output, err := cmd.StdoutPipe()
	if err != nil || cmd.Start() != nil {
		return false
	}
	defer func() { _ = input.Close(); _ = cmd.Wait() }()
	var pair [2]uint16
	if binary.Read(output, binary.BigEndian, &pair) != nil || pair[0] == 0 || pair[1] == 0 {
		return false
	}
	result := make(chan bool, 1)
	go func() {
		_, found, err := process.FindProcessName(process.TCP, netip.MustParseAddr(loopback), int(pair[0]))
		if err == nil && found != "" {
			result <- found == exe
			return
		}
		// This synthetic peer is spawned by Core itself. Live lookups use
		// the desktop user's UID even when the service owns the listener.
		pid, path := tcpPeerForUID(uint32(os.Getuid()), pair[0], pair[1])
		result <- pid == cmd.Process.Pid && path == exe
	}()
	select {
	case ok := <-result:
		return ok
	case <-ctx.Done():
		return false
	}
}
