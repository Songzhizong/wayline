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

	"github.com/miekg/dns"
)

// Only interactive probes collect these details. Never send raw network errors,
// addresses, HTTP bodies or certificate contents to the UI.
type dnsReport struct {
	Policy   bool
	Attempts []dnsAttemptInfo
	HTTPS    *dnsAttemptInfo `json:",omitempty"`
}

func (r *dnsReport) routeUnavailable() bool {
	return r != nil && len(r.Attempts) > 0 && r.Attempts[len(r.Attempts)-1].Failure == "route"
}

type dnsAttemptInfo struct {
	Server, Route, Stage, Failure string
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
	return &dnsTrace{start: time.Now(), info: dnsAttemptInfo{Server: s.Name, Route: s.Route, Stage: stage}}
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
	t.info.Chain = chain
	t.info.Stage = "response"
}

func (t *dnsTrace) request(req *http.Request) *http.Request {
	if t == nil {
		return req
	}
	trace := &httptrace.ClientTrace{
		TLSHandshakeStart:    func() { t.stage("tls") },
		GotConn:              func(httptrace.GotConnInfo) { t.stage("response") },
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
	var network net.Error
	switch {
	case err == nil:
		return f
	case errors.As(err, &f):
		return f
	case errors.Is(err, context.DeadlineExceeded) || errors.As(err, &network) && network.Timeout():
		f.kind = "timeout"
	case errors.As(err, &cert):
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
	r.Attempts = append(r.Attempts, t.snapshot(err))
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
