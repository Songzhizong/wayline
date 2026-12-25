package main

import (
	"net/netip"
	"testing"

	"github.com/metacubex/mihomo/constant"
	tun "github.com/metacubex/sing-tun"
)

func TestIsolatedStack(t *testing.T) {
	o := options(42, false)
	if o.Stack != constant.TunMips || !o.RecvMsgX || o.SendMsgX || o.FileDescriptor != 42 ||
		o.Device != "" || o.AutoRoute || o.AutoRedirect || o.AutoDetectInterface ||
		o.DNSMode != tun.DNSModeDisabled || len(o.DNSHijack)+len(o.Inet4Address)+len(o.Inet6Address) != 0 {
		t.Fatal("unexpected TUN settings")
	}
}

func TestAddressOnly(t *testing.T) {
	o := options(42, true)
	if o.MTU != 1500 || len(o.Inet4Address) != 1 || o.Inet4Address[0].String() != "198.18.0.1/30" ||
		o.AutoRoute || o.AutoRedirect || o.AutoDetectInterface || len(o.RouteAddress) != 0 || len(o.Inet6Address) != 0 ||
		o.DNSMode != tun.DNSModeDisabled || len(o.DNSHijack) != 0 {
		t.Fatal("unexpected address profile")
	}
}

func TestTrafficPolicy(t *testing.T) {
	for _, policy := range []string{"LAB", "REJECT"} {
		cfg, err := trafficConfig(policy, "56789")
		if err != nil {
			t.Fatal(err)
		}
		if len(cfg.Rules) != 2 || cfg.Rules[1].Adapter() != "REJECT-DROP" {
			t.Fatal("missing default drop")
		}
		m := constant.Metadata{Type: constant.TUN, DstIP: netip.MustParseAddr("192.0.2.12"), DstPort: 7443}
		for _, network := range []constant.NetWork{constant.TCP, constant.UDP} {
			m.NetWork = network
			ok, out := cfg.Rules[0].Match(&m, constant.RuleMatchHelper{})
			if !ok || out != policy {
				t.Fatal("unexpected target policy")
			}
		}
		wrong := []constant.Metadata{m, m, m}
		wrong[0].Type = constant.HTTP
		wrong[1].DstPort++
		wrong[2].DstIP = m.DstIP.Next()
		for _, v := range wrong {
			if ok, _ := cfg.Rules[0].Match(&v, constant.RuleMatchHelper{}); ok {
				t.Fatal("unexpected match")
			}
		}
	}
}
