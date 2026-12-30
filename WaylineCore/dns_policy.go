package main

import (
	"context"
	"net"
	"os"
	"path"
	"slices"
	"strings"
	"sync"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/miekg/dns"
)

type dnsRule struct {
	keys                                       []string
	Name, Domains, Kind, Server, Route, Backup string
	Enabled                                    bool
}
type dnsHost struct {
	Name, Addresses string
	Enabled         bool
	Expiry          float64
}
type dnsNetwork struct {
	Zones                    map[string][]string
	LAN, LANZones, Protected []string
	Conflict                 bool
}
type dnsConfig struct {
	egress  *dnsExit
	proxies map[string]C.Proxy
	// Not settable over IPC. Tests isolate standard-port bootstrap traffic.
	bootstrapQuery                                                                 func(context.Context, *dns.Msg, string) (*dns.Msg, error)
	pool                                                                           *dohPool
	Version                                                                        string
	Servers                                                                        []dnsServer
	Rules                                                                          []dnsRule
	Hosts                                                                          []dnsHost
	Primary, Domestic, Learned                                                     []string
	VPNDNS, Strategy, Protected, Local, Direct, Foreign, Node, Fallback, Bootstrap string
	ForeignWhenConnected, Cache, Record, Parallel, IPv6, Plaintext                 bool
	Capacity, TTL                                                                  int
	Network                                                                        dnsNetwork
	Routes                                                                         map[string]string
	Canary                                                                         string
}
type dnsEntry struct {
	Failure                                                     string     `json:",omitempty"`
	FailureCode                                                 int        `json:",omitempty"`
	standalone                                                  bool       // smart foreign policy selected while disconnected
	Probe                                                       *dnsReport `json:",omitempty"`
	BuiltinRule                                                 bool       `json:",omitempty"`
	Name, Kind, Rule, Source, Route, Transport, Status, Address string
	MS, Time                                                    int64
	TTL                                                         uint32
	Hit                                                         bool
}
type dnsCached struct {
	stored time.Time
	msg    *dns.Msg
	entry  dnsEntry
}
type dnsEngine struct {
	recording           bool
	recordEpoch, cursor uint64
	pending             *dnsBatch
	canary              string
	mu                  sync.Mutex
	cfg                 *dnsConfig
	entries             []dnsEntry
	cache               map[string]dnsCached
	hits, queries       int
	gate                chan struct{}
}

func inZone(name, zone string) bool {
	return zone != "" && (name == zone || strings.HasSuffix(name, "."+zone))
}
func (c *dnsConfig) private(name string) ([]string, bool) {
	name = strings.TrimSuffix(strings.ToLower(name), ".")
	var matched string
	for zone := range c.Network.Zones {
		if len(zone) > len(matched) && inZone(name, zone) {
			matched = zone
		}
	}
	longest := len(matched)
	// A more specific protected suffix cannot inherit a public parent resolver.
	var manual []string
	manualMatch := false
	for _, zone := range words(c.Protected) {
		if inZone(name, zone) && len(zone) > longest {
			manualMatch = true
		}
	}
	if manualMatch {
		for _, ip := range words(c.VPNDNS) {
			manual = append(manual, "vpn:"+ip)
		}
		return manual, true
	}
	// Never send a scoped query over TUN's physical exit. A strictly
	// narrower zone can win only when the primary service alone owns it.
	for _, zone := range c.Network.Protected {
		if inZone(name, zone) && (len(zone) > longest ||
			c.egress != nil && (len(zone) == longest || !slices.Contains(c.Network.LANZones, matched))) {
			return nil, true
		}
	}
	for _, zone := range c.Learned {
		if inZone(name, zone) && len(zone) > longest {
			return nil, true
		}
	}
	if longest > 0 {
		return c.Network.Zones[matched], true
	}
	if !strings.Contains(name, ".") {
		return nil, true
	}
	for _, z := range []string{"local", "localhost", "internal", "invalid", "onion", "in-addr.arpa", "ip6.arpa"} {
		if inZone(name, z) {
			return nil, true
		}
	}
	for _, z := range append(words(c.Local), "lan", "home.arpa") {
		if inZone(name, z) {
			return c.Network.LAN, true
		}
	}
	return nil, false
}
func (r dnsRule) matches(name string) bool {
	if !r.Enabled {
		return false
	}
	keys := r.keys
	if keys == nil {
		keys = words(r.Domains)
	}
	for _, key := range keys {
		switch r.Kind {
		case "exact":
			if name == key {
				return true
			}
		case "glob":
			if ok, _ := path.Match(key, name); ok {
				return true
			}
		case "suffix", "set":
			if inZone(name, key) {
				return true
			}
		}
	}
	return false
}

type dnsPlan struct {
	standalone          bool
	customRule          bool
	rule, route, backup string
	ids                 []string
}

