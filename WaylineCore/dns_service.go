package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/miekg/dns"
)

type dnsCommand struct {
	Op, Canary, Domain, Kind, Version string
	Config                            dnsConfig
	Network                           dnsNetwork
	Routes                            map[string]string
	Tests                             []dnsServer
	HTTPS, Follow                     bool
	Addresses                         []string
}
type dnsResult struct {
	Port, Count, Hits, Size int
	Records                 []dnsEntry
	Web                     []dnsAttemptInfo `json:",omitempty"`
	OK                      bool
}

// Each request measures one explicit route. Do not let a reserved server
// ID, policy fallback or protected name replace the selected test target.
func (cmd *dnsCommand) measure() dnsResult {
	return cmd.measureContext(context.Background())
}

func (cmd *dnsCommand) measureContext(parent context.Context) dnsResult {
	if len(cmd.Tests) != 1 || cmd.HTTPS || cmd.Domain != "example.com" || cmd.Kind != "A" || cmd.Config.Network.Conflict {
		return dnsResult{}
	}
	if _, protected := cmd.Config.private(cmd.Domain); protected {
		return dnsResult{}
	}
	cmd.Tests[0].ID = "measurement"
	return dnsResult{Records: cmd.probeContext(parent), OK: true}
}

// Only a fresh standalone child accepts this stream. EOF revokes all
// outstanding queries, including dials relayed to the proxy core.
func (cmd *dnsCommand) serveMeasurements(in *bufio.Scanner, enc *json.Encoder) {
	if len(cmd.Tests) != 1 {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	var group sync.WaitGroup
	defer group.Wait()
	defer cancel()
	var writer sync.Mutex
	slots := make(chan struct{}, 64)
	for in.Scan() {
		var job struct {
			Index        int
			Route, Proxy string
		}
		if json.Unmarshal(in.Bytes(), &job) != nil || (job.Proxy != "" && cmd.Version == "") {
			return
		}
		select {
		case slots <- struct{}{}:
		case <-ctx.Done():
			return
		}
		group.Add(1)
		go func() {
			defer group.Done()
			defer func() { <-slots }()
			// The policy and network snapshot are read-only. Each query owns
			// its server, route map, diagnostics and five-second deadline.
			q := *cmd
			q.Op = "measure"
			q.Tests = []dnsServer{cmd.Tests[0]}
			q.Tests[0].Route = job.Route
			q.Config.Routes = map[string]string{job.Route: job.Proxy}
			result := q.measureContext(ctx)
			writer.Lock()
			defer writer.Unlock()
			if ctx.Err() == nil && enc.Encode(struct {
				Index int
				dnsResult
			}{job.Index, result}) != nil {
				cancel()
			}
		}()
	}
}

func (cmd *dnsCommand) probe() []dnsEntry {
	return cmd.probeContext(context.Background())
}

func (cmd *dnsCommand) probeContext(parent context.Context) []dnsEntry {
	c := &cmd.Config
	if c.Network.Conflict || len(cmd.Tests) > 32 {
		return nil
	}
	kind, ok := dns.StringToType[cmd.Kind]
	if !ok {
		return nil
	}
	if _, local := c.private(cmd.Domain); local {
		cmd.Tests = []dnsServer{{ID: "private"}}
	}
	entries := make([]dnsEntry, len(cmd.Tests))
	var group sync.WaitGroup
	for i, s := range cmd.Tests {
		group.Add(1)
		go func() {
			defer group.Done()
			start := time.Now()
			budget := dnsQueryBudget
			if cmd.Op == "measure" {
				budget = dnsAttempt
			}
			ctx, cancel := context.WithTimeout(parent, budget)
			defer cancel()
			q := new(dns.Msg).SetQuestion(dns.Fqdn(cmd.Domain), kind)
			// Only addressless placeholders represent built-in diagnostics.
			// A saved server ID cannot opt the caller into a plaintext baseline.
			role := ""
			if s.Address == "" {
				role = s.ID
			}
			e := dnsEntry{Name: cmd.Domain, Kind: cmd.Kind, Source: s.Name, Transport: s.Transport, Route: s.Route, Status: "失败", Probe: &dnsReport{Policy: role == "policy"}}
			var r *dns.Msg
			switch role {
			case "private", "policy":
				r = c.resolve(ctx, q, cmd.Domain, "system", &e)
			case "baseline":
				e.Transport, e.Route = "UDP/TCP", "系统网络"
				for _, ip := range c.Network.LAN {
					if net.ParseIP(ip) == nil {
						continue
					}
					if ctx.Err() != nil {
						break
					}
					trace := e.Probe.begin(dnsServer{Route: "system"}, "response")
					var err error
					r, err = c.plain(ctx, q, net.JoinHostPort(ip, "53"), nil)
					e.Probe.finish(trace, err)
					if r != nil {
						break
					}
				}
			default:
				if s.Route != "direct" {
					s.Route = c.Routes[s.Route]
				}
				if s.Route != "" {
					r, _ = c.exchange(ctx, q, s, e.Probe)
				} else {
					e.Status = "出口或服务器不可用"
					s.Route = e.Route
					e.Probe.finish(e.Probe.begin(s, "proxy"), dnsFailure{kind: "route"})
				}
			}
			e.MS = time.Since(start).Milliseconds()
			if r == nil && len(e.Probe.Attempts) == 0 {
				failure := "route"
				if ctx.Err() != nil {
					failure = "budget"
				} else if role == "baseline" || role == "private" {
					failure = "private"
				}
				e.Probe.finish(e.Probe.begin(dnsServer{}, "response"), dnsFailure{kind: failure})
			}
			if r != nil {
				e.Status = dns.RcodeToString[r.Rcode]
				e.TTL = ttlOf(r)
				ips := answerIPs(r)
				for _, ip := range ips {
					if e.Address != "" {
						e.Address += ", "
					}
					e.Address += ip
				}
				if cmd.HTTPS && len(ips) > 0 && role != "private" {
					// Testing the destination is a separate direct request, outside DNS timing.
					web, stop := context.WithTimeout(parent, dnsAttempt)
					e.Status += " · " + c.httpsProbe(web, cmd.Domain, ips[0], e.Probe)
					stop()
				}
			}
			entries[i] = e
		}()
	}
	group.Wait()
	return entries
}

// The Hosts editor still validates its first draft address inline.
func (c *dnsConfig) httpsProbe(ctx context.Context, name, ip string, report *dnsReport) string {
	info := c.checkHTTPS(ctx, name, ip, nil, 0)
	switch info.Failure {
	case "skipped":
		return "跳过 HTTPS"
	case "invalid":
		return "域名无效"
	case "":
		return fmt.Sprintf("TLS ✓ · HTTP %d", info.Code)
	default:
		report.HTTPS = &info
		return "HTTPS 失败"
	}
}

// Each bounded batch preserves input order, including skipped addresses.
// Only the live controller can supply a rule-routed dial.
func (cmd *dnsCommand) verifyHTTPS(parent context.Context, rt *localRuntime, generation uint64) dnsResult {
	if cmd.Config.Network.Conflict || len(cmd.Addresses) == 0 || len(cmd.Addresses) > 6 ||
		cmd.Follow != (rt != nil) || cmd.HTTPS || len(cmd.Tests) != 0 {
		return dnsResult{}
	}
	if _, protected := cmd.Config.private(cmd.Domain); protected {
		return dnsResult{}
	}
	results := make([]dnsAttemptInfo, len(cmd.Addresses))
	var group sync.WaitGroup
	for i, ip := range cmd.Addresses {
		group.Add(1)
		go func() {
			defer group.Done()
			ctx, cancel := context.WithTimeout(parent, dnsAttempt)
			defer cancel()
			results[i] = cmd.Config.checkHTTPS(ctx, cmd.Domain, ip, rt, generation)
		}()
	}
	group.Wait()
	return dnsResult{OK: true, Web: results}
}

func (c *dnsConfig) checkHTTPS(ctx context.Context, name, ip string, rt *localRuntime, generation uint64) dnsAttemptInfo {
	addr, err := netip.ParseAddr(ip)
	addr = addr.Unmap()
	if err != nil || addr.Zone() != "" || addr.IsPrivate() || !addr.IsGlobalUnicast() {
		return dnsAttemptInfo{Failure: "skipped"}
	}
	if _, valid := dns.IsDomainName(name); !valid || !strings.Contains(name, ".") || strings.ContainsAny(name, " /\\\r\n:@?#%") {
		return dnsAttemptInfo{Failure: "invalid"}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodHead, "https://"+name+"/", nil)
	if err != nil {
		return dnsAttemptInfo{Failure: "invalid"}
	}
	transport := &http.Transport{DisableKeepAlives: true, DialContext: func(context.Context, string, string) (net.Conn, error) {
		address := netip.AddrPortFrom(addr, 443).String()
		if rt != nil {
			// INNER returns a pipe immediately. Keep the original request
			// context alive for the actual Mihomo dial behind that pipe.
			pin := &serviceTrace{ctx: ctx, target: addr}
			return rt.serviceDial(ctx, serviceRequest{Generation: generation}, req.URL.Hostname()+":443", make(chan serviceResponse, 1), pin)
		}
		// The DNS upstream socket policy is IPv4-only. HTTPS can also
		// verify AAAA answers bound to the same verified physical interface.
		d := new(net.Dialer)
		if c.egress != nil {
			if !c.egress.current() {
				return nil, unavailable
			}
			d = dnsInterfaceDialer(c.egress.index, addr.Is6())
		}
		return d.DialContext(ctx, "tcp", address)
	}}
	return httpsResponse(transport, req)
}

func httpsResponse(transport *http.Transport, req *http.Request) dnsAttemptInfo {
	trace := &dnsTrace{start: time.Now(), info: dnsAttemptInfo{Stage: "tcp"}}
	resp, err := transport.RoundTrip(trace.request(req))
	info := trace.snapshot(err)
	if err == nil {
		resp.Body.Close()
		info.Code = resp.StatusCode
	}
	return info
}

func newDNS() *dnsEngine {
	return &dnsEngine{pending: newDNSBatch(), gate: make(chan struct{}, 128), cache: make(map[string]dnsCached)}
}
func (e *dnsEngine) start() (int, func(), error) {
	var closers []func()
	closeAll := func() {
		for _, f := range closers {
			f()
		}
	}
	tcp, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return 0, closeAll, issue("dnsStart", "tcpListen", 0, err)
	}
	closers = append(closers, func() { tcp.Close() })
	udp, err := net.ListenPacket("udp4", tcp.Addr().String())
	if err != nil {
		return 0, closeAll, issue("dnsStart", "udpListen", 0, err)
	}
	closers = append(closers, func() { udp.Close() })
	for _, srv := range []*dns.Server{{Listener: tcp, Handler: e}, {PacketConn: udp, Handler: e}} {
		go srv.ActivateAndServe()
	}
	for _, proto := range []string{"tcp", "udp"} {
		m := new(dns.Msg).SetQuestion(dns.Fqdn(e.canary), dns.TypeA)
		r, _, err := (&dns.Client{Net: proto, Timeout: time.Second}).Exchange(m, tcp.Addr().String())
		if err != nil || len(answerIPs(r)) != 1 || answerIPs(r)[0] != "192.0.2.117" {
			reason := "tcpTest"
			if proto == "udp" {
				reason = "udpTest"
			}
			return 0, closeAll, issue("dnsStart", reason, 0, err)
		}
	}
	for _, role := range []string{"direct", "node", "rule"} {
		l, err := serveLink(role, e.handleCore(role))
		if err != nil {
			return 0, closeAll, issue("dnsStart", "roleLink", 0, err)
		}
		closers = append(closers, func() { l.Close() })
	}
	return tcp.Addr().(*net.TCPAddr).Port, closeAll, nil
}

