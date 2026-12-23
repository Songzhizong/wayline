package main

import (
	"context"
	"encoding/json"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"time"

	M "github.com/metacubex/mihomo/dns"
	D "github.com/miekg/dns"
)

const loop = "127.0.0.1:0"

var clock = time.Now()
var lock sync.Mutex
var history []event

type event struct {
	Server, Question, Via, Action string
	AtMS                          int64
}

func record(e event) {
	lock.Lock()
	defer lock.Unlock()
	e.AtMS = time.Since(clock).Milliseconds()
	history = append(history, e)
}
func entries() []event { lock.Lock(); defer lock.Unlock(); return append([]event{}, history...) }
func emit(id string, value any, pass bool) {
	b, err := json.Marshal(struct {
		Case   string
		Result any
		Events []event
		Pass   bool
	}{id, value, entries(), pass})
	must(err)
	printlnToStdout(b)
}
func printlnToStdout(b []byte) { os.Stdout.Write(append(b, '\n')) }
func must(err error) {
	if err != nil {
		panic("lab operation failed")
	}
}

type fixture struct {
	name, addr string
	udp, tcp   *D.Server
}

func startDNS(name string) *fixture {
	l, err := net.Listen("tcp4", loop)
	must(err)
	u, err := net.ListenPacket("udp4", l.Addr().String())
	must(err)
	f := &fixture{name: name, addr: l.Addr().String()}
	f.udp = &D.Server{PacketConn: u, Handler: f}
	f.tcp = &D.Server{Listener: l, Handler: f}
	go f.udp.ActivateAndServe()
	go f.tcp.ActivateAndServe()
	return f
}
func (f *fixture) ns() M.NameServer { return M.NameServer{Net: "udp", Addr: f.addr} }
func (f *fixture) ServeDNS(w D.ResponseWriter, q *D.Msg) {
	if len(q.Question) != 1 {
		return
	}
	x := q.Question[0]
	if !strings.HasSuffix(x.Name, ".lab.test.") {
		return
	}
	id := strings.Split(x.Name, ".")[0]
	via := "UDP"
	if strings.HasPrefix(w.RemoteAddr().Network(), "tcp") {
		via = "TCP"
	}
	m := new(D.Msg)
	m.SetReply(q)
	action := "ok"
	delay := 20 * time.Millisecond
	if f.name == "A" {
		switch id {
		case "b04":
			delay = 150 * time.Millisecond
		case "b05":
			m.Rcode = D.RcodeNameError
		case "b06", "b20":
			m.Rcode = D.RcodeServerFailure
		case "b07":
			m.Rcode = D.RcodeRefused
		case "b08", "b18dead":
			action = "drop"
		case "b09":
			if via == "UDP" {
				m.Truncated = true
				action = "truncated"
			}
		case "b14":
			delay = 100 * time.Millisecond
		}
	} else if id == "b03" || id == "b05" || id == "b06" || id == "b07" {
		delay = 150 * time.Millisecond
	}
	if id == "c13" && f.name == "B" {
		m.Rcode = D.RcodeNameError
	}
	if m.Rcode != 0 {
		action = D.RcodeToString[m.Rcode]
	}
	record(event{Server: f.name, Question: id + "/" + D.TypeToString[x.Qtype], Via: via, Action: action})
	if action == "drop" {
		return
	}
	time.Sleep(delay)
	if action == "ok" {
		h := D.RR_Header{Name: x.Name, Rrtype: x.Qtype, Class: D.ClassINET, Ttl: 60}
		ip := net.IPv4(127, 0, 0, 1)
		if strings.HasPrefix(id, "b") {
			ip = net.IPv4(192, 0, 2, map[string]byte{"A": 1, "B": 2, "C": 3, "D": 4}[f.name])
		}
		if id == "b15" {
			h.Ttl = 1
			if len(entries()) > 1 {
				ip = net.IPv4(192, 0, 2, 2)
			}
		}
		switch x.Qtype {
		case D.TypeA:
			m.Answer = []D.RR{&D.A{Hdr: h, A: ip}}
		case D.TypeAAAA:
			m.Answer = []D.RR{&D.AAAA{Hdr: h, AAAA: net.ParseIP("2001:db8::1")}}
		}
	}
	_ = w.WriteMsg(m)
}

type ipv4 interface {
	LookupIPv4(context.Context, string) ([]netip.Addr, error)
}

func answer(r ipv4, id string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 7*time.Second)
	defer cancel()
	ips, err := r.LookupIPv4(ctx, id+".lab.test")
	if err != nil || len(ips) == 0 {
		return "error"
	}
	return map[string]string{"192.0.2.1": "A", "192.0.2.2": "B", "192.0.2.3": "C", "192.0.2.4": "D", "127.0.0.1": "loop"}[ips[0].String()]
}
