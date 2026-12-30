//go:build wayline_loopback

package main

import (
	"net/netip"
	"net/url"
	"strconv"
)

func providerAddress(ip netip.Addr) bool { return ip.Unmap().IsLoopback() }

// Dedicated synthetic fixtures only. Never include this variant in the app.
// Prevent the implicit upstream default health URL on automatic groups.
func groupURLAllowed(kind, address, interval string) bool {
	if kind == "select" && (interval == "" || interval == "0") && address == "" {
		return true
	}
	u, err := url.Parse(address)
	if err != nil {
		return false
	}
	port, err := strconv.ParseUint(u.Port(), 10, 16)
	return err == nil && port != 0 && address == "http://127.0.0.1:"+strconv.FormatUint(port, 10)+"/204"
}