func (c *dnsConfig) plan(name, role string) dnsPlan {
	if role == "node" {
		return dnsPlan{rule: "代理节点", route: "direct", ids: []string{c.Node}}
	}
	for _, r := range c.Rules {
		if r.matches(name) {
			return dnsPlan{rule: r.Name, route: r.Route, backup: r.Backup, ids: []string{r.Server}, customRule: true}
		}
	}
	p := dnsPlan{rule: "默认策略", backup: c.Fallback, ids: c.Primary}
	if role == "direct" && c.Direct != "" {
		p.ids = []string{c.Direct}
		p.rule = "直连出口"
		return p
	}
	if c.Strategy == "smart" {
		for _, zone := range []string{"cn", "qq.com", "taobao.com", "jd.com", "baidu.com", "bilibili.com", "aliyun.com", "tencent.com", "163.com", "weibo.com", "tmall.com", "zhihu.com", "alipay.com"} {
			if inZone(name, zone) {
				p.ids = c.Domestic
				p.rule = "国内域名"
				return p
			}
		}
		if c.Foreign != "" && (!c.ForeignWhenConnected || c.Routes["main"] != "") {
			p.rule = "其他域名"
			p.ids = []string{c.Foreign}
		} else if c.Foreign != "" && c.Version == "" {
			// Follow the policy, not the caller. DIRECT without its own
			// resolver uses this same disconnected choice until admission.
			p.standalone = true
		}
	}
	return p
}
func (c *dnsConfig) pick(id, route string) (dnsServer, bool) {
	for _, s := range c.Servers {
		if s.ID != id || !s.Enabled {
			continue
		}
		if route != "" {
			s.Route = route
		}
		if s.Route != "direct" {
			resolved := c.Routes[s.Route]
			if resolved == "" {
				return s, false
			}
			s.Route = resolved
		}
		if (s.Transport == "UDP" || s.Transport == "TCP") && (!c.Plaintext || c.Strategy == "secure") {
			return s, false
		}
		return s, true
	}
	return dnsServer{}, false
}

type dnsOutcome struct {
	dnsServer
	failure dnsFailure
}

func (c *dnsConfig) upstream(ctx context.Context, q *dns.Msg, p dnsPlan, report *dnsReport) (*dns.Msg, dnsOutcome) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	type result struct {
		msg   *dns.Msg
		s     dnsOutcome
		index int
	}
	// A graph may appear while a bootstrap or failed attempt is in flight.
	// Recheck before each retry, including another address of the same server.
	current := func() bool {
		return c.currentVersion() && (!p.standalone || dnsStandalone())
	}
	run := func(q *dns.Msg, id string, probe *dnsReport) result {
		s, ok := c.pick(id, p.route)
		if !ok {
			probe.finish(probe.begin(s, "proxy"), dnsFailure{kind: "route"})
			return result{s: dnsOutcome{s, dnsFailure{kind: "route"}}}
		}
		r, err := c.exchangeIfCurrent(ctx, q, s, probe, current)
		return result{msg: r, s: dnsOutcome{s, classifyDNSFailure(err)}}
	}
	var last dnsOutcome
	if c.Parallel && len(p.ids) > 1 && len(p.ids) <= 8 {
		results := make(chan result, len(p.ids))
		var probes [8]*dnsReport
		for i, id := range p.ids {
			var child *dnsReport
			if report != nil {
				child = &dnsReport{}
				probes[i] = child
			}
			// Pack writes EDNS extended RCODE bits into the OPT header.
			// A cancelled loser may still be packing after we return.
			request := q.Copy()
			go func() { v := run(request, id, child); v.index = i; results <- v }()
		}
		interrupt := func(err error) {
			cancel()
			for i, child := range probes {
				if child != nil {
					s, _ := c.pick(p.ids[i], p.route)
					report.Attempts = append(report.Attempts, child.interrupted(s, err)...)
				}
			}
		}
		for range p.ids {
			select {
			case v := <-results:
				child := probes[v.index]
				probes[v.index] = nil
				if v.msg != nil {
					interrupt(context.Canceled)
				}
				if report != nil {
					report.Attempts = append(report.Attempts, child.Attempts...)
				}
				if v.msg != nil {
					return v.msg, v.s
				}
				last = v.s
			case <-ctx.Done():
				interrupt(ctx.Err())
				last.failure = classifyDNSFailure(ctx.Err())
				return nil, last
			}
		}
	} else {
		for _, id := range p.ids {
			if ctx.Err() != nil {
				break
			}
			v := run(q, id, report)
			if v.msg != nil {
				return v.msg, v.s
			}
			last = v.s
		}
	}
	if p.backup != "" && ctx.Err() == nil && !dnsBudgetExpired(ctx) && current() {
		v := run(q, p.backup, report)
		return v.msg, v.s
	}
	return nil, last
}

