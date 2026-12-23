// Command paths compares new connections on one long-lived mihomo instance.
// The default build only dials its own fixture. Field builds are separate.
package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	N "github.com/metacubex/mihomo/common/net"
	"github.com/metacubex/mihomo/component/iface"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/listener/mixed"
	"github.com/metacubex/mihomo/log"
	S "github.com/metacubex/mihomo/transport/socks5"
	"github.com/metacubex/mihomo/tunnel"
	"golang.org/x/sys/unix"
)

const loop = "127.0.0.1:0"

var blocked = errors.New("out of scope")

type endpoint struct {
	address netip.AddrPort
	fixture net.Listener
	field   bool
	index   int
}

func (e endpoint) allowed(dst netip.AddrPort) bool {
	if e.field {
		return fieldEnabled && e.address == dst && validFieldAddress(dst)
	}
	return e.fixture != nil && e.address == dst && dst.Addr() == netip.MustParseAddr("127.0.0.1") && dst.Port() != 0 && e.fixture.Addr().String() == dst.String()
}

type evidence struct {
	Mode              string
	Epoch             int
	DurationMS        int64
	DialCalls         int
	Direct            bool
	Source            string
	Bound             string
	EndpointConfirmed bool
}
type observation struct {
	source, bound string
	port          uint16
	ip            netip.Addr
}

func inspect(c net.Conn) observation {
	o := observation{source: "unknown", bound: "unavailable"}
	if a, ok := c.LocalAddr().(*net.TCPAddr); ok {
		o.port = uint16(a.Port)
		o.ip = a.AddrPort().Addr().Unmap()
		if a.IP.IsLoopback() {
			o.source = "loopback"
		} else {
			o.source = "non-loopback"
		}
	}
	if sc, ok := N.FindUpstream[syscall.Conn](c, nil); ok {
		if raw, err := sc.SyscallConn(); err == nil {
			_ = raw.Control(func(fd uintptr) {
				if idx, err := unix.GetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF); err == nil {
					if idx == 0 {
						o.bound = "none"
					} else if nic, err := net.InterfaceByIndex(idx); err == nil && nic.Flags&net.FlagLoopback != 0 {
						o.bound = "loopback"
					} else {
						o.bound = "other"
					}
				}
			})
		}
	}
	return o
}

// Retain the official proxy's DialContext and observe its returned connection.
// An inbound proxy handshake alone is never counted as remote success.
type observer struct {
	C.Proxy
	endpoint
	mu    sync.Mutex
	calls int
	last  observation
	ready chan struct{}
}

func (o *observer) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.calls++
	if o.calls != 1 || m.Host != "" || !o.allowed(m.AddrPort()) {
		return nil, blocked
	}
	conn, err := o.Proxy.DialContext(ctx, m)
	if err == nil {
		o.last = inspect(conn)
		if o.ready != nil {
			select {
			case o.ready <- struct{}{}:
			default:
			}
		}
	}
	return conn, err
}

type gate struct {
	C.Tunnel
	endpoint
}

func (g gate) HandleTCPConn(c net.Conn, m *C.Metadata) {
	if m.Host != "" || !g.allowed(m.AddrPort()) {
		c.Close()
		return
	}
	g.Tunnel.HandleTCPConn(c, m)
}
func (g gate) HandleUDPPacket(p C.UDPPacket, _ *C.Metadata) { p.Drop() }

