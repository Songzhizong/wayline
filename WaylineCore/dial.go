package main

import (
	"errors"
	"net"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
)

// One synchronous HandleTCPConn owns the attempts. A copied Metadata (e.g.
// Hosts) deliberately misses the lookup. Never join by host, port or time.
type dialTrace struct {
	Attempts int
	Issue    *dialIssue
}

type dialIssue struct {
	Attempts int        `json:"attempts"`
	Failure  string     `json:"failure"`
	Retried  bool       `json:"retried"`
	At       time.Time  `json:"at"`
	Outlet   string     `json:"outlet"`
	Metadata C.Metadata `json:"metadata"`
}

func (l *eventLog) observeDial(m *C.Metadata, proxy C.Proxy, err error) {
	value, ok := l.pending.Load(m)
	if !ok {
		return
	}
	d := value.(*dialTrace)
	d.Attempts++
	if err == nil && d.Issue == nil {
		return
	}
	if d.Issue == nil {
		d.Issue = new(dialIssue)
	}
	issue := d.Issue
	issue.Attempts = d.Attempts
	issue.Retried = err == nil
	if err != nil {
		issue.Failure = classifyDNSFailure(err).kind
		var dns *net.DNSError
		if errors.Is(err, resolver.ErrIPNotFound) || errors.As(err, &dns) {
			issue.Failure = "resolution"
		}
	}
	issue.At = time.Now()
	issue.Outlet = proxy.Name()
	// Copy only fields used for local attribution. No raw error, socket or inbound credentials.
	issue.Metadata = C.Metadata{NetWork: m.NetWork, Type: m.Type, SrcIP: m.SrcIP, InPort: m.InPort,
		DstIP: m.DstIP, DstPort: m.DstPort, Host: m.Host, Process: m.Process, ProcessPath: m.ProcessPath}
}

func (l *eventLog) finishDial(m *C.Metadata, d *dialTrace) {
	l.pending.Delete(m)
	issue := d.Issue
	if issue == nil || issue.Failure == "cancelled" || time.Since(issue.At) > 30*time.Minute {
		return
	}
	l.add(3, coreEvent{Code: "dial", Dial: issue})
}
