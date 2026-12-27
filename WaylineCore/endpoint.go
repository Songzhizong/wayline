package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/component/ca"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/quic-go"
	"github.com/metacubex/tls"
)

// An endpoint check accepts no proxy credentials, payload or target URL.
type endpointCheck struct {
	Generation uint64
	Timeout    int
	Host       string
	Port       uint16
	Transport  string
	ServerName string
	ALPN       []string
}

type endpointResult struct {
	State string `json:"state"`
	IP    string `json:"ip,omitempty"`
}

func (s endpointCheck) valid() bool {
	if s.Timeout < 1 || s.Timeout > maxNodeTimeoutSeconds || s.Port == 0 ||
		s.Host == "" || len(s.Host) > 254 || strings.ContainsAny(s.Host, " /@?#%\r\n\t\x00") {
		return false
	}
	if strings.Contains(s.Host, ":") {
		if _, err := netip.ParseAddr(s.Host); err != nil {
			return false
		}
	}
	switch s.Transport {
	case "tcp", "socks5":
		return s.ServerName == "" && len(s.ALPN) == 0
	case "quic":
		for _, proto := range s.ALPN {
			if len(proto) == 0 || len(proto) > 255 {
				return false
			}
		}
		return len(s.ALPN) > 0 && len(s.ServerName) <= 254
	}
	return false
}

func (rt *localRuntime) checkEndpoint(w http.ResponseWriter, r *http.Request) {
	var spec endpointCheck
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&spec) != nil || decoder.Decode(&struct{}{}) != io.EOF || !spec.valid() {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	select {
	case rt.delays <- struct{}{}:
		defer func() { <-rt.delays }()
	default:
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), time.Duration(spec.Timeout)*time.Second)
	defer cancel()
	if _, status := rt.beginMeasurement(ctx, cancel, spec.Generation, "", nil); status != http.StatusOK {
		w.WriteHeader(status)
		return
	}
	result := spec.connect(ctx)
	if !rt.endMeasurement(ctx, spec.Generation) {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		result = endpointResult{State: "timedOut"}
	}
	_ = json.NewEncoder(w).Encode(result)
}

func endpointFailure(err error) endpointResult {
	var timeout net.Error
	var dnsErr *net.DNSError
	var linked dnsFailure
	switch {
	case errors.Is(err, context.DeadlineExceeded), errors.As(err, &timeout) && timeout.Timeout():
		return endpointResult{State: "timedOut"}
	case errors.Is(err, syscall.ECONNREFUSED):
		return endpointResult{State: "refused"}
	case errors.Is(err, resolver.ErrIPNotFound), errors.Is(err, resolver.ErrIPVersion),
		errors.Is(err, dialer.ErrorNoIpAddress), errors.As(err, &dnsErr), errors.As(err, &linked):
		return endpointResult{State: "dns"}
	}
	return endpointResult{State: "failed"}
}

func (s endpointCheck) connect(ctx context.Context) endpointResult {
	if s.Transport == "quic" {
		return s.quic(ctx)
	}
	// Use the same node resolver and interface finder as Mihomo's outbound
	// adapters. Never route the probe through a rule or a proxy group.
	conn, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(s.Host, strconv.Itoa(int(s.Port))))
	if err != nil {
		return endpointFailure(err)
	}
	defer conn.Close()
	ip, _, _ := net.SplitHostPort(conn.RemoteAddr().String())
	if s.Transport == "tcp" {
		return endpointResult{State: "port", IP: ip}
	}

	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	// SOCKS5 method negotiation only. Never authenticate or send CONNECT.
	var reply [2]byte
	if _, err = conn.Write([]byte{5, 2, 0, 2}); err == nil {
		_, err = io.ReadFull(conn, reply[:])
	}
	if err != nil || reply[0] != 5 || (reply[1] != 0 && reply[1] != 2) {
		return endpointResult{State: "negotiation", IP: ip}
	}
	return endpointResult{State: "reachable", IP: ip}
}

func (s endpointCheck) quic(ctx context.Context) endpointResult {
	ip, err := resolver.ResolveIPWithResolver(ctx, s.Host, resolver.ProxyServerHostResolver)
	if err != nil {
		return endpointResult{State: "dns"}
	}
	remote := netip.AddrPortFrom(ip.Unmap(), s.Port)
	pc, err := dialer.ListenPacket(ctx, dialer.ParseNetwork("udp", remote.Addr()), "", remote)
	if err != nil {
		return endpointFailure(err)
	}
	defer pc.Close()
	name := s.ServerName
	if name == "" {
		name = s.Host
	}
	session, err := quic.Dial(ctx, pc, net.UDPAddrFromAddrPort(remote), &tls.Config{
		ServerName: name, NextProtos: s.ALPN, RootCAs: ca.GetCertPool(),
	}, nil)
	if err != nil {
		return endpointFailure(err)
	}
	defer session.CloseWithError(0, "")
	return endpointResult{State: "quic", IP: remote.Addr().String()}
}