// The DNS worker only sends a failure frame for TUN startup. Never include
// the underlying error or the request, even if the parent is authenticated.
func reportDNSFailure(enc *json.Encoder, failure tunIssue) {
	_ = enc.Encode(struct {
		dnsResult
		TUNFailure tunIssue
	}{TUNFailure: failure})
}

func serveDNS(out io.Writer, session string) {
	if session != "" {
		dir, err := os.Getwd()
		if err != nil {
			return
		}
		info, err := os.Stat(".")
		if err != nil {
			return
		}
		defer orphanCleanup(dir, info, os.Getppid())()
	}
	var exit *dnsExit
	var version string
	e := newDNS()
	in := bufio.NewScanner(os.Stdin)
	in.Buffer(nil, 2<<20)
	enc := json.NewEncoder(out)
	port := 0
	first := true
	for in.Scan() {
		var cmd dnsCommand
		if json.Unmarshal(in.Bytes(), &cmd) != nil {
			return
		}
		if session != "" {
			if exit == nil {
				if cmd.Op != "start" {
					return
				}
				version = cmd.Version
				var failure tunIssue
				exit, failure = claimDNSExit(session, version)
				if failure != "" {
					reportDNSFailure(enc, failure)
					return
				}
			}
			if cmd.Op == "update" && cmd.Version != "" {
				version = cmd.Version
			}
			if version != cmd.Version || !exit.current() || !currentDNSVersion(version) {
				if cmd.Op == "start" {
					reportDNSFailure(enc, issue("dnsStart", "revoked", 0, nil))
				}
				return
			}
			cmd.Config.egress = exit.forVersion(version)
		}
		cmd.Config.Network = cmd.Network
		cmd.Config.Routes = cmd.Routes
		cmd.Config.Version = cmd.Version
		if cmd.Version == "" && len(cmd.Routes) > 0 {
			return
		}
		cmd.Config.Canary = cmd.Canary
		if cmd.Op == "measureStream" {
			if first && session == "" {
				cmd.serveMeasurements(in, enc)
			}
			return
		}
		first = false
		if cmd.Op == "https" {
			if cmd.Follow || enc.Encode(cmd.verifyHTTPS(context.Background(), nil, 0)) != nil {
				return
			}
			continue
		}
		if cmd.Op == "probe" {
			enc.Encode(dnsResult{Records: cmd.probe(), OK: true})
			return
		}
		// Withdraw admission before cancelling old work, including same-graph
		// network changes and explicit cache clears.
		changed := cmd.Op == "start" || cmd.Op == "update" || cmd.Op == "clear"
		if changed && !withdrawDNS() {
			if session != "" && cmd.Op == "start" {
				reportDNSFailure(enc, issue("dnsStart", "withdraw", 0, nil))
			}
			return
		}
		switch cmd.Op {
		case "start", "update":
			if cmd.Network.Conflict || cmd.Canary == "" {
				if session != "" && cmd.Op == "start" {
					reportDNSFailure(enc, issue("dnsStart", "config", 0, nil))
				}
				return
			}
			cmd.Config.pool = &dohPool{}
			if cmd.Op == "start" {
				// Only the local canary can answer during the listener self-check.
				e.canary = cmd.Canary
				var closeAll func()
				var err error
				port, closeAll, err = e.start()
				defer closeAll()
				defer withdrawDNS()
				if err != nil {
					if failure, ok := err.(tunIssue); ok && session != "" {
						reportDNSFailure(enc, failure)
					}
					return
				}
				if exit != nil && !cmd.Config.egress.current() {
					reportDNSFailure(enc, issue("dnsStart", "revoked", 0, nil))
					return
				}
			}
			e.install(&cmd.Config)
		case "check":
			// Prove the default pool can answer before publishing a system resolver.
			ctx, cancel := context.WithTimeout(context.Background(), dnsQueryBudget)
			q := new(dns.Msg).SetQuestion("example.com.", dns.TypeA)
			r := e.cfg.preflight(ctx, q)
			cancel()
			if enc.Encode(dnsResult{OK: len(answerIPs(r)) > 0}) != nil {
				return
			}
			continue
		case "clear":
			e.mu.Lock()
			e.clearLocked()
			e.mu.Unlock()
		case "record":
			e.mu.Lock()
			e.recordLocked(cmd.Config.Record)
			e.mu.Unlock()
		case "erase":
			e.mu.Lock()
			e.recordEpoch++
			e.entries = nil
			e.mu.Unlock()
		case "stats":
		default:
			return
		}
		if changed && (e.cfg == nil || !publishDNS(e.cfg.Version)) {
			if session != "" && cmd.Op == "start" {
				reportDNSFailure(enc, issue("dnsStart", "publish", 0, nil))
			}
			return
		}
		e.mu.Lock()
		if cmd.Canary != "" {
			e.canary = cmd.Canary
		}
		data := dnsResult{Port: port, Count: e.queries, Hits: e.hits, Size: len(e.cache), Records: e.entries, OK: true}
		e.entries = nil
		e.mu.Unlock()
		if enc.Encode(data) != nil {
			return
		}
	}
}

// Do not use a Hosts entry or a protected suffix to qualify a public pool.
func (c *dnsConfig) preflight(ctx context.Context, q *dns.Msg) *dns.Msg {
	if _, protected := c.private("example.com"); protected || c.Network.Conflict || !currentDNSVersion(c.Version) {
		return nil
	}
	r, _ := c.upstream(ctx, q, c.plan("example.com", "system"), nil)
	if !currentDNSVersion(c.Version) {
		return nil
	}
	return r
}
