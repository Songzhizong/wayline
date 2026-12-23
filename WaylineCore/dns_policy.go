package main

import (
	"context"
	"github.com/miekg/dns"
	"golang.org/x/sync/singleflight"
	"net"
	"path"
	"strings"
	"sync"
	"time"
)

type dnsRule struct {
	Name, Domains, Kind, Server, Route, Backup string
	Enabled                                    bool
}
type dnsHost struct {
	Name, Addresses string
	Enabled         bool
	Expiry          float64
}
type dnsNetwork struct {
	Zones          map[string][]string
	LAN, Protected []string
	Conflict       bool
}
type dnsConfig struct {
	pool                                                                           *dohPool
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
	pending       *singleflight.Group
	canary        string
	mu            sync.Mutex
	cfg           *dnsConfig
	entries       []dnsEntry
	cache         map[string]dnsCached
	hits, queries int
	gate          chan struct{}
}

func inZone(name, zone string) bool {
	return zone != "" && (name == zone || strings.HasSuffix(name, "."+zone))
}
func (c *dnsConfig) private(name string) ([]string, bool) {
	name = strings.TrimSuffix(strings.ToLower(name), ".")
	var servers []string
	longest := 0
	for zone, ips := range c.Network.Zones {
		if inZone(name, zone) && len(zone) > longest {
			servers = ips
			longest = len(zone)
		}
	}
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
	protected := c.Network.Protected
	protected = append(append([]string{}, protected...), c.Learned...)
	for _, zone := range protected {
		if inZone(name, zone) && len(zone) > longest {
			return nil, true
		}
	}
	if longest > 0 {
		return servers, true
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
	for _, key := range words(r.Domains) {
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
func (c *dnsConfig) upstream(ctx context.Context, q *dns.Msg, p dnsPlan, report *dnsReport) (*dns.Msg, dnsServer) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	type result struct {
		msg   *dns.Msg
		s     dnsServer
		probe *dnsReport
	}
	run := func(id string) result {
		// Parallel resolvers must not share a mutable trace.
		var probe *dnsReport
		if report != nil {
			probe = &dnsReport{}
		}
		s, ok := c.pick(id, p.route)
		if !ok || p.rule == "代理节点" && s.Route != "direct" {
			probe.finish(probe.begin(s, "proxy"), dnsFailure{kind: "route"})
			return result{s: s, probe: probe}
		}
		r, _ := c.exchange(ctx, q, s, probe)
		return result{r, s, probe}
	}
	collect := func(v result) {
		if report != nil {
			report.Attempts = append(report.Attempts, v.probe.Attempts...)
		}
	}
	var last dnsServer
	if c.Parallel && len(p.ids) > 1 && len(p.ids) <= 8 {
		results := make(chan result, len(p.ids))
		for _, id := range p.ids {
			go func() { results <- run(id) }()
		}
		for range p.ids {
			select {
			case v := <-results:
				collect(v)
				if v.msg != nil {
					return v.msg, v.s
				}
				last = v.s
			case <-ctx.Done():
				return nil, last
			}
		}
	} else {
		for _, id := range p.ids {
			if ctx.Err() != nil {
				break
			}
			v := run(id)
			collect(v)
			if v.msg != nil {
				return v.msg, v.s
			}
			last = v.s
		}
	}
	if p.backup != "" && ctx.Err() == nil {
		v := run(p.backup)
		collect(v)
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
				r, err = vpnDNS(ctx, q, ip[4:])
			} else if net.ParseIP(ip) != nil {
				r, err = plainDNS(ctx, q, net.JoinHostPort(ip, "53"))
			} else {
				continue
			}
			e.Probe.finish(trace, err)
			if err == nil {
				return r
			}
		}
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
	r, s := c.upstream(ctx, q, plan, e.Probe)
	e.BuiltinRule = !plan.customRule
	e.Rule = plan.rule
	e.Source = s.Name
	e.Transport = s.Transport
	e.Route = s.Route
	if r == nil && (s.Name == "" || e.Probe.routeUnavailable()) {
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
	if c == nil {
		e.mu.Unlock()
		return fail
	}
	if name == e.canary && name != "" {
		e.mu.Unlock()
		return fixedDNS(q, []string{"192.0.2.117"}, 0)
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
	e.mu.Unlock()
	if r == nil {
		type result struct {
			reply *dns.Msg
			entry dnsEntry
		}
		resolve := func() (any, error) {
			ctx, cancel := context.WithTimeout(context.Background(), dnsQueryBudget)
			defer cancel()
			// Strip untrusted client-supplied extra records, including EDNS client subnet.
			m := new(dns.Msg).SetQuestion(question.Name, question.Qtype)
			m.CheckingDisabled = q.CheckingDisabled
			m.SetEdns0(1232, q.IsEdns0() != nil && q.IsEdns0().Do())
			meta := entry
			reply := c.resolve(ctx, m, name, role, &meta)
			return result{reply, meta}, nil
		}
		// Only join equivalent address lookups. A shared reply is immutable:
		// each requester gets its own transaction ID, question, TTL and truncation.
		var value any
		if cacheable {
			value, _, _ = pending.Do(key, resolve)
		} else {
			value, _ = resolve()
		}
		v := value.(result)
		entry = v.entry
		entry.Time = start.UnixMilli()
		if v.reply != nil {
			r = v.reply.Copy()
			r.Question[0] = question
		}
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
	if e.cfg != c {
		return fail
	}
	e.queries++
	if entry.Hit {
		e.hits++
	} else if cacheable && entry.TTL > 0 && entry.Rule != "Hosts" && entry.Rule != "内网保护" && r.Rcode == dns.RcodeSuccess && len(r.Ns) == 0 {
		if c.TTL > 0 {
			entry.TTL = min(entry.TTL, uint32(c.TTL))
			for _, rr := range r.Answer {
				rr.Header().Ttl = min(entry.TTL, rr.Header().Ttl)
			}
		}
		if len(e.cache) >= c.Capacity {
			for k := range e.cache {
				delete(e.cache, k)
				break
			}
		}
		cp := r.Copy()
		cp.Extra = nil
		e.cache[key] = dnsCached{start, cp, entry}
	}
	if c.Record {
		e.entries = append(e.entries, entry)
		if len(e.entries) > 512 {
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
