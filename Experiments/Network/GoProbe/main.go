//go:build !synthetic

package main

import (
	"context"
	"fmt"
	C "github.com/metacubex/mihomo/constant"
	M "github.com/metacubex/mihomo/dns"
	"net"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"
)

func main() {
	if os.Getenv("LAB_LOCAL") != "1" || len(os.Args) != 2 {
		os.Exit(2)
	}
	C.SetHomeDir(os.Getenv("HOME"))
	id := strings.ToLower(os.Args[1])
	if !regexp.MustCompile(`^(a[45]|b(0[1-9]|1[0-59]|20)|(off-)?c(0[1-9]|1[0-2])|c13|d0[23567])$`).MatchString(id) {
		os.Exit(2)
	}
	if strings.HasPrefix(id, "b") || strings.HasPrefix(id, "a") {
		dnsCase(id)
	} else {
		flow(id)
	}
}
func dnsCase(id string) {
	a, b := startDNS("A"), startDNS("B")
	cfg := M.Config{Main: []M.NameServer{a.ns()}, IPv6: true}
	switch id {
	case "b02", "b03", "b04", "b05", "b06", "b07":
		cfg.Main = append(cfg.Main, b.ns())
	case "b19", "b20":
		cfg.Main = []M.NameServer{b.ns()}
		cfg.Policy = []M.Policy{{Domain: "+.lab.test", NameServers: []M.NameServer{a.ns()}}}
	}
	r := M.NewResolver(cfg)
	result := ""
	ok := false
	ctx := context.Background()
	switch id {
	case "a4":
		ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip4", "127.0.0.1")
		ok = err == nil && len(ips) == 1 && ips[0].IsLoopback() && len(entries()) == 0
		result = "numeric-only"
	case "a5":
		res := &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, n, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, n, a.addr)
		}}
		ips, err := res.LookupNetIP(ctx, "ip4", "a5.lab.test.")
		ok = err == nil && len(ips) == 1 && ips[0].IsLoopback() && len(entries()) > 0
		result = "pinned-Go"
	case "b11", "b12":
		lookup := r.LookupIPv6
		if id == "b12" {
			lookup = r.LookupIP
		}
		ips, err := lookup(ctx, id+".lab.test")
		v4, v6 := 0, 0
		for _, ip := range ips {
			if ip.Is4() {
				v4++
			} else if ip.Is6() {
				v6++
			}
		}
		result = fmt.Sprintf("v4=%d v6=%d", v4, v6)
		ok = err == nil && v6 == 1 && ((id == "b11" && v4 == 0) || (id == "b12" && v4 == 1))
	case "b13":
		result = answer(r, id) + answer(r, id)
		ok = result == "AA" && len(entries()) == 1
	case "b14":
		var wg sync.WaitGroup
		results := make([]string, 12)
		for i := range results {
			wg.Add(1)
			go func() { defer wg.Done(); results[i] = answer(r, id) }()
		}
		wg.Wait()
		result = strings.Join(results, "")
		ok = result == strings.Repeat("A", 12) && len(entries()) == 1
	case "b15":
		result = answer(r, id)
		time.Sleep(1400 * time.Millisecond)
		result += answer(r, id)
		time.Sleep(300 * time.Millisecond)
		result += answer(r, id)
		ok = result == "AAB" && len(entries()) == 2
	default:
		result = answer(r, id)
		time.Sleep(200 * time.Millisecond)
		h := entries()
		count := map[string]int{}
		for _, e := range h {
			count[e.Server]++
		}
		switch id {
		case "b01", "b10", "b19":
			ok = result == "A" && len(h) == 1 && count["A"] == 1
		case "b02":
			ok = (result == "A" || result == "B") && len(count) == 2
		case "b03":
			ok = result == "A" && len(count) == 2
		case "b04", "b06", "b07":
			ok = result == "B" && len(count) == 2
		case "b05":
			ok = result == "error" && len(count) == 2
		case "b08", "b20":
			ok = result == "error" && count["A"] > 0 && count["B"] == 0
		case "b09":
			ok = result == "A" && len(h) == 2 && h[0].Via == "UDP" && h[1].Via == "TCP"
		}
	}
	emit(strings.ToUpper(id), result, ok)
}
