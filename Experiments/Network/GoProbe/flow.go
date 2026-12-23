//go:build !synthetic

package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	R "github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	M "github.com/metacubex/mihomo/dns"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/listener/mixed"
	"github.com/metacubex/mihomo/listener/socks"
	"github.com/metacubex/mihomo/log"
	S "github.com/metacubex/mihomo/transport/socks5"
	"github.com/metacubex/mihomo/tunnel"
)

const nonce = "lab-echo-729"

func echo(c net.Conn) bool {
	c.SetDeadline(time.Now().Add(2 * time.Second))
	if _, err := io.WriteString(c, nonce); err != nil {
		return false
	}
	b := make([]byte, len(nonce))
	_, err := io.ReadFull(c, b)
	return err == nil && string(b) == nonce
}
func respond(c net.Conn) {
	b := make([]byte, len(nonce))
	if _, err := io.ReadFull(c, b); err == nil && string(b) == nonce {
		_, _ = c.Write(b)
	}
}

// Never forward a client-supplied address. Both hops terminate in this fixture.
func endpoint(hops int) (int, net.Listener) {
	l, e := net.Listen("tcp4", loop)
	must(e)
	go func() {
		c, err := l.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(4 * time.Second))
		for i := 0; i < hops; i++ {
			addr, cmd, _, err := S.ServerHandshake(c, nil)
			if err != nil || cmd != S.CmdConnect {
				return
			}
			host, _, _ := net.SplitHostPort(addr.String())
			atype := map[byte]string{1: "ipv4", 3: "domain", 4: "ipv6"}[addr[0]]
			role := "other"
			if host == "second.lab.test" {
				role = "second"
			} else if strings.HasSuffix(host, ".lab.test") {
				role = "target"
			}
			record(event{Server: fmt.Sprintf("hop%d", i+1), Via: "TCP", Question: role, Action: atype})
		}
		record(event{Server: "echo", Via: "TCP", Action: "accepted"})
		respond(c)
	}()
	return l.Addr().(*net.TCPAddr).Port, l
}

type gate struct {
	C.Tunnel
	target string
}

