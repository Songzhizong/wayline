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
	"time"

	"github.com/metacubex/mihomo/component/process"
	"go.yaml.in/yaml/v3"
)

// v1.19.35 has no public method to inspect nested conditional rules.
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
	return visit(field(root, "rules")) || visit(field(root, "sub-rules")) || visit(field(root, "rule-providers"))
}

// A macOS caller can see its own TCP sockets yet miss peers from other
// processes. The child has no configuration or destination input: it opens
// its own loopback pair and reports the client port through a private pipe.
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
	port := conn.LocalAddr().(*net.TCPAddr).AddrPort().Port()
	if binary.Write(out, binary.BigEndian, port) != nil {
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
	var port uint16
	if binary.Read(output, binary.BigEndian, &port) != nil || port == 0 {
		return false
	}
	result := make(chan bool, 1)
	go func() {
		_, found, e := process.FindProcessName(process.TCP, netip.MustParseAddr(loopback), int(port))
		result <- e == nil && found == exe
	}()
	select {
	case ok := <-result:
		return ok
	case <-ctx.Done():
		return false
	}
}
