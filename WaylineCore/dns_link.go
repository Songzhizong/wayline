package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	mdns "github.com/metacubex/mihomo/dns"
	"github.com/miekg/dns"
	"golang.org/x/sys/unix"
)

// The live proxy and the resolver are separate children of the same signed app.
// Reject unrelated local processes even if they discover the private socket.
func sibling(c *net.UnixConn) bool {
	raw, err := c.SyscallConn()
	if err != nil {
		return false
	}
	var pid int
	err = raw.Control(func(fd uintptr) { pid, _ = unix.GetsockoptInt(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERPID) })
	if err != nil || pid <= 1 || os.Getppid() <= 1 {
		return false
	}
	info, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
	return err == nil && int(info.Eproc.Ppid) == os.Getppid()
}
func linkPath(name string) string {
	if name == "node" {
		if path := os.Getenv("WAYLINE_NODE_DNS_SOCKET"); path != "" {
			return path
		}
	}
	return filepath.Join(os.Getenv("WAYLINE_DNS_DIR"), name)
}
func serveLink(name string, handle func(*net.UnixConn)) (*net.UnixListener, error) {
	if os.Getenv("WAYLINE_DNS_DIR") == "" {
		return nil, unavailable
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: linkPath(name), Net: "unix"})
	if err != nil {
		return nil, err
	}
	go func() {
		for {
			conn, err := listener.AcceptUnix()
			if err != nil {
				return
			}
			if !sibling(conn) {
				conn.Close()
				continue
			}
			go func() {
				defer conn.Close()
				conn.SetDeadline(time.Now().Add(dnsQueryBudget + 2*time.Second))
				handle(conn)
			}()
		}
	}()
	return listener, nil
}
func openLink(ctx context.Context, name string) (net.Conn, error) {
	c, err := new(net.Dialer).DialContext(ctx, "unix", linkPath(name))
	if err != nil {
		return nil, err
	}
	if !sibling(c.(*net.UnixConn)) {
		c.Close()
		return nil, unavailable
	}
	if deadline, ok := ctx.Deadline(); ok {
		c.SetDeadline(deadline)
	}
	return c, nil
}

type dnsDial struct {
	Address, Route, Version string
	Deadline                int64
	Pooled                  bool
}

// Frame the reply so the reader cannot consume any tunneled bytes.
type dnsDialReply struct {
	Failure string
	Chain   []string
}

func (r dnsDialReply) write(w io.Writer) error {
	data, err := json.Marshal(r)
	if err != nil || len(data) > 65535 {
		return unavailable
	}
	_, err = w.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(data))), data...))
	return err
}

func readDNSDialReply(r io.Reader) (dnsDialReply, error) {
	var size uint16
	var reply dnsDialReply
	if err := binary.Read(r, binary.BigEndian, &size); err != nil {
		return reply, err
	}
	data := make([]byte, size)
	if _, err := io.ReadFull(r, data); err != nil {
		return reply, err
	}
	err := json.Unmarshal(data, &reply)
	return reply, err
}

func dialViaCore(ctx context.Context, addr, route, version string, pooled bool, trace *dnsTrace) (net.Conn, error) {
	c, err := openLink(ctx, "dial")
	if err != nil {
		return nil, dnsFailure{kind: "core"}
	}
	stop := context.AfterFunc(ctx, func() { c.Close() })
	defer stop()
	deadline, _ := ctx.Deadline()
	if json.NewEncoder(c).Encode(dnsDial{Address: addr, Route: route, Version: version, Pooled: pooled, Deadline: deadline.UnixMilli()}) != nil {
		c.Close()
		return nil, dnsFailure{kind: "core"}
	}
	reply, err := readDNSDialReply(c)
	if err != nil {
		c.Close()
		return nil, err
	}
	if reply.Failure != "" {
		c.Close()
		return nil, dnsFailure{kind: reply.Failure}
	}
	if !stop() || ctx.Err() != nil {
		c.Close()
		return nil, ctx.Err()
	}
	trace.connected(reply.Chain)
	// The per-request dial deadline must not kill subsequent DoH streams.
	if pooled {
		if err := c.SetDeadline(time.Time{}); err != nil {
			c.Close()
			return nil, err
		}
	}
	return c, nil
}
func (rt *localRuntime) dnsDial(conn *net.UnixConn) {
	var req dnsDial
	if json.NewDecoder(io.LimitReader(conn, 2048)).Decode(&req) != nil {
		return
	}
	addr, err := netip.ParseAddrPort(req.Address)
	if err != nil || addr.Port() == 0 {
		return
	}
	// Native match holds the tunnel read lock while resolving. Never
	// acquire rt.gate here: a PUT holds it while updating tunnel rules.
	d := &rt.dnsLinks
	d.mu.Lock()
	proxy := d.proxies[req.Route]
	if proxy == nil || !rt.ready.Load() || req.Version == "" || req.Version != d.version {
		d.mu.Unlock()
		_ = (dnsDialReply{Failure: "route"}).write(conn)
		return
	}
	deadline := time.UnixMilli(req.Deadline)
	if max := time.Now().Add(dnsAttempt); deadline.After(max) {
		deadline = max
	}
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer d.trackLocked(conn, cancel)()
	d.mu.Unlock()
	// The client cannot send tunnel bytes before the reply. Detect EOF while
	// Mihomo dials so a cancelled probe also cancels the underlying request.
	watched := make(chan struct{})
	go func() {
		defer close(watched)
		var b [1]byte
		if _, err := conn.Read(b[:]); !os.IsTimeout(err) {
			cancel()
		}
	}()
	m := &C.Metadata{NetWork: C.TCP, Type: C.INNER, InName: "WaylineDNS", DstIP: addr.Addr(), DstPort: addr.Port()}
	out, err := proxy.DialContext(ctx, m)
	conn.SetReadDeadline(time.Now())
	<-watched
	conn.SetReadDeadline(time.Now().Add(dnsQueryBudget))
	if err != nil {
		_ = (dnsDialReply{Failure: classifyDNSFailure(err).kind}).write(conn)
		return
	}
	defer out.Close()
	if ctx.Err() != nil {
		return
	}
	lifetime := 7 * time.Second
	if req.Pooled {
		// Bound the lifetime even for a permanently busy HTTP/2 relay.
		lifetime = 2 * time.Minute
		conn.SetDeadline(time.Now().Add(lifetime))
	}
	out.SetDeadline(time.Now().Add(lifetime))
	if err = (dnsDialReply{Chain: out.Chains()}).write(conn); err != nil {
		return
	}
	go func() { io.Copy(out, conn); out.Close() }()
	io.Copy(conn, out)
}

