package main

import (
	"context"
	"net/netip"
	"testing"
)

func TestDenyBeforeDial(t *testing.T) {
	for _, dest := range []string{"192.0.2.1:443", "10.0.0.1:443", "127.0.0.1:1"} {
		e := endpoint{address: netip.MustParseAddrPort(dest)}
		if e.allowed(e.address) {
			t.Fatal("no fixture")
		}
		if c, err := client(context.Background(), e, "adapter"); err != blocked || c != nil {
			t.Fatal("not blocked")
		}
	}
}

func TestNoFieldRelease(t *testing.T) {
	if fieldEnabled {
		t.Skip("local-only build test")
	}
	e := endpoint{address: netip.MustParseAddrPort("203.0.113.1:443"), field: true}
	if e.allowed(e.address) {
		t.Fatal("field enabled")
	}
	if validFieldAddress(netip.MustParseAddrPort("10.0.0.1:443")) {
		t.Fatal("private target")
	}
}
