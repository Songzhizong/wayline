package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/config"
	_ "github.com/metacubex/mihomo/hub/executor" // supplies config.temporaryUpdateGeneral
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

func trafficConfig(policy, port string) (*config.Config, error) {
	p, err := strconv.ParseUint(port, 10, 16)
	if err != nil || p < 1024 || (policy != "LAB" && policy != "REJECT") {
		return nil, fmt.Errorf("invalid loopback fixture")
	}
	return config.Parse([]byte(fmt.Sprintf(`ipv6: false
mode: rule
proxies:
  - {name: LAB, type: socks5, server: 127.0.0.1, port: %d, udp: true}
rules:
  - 'AND,((IN-TYPE,TUN),(IP-CIDR,192.0.2.12/32,no-resolve),(DST-PORT,7443)),%s'
  - 'MATCH,REJECT-DROP'
`, p, policy)))
}

func enableTraffic(policy, port string) {
	cfg, err := trafficConfig(policy, port)
	if err != nil {
		os.Exit(65)
	}
	tunnel.UpdateProxies(cfg.Proxies, cfg.Providers)
	tunnel.UpdateRules(cfg.Rules, cfg.SubRules, cfg.RuleProviders)
	tunnel.SetMode(tunnel.Rule)
	rule := cfg.Rules[0]
	suffix := fmt.Sprintf(" --> 192.0.2.12:7443 match %s(%s) using %s", rule.RuleType(), rule.Payload(), policy)
	events := log.Subscribe()
	go func() {
		for event := range events {
			if event.LogLevel != log.INFO {
				continue
			}
			for _, protocol := range []string{"TCP", "UDP"} {
				if strings.HasPrefix(event.Payload, "["+protocol+"] ") && strings.Contains(event.Payload, " --> 192.0.2.12:7443 ") {
					if strings.HasSuffix(event.Payload, suffix) {
						fmt.Fprintln(os.Stderr, "matched", protocol, policy)
					} else {
						fmt.Fprintln(os.Stderr, "unexpected selection")
					}
				}
			}
		}
	}()
	tunnel.OnRunning()
}