func (g gate) HandleTCPConn(c net.Conn, m *C.Metadata) {
	if m.RemoteAddress() != g.target {
		c.Close()
		return
	}
	g.Tunnel.HandleTCPConn(c, m)
}
func (g gate) HandleUDPPacket(p C.UDPPacket, m *C.Metadata) {
	if m.RemoteAddress() != g.target {
		p.Drop()
		return
	}
	g.Tunnel.HandleUDPPacket(p, m)
}
func udpServer() int {
	c, e := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	must(e)
	go func() {
		defer c.Close()
		b := make([]byte, 128)
		n, peer, err := c.ReadFromUDP(b)
		if err == nil && string(b[:n]) == nonce {
			record(event{Server: "echo", Via: "UDP", Action: "received"})
			c.WriteToUDP(b[:n], peer)
		}
	}()
	return c.LocalAddr().(*net.UDPAddr).Port
}
func udpTest(g gate, listen string, control net.Conn) bool {
	u, e := socks.NewUDP(listen, g)
	must(e)
	defer u.Close()
	_, e = S.ClientHandshake(control, S.ParseAddr("127.0.0.1:1"), S.CmdUDPAssociate, nil)
	if e != nil {
		return false
	}
	cli, e := net.Dial("udp4", listen)
	must(e)
	defer cli.Close()
	b, e := S.EncodeUDPPacket(S.ParseAddr(g.target), []byte(nonce))
	must(e)
	cli.SetDeadline(time.Now().Add(2 * time.Second))
	if _, e = cli.Write(b); e != nil {
		return false
	}
	buf := make([]byte, 256)
	n, e := cli.Read(buf)
	if e != nil {
		return false
	}
	_, data, e := S.DecodeUDPPacket(buf[:n])
	return e == nil && string(data) == nonce
}
func through(g gate, id string) bool {
	l, e := mixed.New(loop, g)
	must(e)
	defer l.Close()
	c, e := net.DialTimeout("tcp4", l.Address(), time.Second)
	must(e)
	defer c.Close()
	c.SetDeadline(time.Now().Add(3 * time.Second))
	if id == "c12" || id == "d07" {
		return udpTest(g, l.Address(), c)
	}
	if id == "c03" || id == "d05" {
		fmt.Fprintf(c, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", g.target, g.target)
		b := bufio.NewReader(c)
		line, e := b.ReadString('\n')
		if e != nil || !strings.Contains(line, " 200 ") {
			return false
		}
		for {
			line, e = b.ReadString('\n')
			if e != nil {
				return false
			}
			if line == "\r\n" {
				break
			}
		}
	} else {
		_, e = S.ClientHandshake(c, S.ParseAddr(g.target), S.CmdConnect, nil)
		if e != nil {
			return false
		}
	}
	return echo(c)
}
func flow(id string) {
	off := strings.HasPrefix(id, "off-")
	id = strings.TrimPrefix(id, "off-")
	a, b, c, d := startDNS("A"), startDNS("B"), startDNS("C"), startDNS("D")
	R.SystemResolver = M.NewResolver(M.Config{Main: []M.NameServer{d.ns()}}).Resolver
	R.UseSystemHosts = false
	host := id + ".lab.test"
	if id == "c01" || strings.HasPrefix(id, "d") {
		host = "127.0.0.1"
	}
	rules := "  - MATCH,DIRECT"
	proxies := ""
	hops := 0
	switch id {
	case "c04":
		rules = "  - DOMAIN," + host + ",REJECT\n" + rules
	case "c05":
		rules = "  - IP-CIDR,127.0.0.0/8,REJECT\n" + rules
	case "c06":
		rules = "  - IP-CIDR,127.0.0.0/8,REJECT,no-resolve\n" + rules
	case "c07":
		rules = "  - DOMAIN," + host + ",DIRECT\n  - IP-CIDR,127.0.0.0/8,REJECT\n" + rules
	case "c08", "c09":
		hops = 1
	case "c10":
		hops = 2
	case "c11", "c13":
		rules = "  - IP-CIDR,127.0.0.0/8,DIRECT\n  - MATCH,REJECT"
	}
	port, l := endpoint(hops)
	defer l.Close()
	if hops > 0 {
		node := "127.0.0.1"
		if id == "c09" {
			node = "node.lab.test"
		}
		proxies = fmt.Sprintf("proxies:\n  - {name: one, type: socks5, server: %s, port: %d}\n", node, port)
		rules = "  - MATCH,one"
		if hops == 2 {
			proxies += "  - {name: two, type: socks5, server: second.lab.test, port: " + strconv.Itoa(port) + ", dialer-proxy: one}\n"
			rules = "  - MATCH,two"
		}

	}
	if id == "c12" || id == "d07" {
		port = udpServer()
	}
	yaml := fmt.Sprintf(`mode: rule
find-process-mode: off
log-level: silent
ipv6: false
geo-auto-update: false
profile:
  store-selected: false
dns:
  enable: %t
  use-system-hosts: false
  nameserver: [%s]
  default-nameserver: [%s]
  direct-nameserver: [%s]
  proxy-server-nameserver: [%s]
%s
rules:
%s
`, !off, a.addr, a.addr, b.addr, c.addr, proxies, rules)
	log.SetLevel(log.SILENT)
	cfg, e := executor.ParseWithBytes([]byte(yaml))
	must(e)
	if cfg.General.Tun.Enable || cfg.General.AllowLan || cfg.NTP.Enable || cfg.DNS.Listen != "" || len(cfg.Listeners) > 0 || len(cfg.Tunnels) > 0 {
		os.Exit(3)
	}
	executor.ApplyConfig(cfg, true)
	g := gate{tunnel.Tunnel, net.JoinHostPort(host, strconv.Itoa(port))}
	var received bool
	switch id {
	case "d02":
		conn, err := net.DialTimeout("tcp4", g.target, time.Second)
		must(err)
		defer conn.Close()
		received = echo(conn)
	case "d03":
		conn, err := outbound.NewDirect().DialContext(context.Background(), &C.Metadata{DstIP: netip.MustParseAddr(host), DstPort: uint16(port), NetWork: C.TCP})
		must(err)
		defer conn.Close()
		received = echo(conn)
	case "d06":
		conn, err := net.Dial("udp4", net.JoinHostPort("127.0.0.1", strconv.Itoa(udpServer())))
		must(err)
		defer conn.Close()
		received = echo(conn)
	default:
		received = through(g, id)
	}
	time.Sleep(120 * time.Millisecond)
	marks := ""
	for _, v := range entries() {
		marks += v.Server
	}
	expected := map[string]string{"c01": "echo", "c02": "Becho", "c03": "Becho", "c04": "", "c05": "A", "c06": "Becho", "c07": "Becho", "c08": "hop1echo", "c09": "Chop1echo", "c10": "hop1hop2echo", "c11": "ABecho", "c12": "Becho", "c13": "AB", "d02": "echo", "d03": "echo", "d05": "echo", "d06": "echo", "d07": "echo"}[id]
	if off {
		expected = strings.ReplaceAll(expected, "AB", "D")
		expected = strings.NewReplacer("A", "D", "B", "D", "C", "D").Replace(expected)
		id = "off-" + id
	}
	ok := received == (!strings.HasSuffix(id, "c04") && !strings.HasSuffix(id, "c05") && !strings.HasSuffix(id, "c13")) && marks == expected
	if hops > 0 {
		seen := 0
		for _, ev := range entries() {
			if strings.HasPrefix(ev.Server, "hop") {
				seen++
				want := "target"
				if seen == 1 && hops == 2 {
					want = "second"
				}
				ok = ok && ev.Action == "domain" && ev.Question == want
			}
		}
		ok = ok && seen == hops
	}
	emit(strings.ToUpper(id), map[string]any{"echo": received, "trace": marks}, ok)
}