type linkedResolver struct {
	resolver.Resolver
	role string
}

func (l linkedResolver) Invalid() bool {
	// In this API true selects the linked resolver. A missing TUN sibling
	// must fail lookup rather than fall through to the system resolver.
	if dailyResolver.current.Load() != nil || os.Getenv("WAYLINE_TUN_SESSION") != "" {
		return true
	}
	_, err := os.Stat(linkPath(l.role))
	return !os.IsNotExist(err)
}
func (l linkedResolver) ExchangeContext(ctx context.Context, m *dns.Msg) (*dns.Msg, error) {
	conn, err := openLink(ctx, l.role)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	r, _, err := (&dns.Client{Net: "tcp", Timeout: dnsQueryBudget + time.Second}).ExchangeWithConnContext(ctx, m, &dns.Conn{Conn: conn})
	if err != nil || !validReply(m, r) {
		return nil, unavailable
	}
	return r, nil
}
func (l linkedResolver) lookup(ctx context.Context, name string, kind uint16) ([]netip.Addr, error) {
	// Mihomo's dual-stack dialer may call LookupIP even for a numeric node.
	// Never send an IP literal to the node bootstrap resolver.
	if ip, err := netip.ParseAddr(name); err == nil {
		ip = ip.Unmap()
		if ip.Is4() != (kind == dns.TypeA) {
			return nil, resolver.ErrIPVersion
		}
		return []netip.Addr{ip}, nil
	}
	r, err := l.ExchangeContext(ctx, new(dns.Msg).SetQuestion(dns.Fqdn(name), kind))
	if err != nil {
		return nil, err
	}
	var results []netip.Addr
	for _, v := range answerIPs(r) {
		if a, err := netip.ParseAddr(v); err == nil {
			results = append(results, a)
		}
	}
	if len(results) == 0 {
		return nil, resolver.ErrIPNotFound
	}
	return results, nil
}
func (l linkedResolver) LookupIPv4(ctx context.Context, name string) ([]netip.Addr, error) {
	return l.lookup(ctx, name, dns.TypeA)
}
func (l linkedResolver) LookupIPv6(ctx context.Context, name string) ([]netip.Addr, error) {
	return l.lookup(ctx, name, dns.TypeAAAA)
}
func (l linkedResolver) LookupIP(ctx context.Context, name string) ([]netip.Addr, error) {
	ips, err := l.LookupIPv4(ctx, name)
	if !resolver.DisableIPv6 && ctx.Err() == nil {
		other, e := l.LookupIPv6(ctx, name)
		if err != nil {
			return other, e
		}
		ips = append(ips, other...)
	}
	return ips, err
}
func (l linkedResolver) ResolveECH(ctx context.Context, name string) ([]byte, error) {
	if !l.Invalid() {
		return l.Resolver.ResolveECH(ctx, name)
	}
	return nil, resolver.ErrIPNotFound
}

// Keep DNS policy and egress in the session-bound sibling. Mihomo owns
// packet relay, TTL-aware real-IP mapping and inbound domain matching.
func installTUNDNS(r resolver.Resolver) {
	mapper := mdns.NewEnhancer(mdns.EnhancerConfig{EnhancedMode: C.DNSMapping})
	resolver.DefaultHostMapper = mapper
	resolver.DefaultService = mdns.NewService(r, mapper)
}

func linkDNS(rt *localRuntime) (*net.UnixListener, error) {
	s, err := serveLink("dial", rt.dnsDial)
	if err != nil {
		return nil, err
	}
	resolver.DefaultResolver = linkedResolver{resolver.SystemResolver, "rule"}
	resolver.ProxyServerHostResolver = linkedResolver{resolver.SystemResolver, "node"}
	resolver.DirectHostResolver = linkedResolver{resolver.SystemResolver, "direct"}
	if len(os.Args) == 2 && os.Args[1] == "run-daily-ipv4-v1" {
		installTUNDNS(resolver.DefaultResolver)
	} else if len(os.Args) == 2 && os.Args[1] == "run" {
		resolver.DefaultHostMapper = &dailyResolver
		resolver.DefaultService = &dailyResolver
	}
	return s, nil
}
func (e *dnsEngine) handleCore(role string) func(*net.UnixConn) {
	return func(c *net.UnixConn) {
		conn := &dns.Conn{Conn: c}
		if q, err := conn.ReadMsg(); err == nil {
			ctx, cancel := context.WithTimeout(context.Background(), dnsQueryBudget)
			defer cancel()
			go func() { var b [1]byte; c.Read(b[:]); cancel() }()
			if role == "node" && !e.waitForGraph(ctx) {
				return
			}
			_ = conn.WriteMsg(e.answerContext(ctx, q, role))
		}
	}
}
