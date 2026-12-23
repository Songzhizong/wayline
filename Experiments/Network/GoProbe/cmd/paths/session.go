package main

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"time"
)

// connectOnly never writes application data on the outbound connection.
// HTTP CONNECT and SOCKS negotiation are confined to the local Mixed listener.
func connectOnly(e endpoint, o *observer, mode string, epoch int) (evidence, error) {
	start := time.Now()
	row := evidence{Mode: mode, Epoch: epoch}
	if !e.allowed(e.address) {
		return row, blocked
	}
	switch mode {
	case "go", "adapter", "socks", "http":
	default:
		return row, blocked
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	o.mu.Lock()
	o.calls = 0
	o.last = observation{}
	o.ready = make(chan struct{}, 1)
	ready := o.ready
	o.mu.Unlock()
	c, err := client(ctx, e, mode)
	if err != nil {
		return row, err
	}
	defer c.Close()
	var obs observation
	if mode == "socks" || mode == "http" {
		select {
		case <-ready:
		case <-ctx.Done():
			return row, ctx.Err()
		}
		o.mu.Lock()
		obs = o.last
		row.DialCalls = o.calls
		o.mu.Unlock()
		if row.DialCalls != 1 || obs.port == 0 {
			return row, blocked
		}
	} else {
		obs = inspect(c)
		row.DialCalls = 1
	}
	row.Source = obs.source
	if e.field {
		row.Source = sourceRelation(obs.ip, e.index)
	}
	row.Bound = obs.bound
	row.Direct = mode != "go"
	row.DurationMS = time.Since(start).Milliseconds()
	// No server proof is claimed for a TCP-only connection.
	return row, nil
}

// A separate receiver checks EOF without application bytes on T0.
func verifyConnectOnly(l net.Listener, e endpoint, o *observer, mode string, epoch int, enc *json.Encoder) {
	done := make(chan bool, 1)
	go func() {
		c, err := l.Accept()
		if err != nil {
			done <- false
			return
		}
		defer c.Close()
		c.SetReadDeadline(time.Now().Add(4 * time.Second))
		b := make([]byte, 1)
		n, err := c.Read(b)
		done <- n == 0 && err == io.EOF
	}()
	row, err := connectOnly(e, o, mode, epoch)
	check(err)
	select {
	case empty := <-done:
		if !empty {
			panic("unexpected payload")
		}
	case <-time.After(5 * time.Second):
		panic("missing accept")
	}
	row.Mode = "connect-" + mode
	row.EndpointConfirmed = true
	check(enc.Encode(row))
}

func validFieldAddress(dst netip.AddrPort) bool {
	a := dst.Addr()
	return a.Is4() && a.IsGlobalUnicast() && !a.IsPrivate() && dst.Port() > 0
}

// Classify the actual local address without exporting it. An address
// association is supporting evidence, not an interface guarantee.
func sourceRelation(ip netip.Addr, idx int) string {
	if !ip.IsValid() || idx <= 0 {
		return "unknown"
	}
	all, err := net.Interfaces()
	if err != nil {
		return "unknown"
	}
	matched := 0
	for _, nic := range all {
		addresses, err := nic.Addrs()
		if err != nil {
			return "unknown"
		}
		for _, a := range addresses {
			prefix, err := netip.ParsePrefix(a.String())
			if err == nil && prefix.Addr().Unmap() == ip {
				if matched != 0 && matched != nic.Index {
					return "ambiguous"
				}
				matched = nic.Index
			}
		}
	}
	if matched == 0 {
		return "unknown"
	}
	if matched == idx {
		return "matches-route-address"
	}
	return "different-address"
}

// In an opt-in field build the Swift coordinator passes a single T1 endpoint
// via stdin. Each request supplies a fresh interface index for comparison.
// This is deliberately not an enterprise egress guard.
func fieldSession() {
	if os.Getenv("LAB_T1") != "1" || !fieldEnabled {
		os.Exit(2)
	}
	input := bufio.NewScanner(os.Stdin)
	if !input.Scan() {
		return
	}
	target, err := netip.ParseAddrPort(input.Text())
	check(err)
	e := endpoint{address: target, field: true}
	if !e.allowed(target) {
		os.Exit(2)
	}
	o := configure(e)
	enc := json.NewEncoder(os.Stdout)
	for i := 0; i < 12 && input.Scan(); i++ {
		f := strings.Fields(input.Text())
		if len(f) != 3 {
			os.Exit(2)
		}
		e.index, err = strconv.Atoi(f[1])
		check(err)
		stage, err := strconv.Atoi(f[2])
		check(err)
		if e.index <= 0 || stage < 0 {
			os.Exit(2)
		}
		row, err := connectOnly(e, o, f[0], stage)
		check(err)
		check(enc.Encode(row))
	}
}