func fixedDNS(q *dns.Msg, ips []string, ttl uint32) *dns.Msg {
	r := new(dns.Msg).SetReply(q)
	r.RecursionAvailable = true
	question := q.Question[0]
	for _, value := range ips {
		ip := net.ParseIP(value)
		if ip == nil {
			continue
		}
		header := dns.RR_Header{Name: question.Name, Class: dns.ClassINET, Rrtype: question.Qtype, Ttl: ttl}
		if question.Qtype == dns.TypeA && ip.To4() != nil {
			r.Answer = append(r.Answer, &dns.A{Hdr: header, A: ip.To4()})
		}
		if question.Qtype == dns.TypeAAAA && ip.To4() == nil {
			r.Answer = append(r.Answer, &dns.AAAA{Hdr: header, AAAA: ip})
		}
	}
	return r
}
func (c *dnsConfig) resolve(ctx context.Context, q *dns.Msg, name, role string, e *dnsEntry) *dns.Msg {
	e.BuiltinRule = true
	if c.Network.Conflict {
		e.Rule = "网络冲突"
		return nil
	}
	if ips, ok := c.private(name); ok {
		e.Rule = "内网保护"
		e.Source = "专用 DNS"
		e.Route = "系统网络"
		e.Transport = "UDP/TCP"
		var last error = dnsFailure{kind: "private"}
		if len(ips) == 0 {
			e.Probe.finish(e.Probe.begin(dnsServer{Route: "system"}, "response"), dnsFailure{kind: "private"})
		}
		for _, ip := range ips {
			if ctx.Err() != nil {
				break
			}
			var r *dns.Msg
			var err error
			trace := e.Probe.begin(dnsServer{Route: "system"}, "response")
			if strings.HasPrefix(ip, "vpn:") {
				trace.stage("vpn")
				if c.egress != nil {
					continue
				}
				r, err = vpnDNS(ctx, q, ip[4:])
			} else if net.ParseIP(ip) != nil {
				r, err = c.plain(ctx, q, net.JoinHostPort(ip, "53"), nil)
			} else {
				continue
			}
			e.Probe.finish(trace, err)
			if err == nil {
				return r
			}
			last = err
		}
		e.Failure = classifyDNSFailure(last).kind
		e.Status = "已保护"
		return nil
	}
	if !c.IPv6 && q.Question[0].Qtype == dns.TypeAAAA {
		e.Rule = "IPv6 已关闭"
		return fixedDNS(q, nil, 0)
	}
	for _, h := range c.Hosts {
		if h.Enabled && strings.EqualFold(h.Name, name) && (h.Expiry == 0 || h.Expiry > float64(time.Now().Unix())) {
			e.Rule = "Hosts"
			e.Source = "Wayline"
			return fixedDNS(q, words(h.Addresses), 1)
		}
	}
	plan := c.plan(name, role)
	e.standalone = plan.standalone
	if e.standalone && !dnsStandalone() {
		e.Status = "出口或服务器不可用"
		e.Probe.finish(e.Probe.begin(dnsServer{}, "proxy"), dnsFailure{kind: "route"})
		return nil
	}
	r, s := c.upstream(ctx, q, plan, e.Probe)
	e.BuiltinRule = !plan.customRule
	e.Rule = plan.rule
	e.Source = s.Name
	e.Transport = s.Transport
	e.Route = s.Route
	if r == nil {
		e.Failure, e.FailureCode = s.failure.kind, s.failure.code
		if ctx.Err() != nil {
			e.Failure = classifyDNSFailure(ctx.Err()).kind
		}
	}
	if r == nil && (s.Name == "" || e.Failure == "route" || e.Probe.routeUnavailable()) {
		e.Status = "出口或服务器不可用"
	}
	return r
}
func ttlOf(r *dns.Msg) uint32 {
	if len(r.Answer) == 0 {
		return 0
	}
	ttl := r.Answer[0].Header().Ttl
	for _, group := range [][]dns.RR{r.Answer, r.Ns, r.Extra} {
		for _, rr := range group {
			if rr.Header().Rrtype != dns.TypeOPT {
				ttl = min(ttl, rr.Header().Ttl)
			}
		}
	}
	return ttl
}
func (e *dnsEngine) answer(q *dns.Msg, role string) *dns.Msg {
	return e.answerContext(context.Background(), q, role)
}
func (e *dnsEngine) answerContext(caller context.Context, q *dns.Msg, role string) *dns.Msg {
	fail := new(dns.Msg).SetRcode(q, dns.RcodeServerFailure)
	if q.Response || q.Opcode != dns.OpcodeQuery || len(q.Question) != 1 || q.Question[0].Qclass != dns.ClassINET || q.IsTsig() != nil {
		return fail
	}
	select {
	case e.gate <- struct{}{}:
		defer func() { <-e.gate }()
	default:
		return fail
	}
	start := time.Now()
	question := q.Question[0]
	name := strings.TrimSuffix(strings.ToLower(question.Name), ".")
	if strings.ContainsAny(name, "\\/") || question.Qtype == dns.TypeANY {
		return fail
	}
	e.mu.Lock()
	c := e.cfg
	pending := e.pending
	epoch := e.recordEpoch
	if c != nil && !c.egress.current() {
		e.mu.Unlock()
		return fail
	}
	if name == e.canary && name != "" {
		e.mu.Unlock()
		return fixedDNS(q, []string{"192.0.2.117"}, 0)
	}
	if c == nil || caller.Err() != nil {
		e.mu.Unlock()
		return fail
	}
	// Node resolution always forces the configured direct server. During
	// startup bind just this lookup to the new tag, without publishing routes
	// or sharing the previous graph's cache, pending requests or DoH pool.
	installed := c
	if role == "node" && c.egress == nil {
		if version, err := os.Readlink(linkPath("dns-version")); err == nil && version != c.Version {
			bootstrap := *c
			bootstrap.Version, bootstrap.Cache, bootstrap.pool = version, false, nil
			c = &bootstrap
		}
	}
	entry := dnsEntry{Name: name, Kind: dns.TypeToString[question.Qtype], Time: start.UnixMilli()}
	key := role + "|" + name + "|" + entry.Kind
	cacheable := c.Cache && (question.Qtype == dns.TypeA || question.Qtype == dns.TypeAAAA) && !q.CheckingDisabled && (q.IsEdns0() == nil || !q.IsEdns0().Do())
	var r *dns.Msg
	if v, ok := e.cache[key]; cacheable && ok && start.Before(v.stored.Add(time.Duration(v.entry.TTL)*time.Second)) {
		entry = v.entry
		entry.Hit = true
		entry.Time = start.UnixMilli()
		r = v.msg.Copy()
		r.Question[0] = question
		elapsed := uint32(start.Sub(v.stored) / time.Second)
		for _, rr := range r.Answer {
			rr.Header().Ttl = min(entry.TTL, rr.Header().Ttl) - elapsed
		}
	}
	if r == nil {
		join := ""
		if cacheable {
			join = key
		}
		r, entry = e.lookupLocked(caller, c, join, q, role, entry)
		entry.Time = start.UnixMilli()
	} else {
		e.mu.Unlock()
	}
	if r == nil {
		r = fail
	}
	r.Id = q.Id
	if entry.Status == "" {
		entry.Status = dns.RcodeToString[r.Rcode]
	}
	entry.MS = time.Since(start).Milliseconds()
	entry.Address = strings.Join(answerIPs(r), ", ")
	entry.TTL = ttlOf(r)
	e.mu.Lock()
	defer e.mu.Unlock()
	if !c.egress.current() || e.cfg != installed || e.pending != pending || caller.Err() != nil ||
		(installed != c && !c.currentVersion()) ||
		(entry.standalone && !dnsStandalone()) ||
		(c.egress == nil && entry.Route != "" && entry.Route != "系统网络" && !currentDNSVersion(c.Version)) {
		return fail
	}
	e.queries++
	if entry.Hit {
		e.hits++
	} else if cacheable && entry.TTL > 0 && r.Rcode == dns.RcodeSuccess && len(r.Ns) == 0 &&
		!(entry.BuiltinRule && (entry.Rule == "Hosts" || entry.Rule == "内网保护")) {
		if c.TTL > 0 {
			entry.TTL = min(entry.TTL, uint32(c.TTL))
			for _, rr := range r.Answer {
				rr.Header().Ttl = min(entry.TTL, rr.Header().Ttl)
			}
		}
		if _, present := e.cache[key]; !present && len(e.cache) >= c.Capacity {
			for k := range e.cache {
				delete(e.cache, k)
				break
			}
		}
		cp := r.Copy()
		cp.Extra = nil
		e.cache[key] = dnsCached{start, cp, entry}
	}
	if e.recording && epoch == e.recordEpoch {
		e.cursor++
		e.entries = append(e.entries, entry)
		if len(e.entries) > 512 {
			e.entries[0] = dnsEntry{}
			e.entries = e.entries[1:]
		}
	}
	return r
}
func (e *dnsEngine) ServeDNS(w dns.ResponseWriter, q *dns.Msg) {
	r := e.answer(q, "system")
	if _, udp := w.RemoteAddr().(*net.UDPAddr); udp {
		size := 512
		if opt := q.IsEdns0(); opt != nil {
			size = min(int(opt.UDPSize()), 1232)
		}
		r.Truncate(size)
	}
	_ = w.WriteMsg(r)
}
