package main

import (
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptrace"
	"sync"
	"syscall"
	"time"

	qtls "github.com/metacubex/tls"
	"github.com/miekg/dns"
)

// Only interactive probes collect these details. Never send raw network errors,
// addresses, HTTP bodies or certificate contents to the UI.
type dnsReport struct {
	mu       sync.Mutex
	active   *dnsTrace
	Policy   bool
	Attempts []dnsAttemptInfo
	HTTPS    *dnsAttemptInfo `json:",omitempty"`
}

func (r *dnsReport) routeUnavailable() bool {
	return r != nil && len(r.Attempts) > 0 && r.Attempts[len(r.Attempts)-1].Failure == "route"
}

type dnsAttemptInfo struct {
	Server, Route, Stage, Failure string
	Connected                     bool
	Chain                         []string `json:",omitempty"`
	Code                          int
	MS                            int64
}

// net/http may finish a detached dial after the request has timed out.
type dnsTrace struct {
	mu    sync.Mutex
	start time.Time
	info  dnsAttemptInfo
}

func (r *dnsReport) begin(s dnsServer, stage string) *dnsTrace {
	if r == nil {
		return nil
	}
	t := &dnsTrace{start: time.Now(), info: dnsAttemptInfo{Server: s.Name, Route: s.Route, Stage: stage}}
	r.mu.Lock()
	r.active = t
	r.mu.Unlock()
	return t
}

func (t *dnsTrace) stage(stage string) {
	if t == nil {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	t.info.Stage = stage
}

func (t *dnsTrace) connected(chain []string) {
	if t == nil {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	t.info.Connected = t.info.Route == "direct" || len(chain) > 0
	t.info.Chain = chain
	t.info.Stage = "response"
}

func (t *dnsTrace) request(req *http.Request) *http.Request {
	if t == nil {
		return req
	}
	trace := &httptrace.ClientTrace{
		TLSHandshakeStart: func() { t.stage("tls") },
		GotConn: func(httptrace.GotConnInfo) {
			t.mu.Lock()
			t.info.Connected = t.info.Route == "direct" || len(t.info.Chain) > 0
			t.info.Stage = "response"
			t.mu.Unlock()
		},
		GotFirstResponseByte: func() { t.stage("body") },
	}
	return req.WithContext(httptrace.WithClientTrace(req.Context(), trace))
}

type dnsFailure struct {
	kind string
	code int
}

func (f dnsFailure) Error() string { return f.kind }

func classifyDNSFailure(err error) dnsFailure {
	var f dnsFailure
	var cert *tls.CertificateVerificationError
	var quicCert *qtls.CertificateVerificationError
	var network net.Error
	switch {
	case err == nil:
		return f
	case errors.As(err, &f):
		return f
	case errors.Is(err, context.Canceled):
		f.kind = "cancelled"
	case errors.Is(err, context.DeadlineExceeded) || errors.As(err, &network) && network.Timeout():
		f.kind = "timeout"
	case errors.As(err, &cert), errors.As(err, &quicCert):
		f.kind = "certificate"
	case errors.Is(err, syscall.ECONNREFUSED):
		f.kind = "refused"
	case errors.Is(err, syscall.ENETUNREACH), errors.Is(err, syscall.EHOSTUNREACH):
		f.kind = "unreachable"
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF), errors.Is(err, syscall.ECONNRESET):
		f.kind = "closed"
	default:
		f.kind = "failed"
	}
	return f
}

func (t *dnsTrace) snapshot(err error) dnsAttemptInfo {
	t.mu.Lock()
	defer t.mu.Unlock()
	info := t.info
	info.MS = time.Since(t.start).Milliseconds()
	f := classifyDNSFailure(err)
	info.Failure, info.Code = f.kind, f.code
	return info
}

func (r *dnsReport) finish(t *dnsTrace, err error) {
	if r == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.active = nil
	info := t.snapshot(err)
	if (err == nil || info.Failure == "rcode") && (info.Route == "direct" || info.Route == "system") {
		info.Connected = true
	}
	r.Attempts = append(r.Attempts, info)
}

// Copy only evidence available at the time a parallel query returns. A
// cancelled operation may still be unwinding. Never wait for a losing dial.
func (r *dnsReport) interrupted(s dnsServer, err error) []dnsAttemptInfo {
	r.mu.Lock()
	defer r.mu.Unlock()
	attempts := append([]dnsAttemptInfo(nil), r.Attempts...)
	if r.active != nil {
		attempts = append(attempts, r.active.snapshot(err))
	} else if len(attempts) == 0 {
		attempts = append(attempts, dnsAttemptInfo{Server: s.Name, Route: s.Route, Failure: "unobserved"})
	}
	return attempts
}

func replyFailure(q, r *dns.Msg) error {
	switch {
	case !validReply(q, r):
		return dnsFailure{kind: "invalid"}
	case r.Truncated:
		return dnsFailure{kind: "truncated"}
	case r.Rcode != dns.RcodeSuccess && r.Rcode != dns.RcodeNameError:
		return dnsFailure{"rcode", r.Rcode}
	}
	return nil
}