func serve(l net.Listener, token string, peer chan<- uint16) {
	c, err := l.Accept()
	if err != nil {
		return
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(3 * time.Second))
	data := make([]byte, len(token))
	if _, err = io.ReadFull(c, data); err == nil && string(data) == token {
		peer <- uint16(c.RemoteAddr().(*net.TCPAddr).Port)
		c.Write(data)
	}
}
func client(ctx context.Context, e endpoint, mode string) (net.Conn, error) {
	if !e.allowed(e.address) {
		return nil, blocked
	}
	dst := e.address.String()
	if mode == "adapter" || mode == "adapter-lo" {
		d := outbound.NewDirect()
		if mode == "adapter-lo" {
			d = outbound.NewDirectWithOption(outbound.DirectOption{Name: "DIRECT", BasicOption: outbound.BasicOption{Interface: "lo0"}})
		}
		return d.DialContext(ctx, &C.Metadata{DstIP: e.address.Addr(), DstPort: e.address.Port(), NetWork: C.TCP})
	}
	var dial net.Dialer
	if mode == "go-lo" {
		nic, err := net.InterfaceByName("lo0")
		if err != nil {
			return nil, err
		}
		dial.Control = func(_, _ string, rc syscall.RawConn) error {
			var bindErr error
			err := rc.Control(func(fd uintptr) { bindErr = unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF, nic.Index) })
			if err != nil {
				return err
			}
			return bindErr
		}
	}
	if mode == "go" || mode == "go-lo" {
		return dial.DialContext(ctx, "tcp4", dst)
	}
	if mode != "socks" && mode != "http" {
		return nil, blocked
	}
	l, err := mixed.New(loop, gate{tunnel.Tunnel, e})
	if err != nil {
		return nil, err
	}
	defer l.Close()
	c, err := dial.DialContext(ctx, "tcp4", l.Address())
	if err != nil {
		return nil, err
	}
	c.SetDeadline(time.Now().Add(3 * time.Second))
	if mode == "socks" {
		_, err = S.ClientHandshake(c, S.ParseAddr(dst), S.CmdConnect, nil)
	} else {
		_, err = fmt.Fprintf(c, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", dst, dst)
		reader := bufio.NewReader(c)
		if err == nil {
			var line string
			line, err = reader.ReadString('\n')
			if err == nil && !strings.Contains(line, " 200 ") {
				err = blocked
			}
			for err == nil {
				line, err = reader.ReadString('\n')
				if line == "\r\n" {
					break
				}
			}
		}
	}
	if err != nil {
		c.Close()
		return nil, err
	}
	return c, nil
}
func check(err error) {
	if err != nil {
		panic("probe failure")
	}
}
func main() {
	if os.Getenv("LAB_LOCAL") != "1" && !(fieldEnabled && os.Getenv("LAB_T1") == "1") {
		os.Exit(2)
	}
	defer func() {
		if recover() != nil {
			fmt.Fprintln(os.Stderr, "path experiment failed")
			os.Exit(1)
		}
	}()
	log.SetLevel(log.SILENT)
	C.SetHomeDir(os.Getenv("HOME"))
	if fieldEnabled && len(os.Args) == 2 && os.Args[1] == "approved-T1" {
		fieldSession()
		return
	}
	if len(os.Args) == 2 && os.Args[1] == "compare" {
		var ip string
		var index int
		_, err := fmt.Fscan(os.Stdin, &ip, &index)
		check(err)
		addr, err := netip.ParseAddr(ip)
		check(err)
		if !addr.Is4() || index <= 0 {
			os.Exit(2)
		}
		nic, err := iface.ResolveInterfaceByAddr(addr)
		if err != nil || nic == nil {
			fmt.Print("unknown")
		} else if nic.Index == index {
			fmt.Print("match")
		} else {
			fmt.Print("different")
		}
		return
	}
	if len(os.Args) != 1 {
		os.Exit(2)
	}
	l, err := net.Listen("tcp4", loop)
	check(err)
	defer l.Close()
	e := endpoint{address: l.Addr().(*net.TCPAddr).AddrPort(), fixture: l}
	o := configure(e)
	epoch := 0
	in := bufio.NewScanner(os.Stdin)
	enc := json.NewEncoder(os.Stdout)
	for in.Scan() {
		mode := in.Text()
		if mode == "epoch" {
			epoch++
			check(enc.Encode(map[string]int{"Epoch": epoch}))
			continue
		}
		if mode == "candidate" {
			nic, err := iface.ResolveInterfaceByAddr(e.address.Addr())
			check(enc.Encode(map[string]bool{"prefixMatchesLoopback": err == nil && nic.Name == "lo0"}))
			continue
		}
		if strings.HasPrefix(mode, "connect-") {
			verifyConnectOnly(l, e, o, strings.TrimPrefix(mode, "connect-"), epoch, enc)
			continue
		}
		start := time.Now()
		var id [16]byte
		_, err = rand.Read(id[:])
		check(err)
		token := hex.EncodeToString(id[:])
		peer := make(chan uint16, 1)
		o.mu.Lock()
		o.calls = 0
		o.last = observation{}
		o.ready = nil
		o.mu.Unlock()
		go serve(l, token, peer)
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		c, err := client(ctx, e, mode)
		check(err)
		c.SetDeadline(start.Add(3 * time.Second))
		_, err = io.WriteString(c, token)
		check(err)
		b := make([]byte, len(token))
		_, err = io.ReadFull(c, b)
		check(err)
		obs := inspect(c)
		c.Close()
		cancel()
		via := mode == "socks" || mode == "http"
		calls := 1
		if via {
			o.mu.Lock()
			obs = o.last
			calls = o.calls
			o.mu.Unlock()
		}
		confirmed := string(b) == token && obs.port == <-peer
		check(enc.Encode(evidence{mode, epoch, time.Since(start).Milliseconds(), calls, via || strings.HasPrefix(mode, "adapter"), obs.source, obs.bound, confirmed}))
	}
	check(in.Err())
}

func configure(e endpoint) *observer {
	config := fmt.Sprintf(`mode: rule
find-process-mode: off
ipv6: false
log-level: silent
geo-auto-update: false
dns: {enable: false, use-system-hosts: false}
profile: {store-selected: false}
rules:
  - AND,((IP-CIDR,%s/32,no-resolve),(DST-PORT,%d)),DIRECT
  - MATCH,REJECT
`, e.address.Addr(), e.address.Port())
	cfg, err := executor.ParseWithBytes([]byte(config))
	check(err)
	if cfg.General.Tun.Enable || cfg.General.AllowLan || cfg.NTP.Enable || cfg.DNS.Enable || len(cfg.Listeners)+len(cfg.Tunnels) != 0 {
		panic("configuration")
	}
	o := &observer{Proxy: cfg.Proxies["DIRECT"], endpoint: e}
	cfg.Proxies["DIRECT"] = o
	executor.ApplyConfig(cfg, true)
	return o
}
