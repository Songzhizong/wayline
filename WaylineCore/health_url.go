//go:build !wayline_loopback

package main

import (
	"net/netip"
	"net/url"
	"strings"
)

func groupURLAllowed(_ string, address string, _ string) bool {
	if address == "" {
		return true
	}
	if !allowedDelay(address) {
		return false
	}
	// Unlike manual tests, a subscription can initiate these requests.
	u, _ := url.Parse(address)
	host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
	if ip, err := netip.ParseAddr(host); err == nil {
		ip = ip.Unmap()
		return ip.IsGlobalUnicast() && !ip.IsPrivate()
	}
	return strings.Contains(host, ".") && !strings.HasSuffix(host, ".localhost") && !strings.HasSuffix(host, ".local")
}
