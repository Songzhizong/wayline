package main

import (
	"context"
	"net"
	"strings"
	"syscall"

	"github.com/miekg/dns"
	"golang.org/x/sys/unix"
)

// A UDP connect selects a source address without transmitting a packet.
// Require a live tunnel matching that address, then bind BOTH DNS transports
// to its index. Never keep a utun number as persistent VPN identity.
func vpnDialer(ip string) (*net.Dialer, error) {
	dst := net.ParseIP(ip)
	if dst == nil || !dst.IsGlobalUnicast() {
		return nil, unavailable
	}
	c, err := net.DialUDP("udp", nil, &net.UDPAddr{IP: dst, Port: 53})
	if err != nil {
		return nil, err
	}
	source := c.LocalAddr().(*net.UDPAddr).IP
	c.Close()
	devices, err := net.Interfaces()
	if err != nil {
		return nil, err
	}
	index := 0
	for _, dev := range devices {
		if dev.Flags&net.FlagUp == 0 {
			continue
		}
		addrs, _ := dev.Addrs()
		for _, addr := range addrs {
			ip, _, err := net.ParseCIDR(addr.String())
			if err != nil || !source.Equal(ip) {
				continue
			}
			if index != 0 || !(strings.HasPrefix(dev.Name, "utun") || strings.HasPrefix(dev.Name, "tun") || strings.HasPrefix(dev.Name, "tap") || strings.HasPrefix(dev.Name, "ppp") || strings.HasPrefix(dev.Name, "ipsec")) {
				return nil, unavailable
			}
			index = dev.Index
		}
	}
	if index == 0 {
		return nil, unavailable
	}
	level, opt := unix.IPPROTO_IP, unix.IP_BOUND_IF
	if dst.To4() == nil {
		level, opt = unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF
	}
	return &net.Dialer{Timeout: dnsAttempt, Control: func(_, _ string, c syscall.RawConn) error {
		var fail error
		if err := c.Control(func(fd uintptr) { fail = unix.SetsockoptInt(int(fd), level, opt, index) }); err != nil {
			return err
		}
		return fail
	}}, nil
}
func vpnDNS(ctx context.Context, q *dns.Msg, ip string) (*dns.Msg, error) {
	ctx, cancel := context.WithTimeout(ctx, dnsAttempt)
	defer cancel()
	dialer, err := vpnDialer(ip)
	if err != nil {
		return nil, err
	}
	for _, network := range []string{"udp", "tcp"} {
		r, _, err := (&dns.Client{Net: network, Dialer: dialer, Timeout: dnsAttempt}).ExchangeContext(ctx, q, net.JoinHostPort(ip, "53"))
		if err != nil {
			return nil, err
		}
		if !validReply(q, r) {
			return nil, unavailable
		}
		if !r.Truncated {
			return r, nil
		}
	}
	return nil, unavailable
}
