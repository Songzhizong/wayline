// Added only to a temporary acceptance build of WaylineCore.
package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"

	"github.com/metacubex/mihomo/adapter/outbound"
	C "github.com/metacubex/mihomo/constant"
)

func init() {
	if len(os.Args) != 2 || os.Args[1] != "run-single-target-v2" {
		return
	}
	net.WaylineRecordTCP = func(port, index int) {
		out, err := os.OpenFile(proofFile, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
		if err != nil {
			os.Exit(1)
		}
		_, err = fmt.Fprintln(out, port, index)
		if out.Close() != nil || err != nil {
			os.Exit(1)
		}
	}
}

func stoppedTCP(err error, port, index int) bool {
	var stop *net.WaylineTCPStop
	return errors.As(err, &stop) && stop.Port == port && stop.Index == index
}

func verifyTCPExit(ctx context.Context, direct C.Proxy, exit *net.Interface) bool {
	if exit.Index <= 0 {
		return false
	}
	// Require the interception point to be active before attempting any
	// non-loopback dial. An ordinary connection failure is never evidence.
	sentinel, err := new(net.Dialer).DialContext(ctx, "tcp4", "127.0.0.1:0")
	if sentinel != nil {
		sentinel.Close()
		return false
	}
	var stop *net.WaylineTCPStop
	if !errors.As(err, &stop) || stop.Port != 0 {
		return false
	}
	// Same destination, no Mihomo policy. A missing bind must be observable.
	addr := netip.AddrPortFrom(singleTargetIP, 7443)
	raw, err := new(net.Dialer).DialContext(ctx, "tcp4", addr.String())
	if raw != nil {
		raw.Close()
		return false
	}
	if !stoppedTCP(err, 7443, 0) {
		return false
	}
	conn, err := direct.DialContext(ctx, &C.Metadata{Type: C.TUN, NetWork: C.TCP, DstIP: singleTargetIP, DstPort: 7443})
	if conn != nil {
		conn.Close()
		return false
	}
	if !stoppedTCP(err, 7443, exit.Index) {
		return false
	}
	// The SOCKS destination differs from its server. Only the server socket
	// should dial the captured /32, including for UDP ASSOCIATE.
	node, err := outbound.NewSocks5(outbound.Socks5Option{
		Name: "Fixture", Server: singleTargetIP.String(), Port: 1080, UDP: true,
	})
	if err != nil {
		return false
	}
	dst := netip.MustParseAddr("203.0.113.10")
	conn, err = node.DialContext(ctx, &C.Metadata{Type: C.TUN, NetWork: C.TCP, DstIP: dst, DstPort: 443})
	if conn != nil {
		conn.Close()
		return false
	}
	if !stoppedTCP(err, 1080, exit.Index) {
		return false
	}
	packet, err := node.ListenPacketContext(ctx, &C.Metadata{Type: C.TUN, NetWork: C.UDP, DstIP: dst, DstPort: 443})
	if packet != nil {
		packet.Close()
		return false
	}
	return stoppedTCP(err, 1080, exit.Index)
}
