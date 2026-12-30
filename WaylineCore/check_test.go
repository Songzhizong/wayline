package main

import (
	"bytes"
	"encoding/json"
	"os"
	"os/exec"
	"testing"

	"github.com/metacubex/mihomo/component/ca"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
)

func TestMain(m *testing.M) {
	log.SetLevel(log.SILENT)
	os.Exit(m.Run())
}

func TestOffline(t *testing.T) {
	C.SetHomeDir(t.TempDir())
	for _, tc := range []struct{ name, input, code string }{
		{"empty", "{}", "invalid_configuration"},
		{"missing mode", "rules: ['MATCH,DIRECT']", "invalid_configuration"},
		{"wrong mode", "mode: global", "offline_unsupported"},
		{"duplicate", "mode: rule\nmode: rule", "unsafe_yaml"},
		{"duplicate nested", "proxies: [{type: socks5, type: ssh}]", "unsafe_yaml"},
		{"tag", "mode: !test rule", "unsafe_yaml"},
		{"TLS file", "proxies: [{type: http, tls: true, certificate: local.pem, private-key: local.key}]", "offline_unsupported"},
		{"realm file", "proxies: [{type: hysteria2, REALM_OPTS: {PRIVATE_KEY: local.key}}]", "offline_unsupported"},
		{"download file", "proxies: [{type: vless, xhttp-opts: {download-settings: {certificate: local.pem}}}]", "offline_unsupported"},
		{"state directory", "proxies: [{type: easytier, name: test}]", "offline_unsupported"},
		{"disabled adapter", "mode: rule\nproxies: [{type: tailscale, name: test}]\nrules: ['MATCH,DIRECT']", "invalid_proxy"},
		{"ignored metadata", "mode: rule\nproxies: [{name: A, type: http, server: test.invalid, port: 80, extra-path: /test, headers: {dns: example, private-key: example, dialer-proxy: example}}]\nrules: ['MATCH,DIRECT']", ""},
		{"nested path", "proxies: [{type: ss, plugin: v2ray-plugin, plugin-opts: {private-key: /tmp/key}}]", "offline_unsupported"},
		{"ssh file", "proxies: [{type: ssh, name: test, private-key: unwanted.pem}]", "offline_unsupported"},
		{"ssh pinned file", "proxies: [{type: ssh, host-key: [sample], private-key: unwanted.pem}]", "offline_unsupported"},
		{"ssh unpinned inline", "proxies: [{type: ssh, private-key: '-----BEGIN PRIVATE KEY-----'}]", "offline_unsupported"},
		{"ssh normalized file", "proxies: [{type: ssh, name: test, host-key: [sample], PRIVATE_KEY: unwanted.pem}]", "offline_unsupported"},
		{"ssh list", "proxies: [{type: ssh, host-key: [sample], private-key: [unwanted.pem]}]", "offline_unsupported"},
		{"ssh provider file", "proxy-providers: {Pool: {type: inline, payload: [{type: ssh, host-key: [sample], private-key: unwanted.pem}]}}", "offline_unsupported"},
		{"missing terminal", "mode: rule\nrules: ['DOMAIN,example.invalid,REJECT']", "invalid_fallback"},
		{"early terminal", "mode: rule\nrules: ['MATCH,DIRECT','MATCH,REJECT']", "invalid_fallback"},
		{"pass terminal", "mode: rule\nrules: ['MATCH,PASS']", "invalid_fallback"},
		{"explicit empty group", "mode: rule\nproxy-groups: [{name: g, type: select, proxies: [REJECT], empty-fallback: DIRECT}]\nrules: ['MATCH,DIRECT']", ""},
		{"unprotected exit", "mode: rule\nproxies: [{name: A, type: http, server: test.invalid, port: 80}]\nrules: ['MATCH,A']", "invalid_fallback"},
		{"wrong guard", "mode: rule\nproxies: [{name: A, type: http, server: test.invalid, port: 80}]\nrules: ['NETWORK,UDP,DIRECT','NETWORK,UDP,REJECT','MATCH,A']", "invalid_fallback"},
		{"implicit empty fallback", "mode: rule\nproxy-groups: [{name: g, type: select, proxies: [REJECT]}]\nrules: ['MATCH,DIRECT']", "unsafe_fallback"},
		{"other traffic skips UDP guard", "mode: rule\nwayline-other-traffic: 3\nproxies: [{name: A, type: http, server: test.invalid, port: 80}]\nrules: ['NETWORK,TCP,wl_follow_0','NETWORK,UDP,A','NETWORK,UDP,REJECT','MATCH,A']", "invalid_fallback"},
		{"other traffic cycle", "mode: rule\nwayline-other-traffic: 1\nrules: ['NETWORK,TCP,wl_follow_0','NETWORK,UDP,wl_follow_1','MATCH,DIRECT']", "invalid_configuration"},
		{"minimal", "mode: rule\nrules: ['MATCH,DIRECT']", ""},
		{"maximum port", "mode: rule\nrules: ['DST-PORT,65535,REJECT','MATCH,DIRECT']", ""},
		{"overflowing port", "mode: rule\nrules: ['DST-PORT,65537,REJECT','MATCH,DIRECT']", "invalid_rule"},
		{"naive outbound", "mode: rule\nproxies: [{name: example, type: naive, server: proxy.example.org, port: 443}]\nrules: ['DOMAIN,example.org,example','MATCH,REJECT']", ""},
		{"tun", "mode: rule\ntun: {enable: true, dns-hijack: []}\nrules: ['AND,((IN-TYPE,TUN),(DOMAIN,localhost)),DIRECT','MATCH,REJECT']", ""},
		{"inline", "mode: rule\nproxy-providers: {pool: {type: inline, payload: [{name: local, type: http, server: proxy.example.org, port: 8080}]}}\nproxy-groups: [{name: class, type: select, use: [pool], default-selected: local, empty-fallback: REJECT}]\nrules: ['NETWORK,UDP,class','NETWORK,UDP,REJECT','MATCH,class']", ""},
		{"two pools same name", `mode: rule
proxy-providers:
  a: {type: inline, payload: [{name: item, type: http, server: one.example.org, port: 80}]}
  b: {type: inline, payload: [{name: item, type: http, server: two.example.org, port: 80}]}
proxy-groups: [{name: group, type: select, use: [a,b], default-selected: item, empty-fallback: REJECT}]
rules: ['MATCH,REJECT']`, "group_content"},
		{"ordered mixed group", `mode: rule
proxies: [{name: relay, type: socks5, server: relay.example.org, port: 1080}]
proxy-providers:
  a: {type: inline, payload: [{name: item, type: http, server: one.example.org, port: 80, dialer-proxy: relay}]}
  b: {type: inline, payload: [{name: other, type: http, server: two.example.org, port: 80}]}
proxy-groups: [{name: group, type: select, proxies: [REJECT], use: [b,a], default-selected: item, empty-fallback: REJECT}]
rules: ['MATCH,REJECT']`, ""},
		{"implicit hijack", "mode: rule\ntun: {enable: true}\nrules: ['MATCH,DIRECT']", "offline_unsupported"},
		{"lost pin", "mode: rule\nproxy-groups: [{name: group, type: select, proxies: [DIRECT], default-selected: missing, empty-fallback: REJECT}]\nrules: ['MATCH,group']", "invalid_selection"},
		{"invalid", "mode: rule\nrules: ['MATCH,missing']", "invalid_rule"},
		{"external", "proxy-providers: {a: {type: http, url: https://example.org}}", "offline_unsupported"},
		{"file", "rule-providers: {a: {type: file, path: ../payload}}", "offline_unsupported"},
		{"geodata", "rules: ['AND,((gEoSITE,CN),(NETWORK,TCP)),DIRECT']", "offline_unsupported"},
		{"sniff", "sniffer: {skip-domain: ['geosite:cn']}", "offline_unsupported"},
		{"subrule", "sub-rules: {a: ['SRC-IP-ASN,1,DIRECT']}", "offline_unsupported"},
		{"classical", "rule-providers: {a: {type: inline, behavior: classical, payload: ['GEOSITE,cn']}}", "offline_unsupported"},
		{"dropped row", "mode: rule\nrules: ['MATCH,REJECT']\nrule-providers: {a: {type: inline, behavior: classical, payload: ['BAD,value']}}", "provider_content"},
		{"controller", "external-controller: 127.0.0.1:9090", "offline_unsupported"},
		{"multiple", "mode: rule\n---\nmode: rule", "invalid_yaml"},
		{"merge", "tun: {<<: {enable: true}}", "unsafe_yaml"},
		{"alias", "rules: [&r 'MATCH,DIRECT', *r]", "unsafe_yaml"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d := check([]byte(tc.input))
			if d == nil && tc.code != "" || d != nil && d.Code != tc.code {
				t.Fatalf("got %v, want %s", d, tc.code)
			}
		})
	}
}

func TestInlineClientCertificate(t *testing.T) {
	cert, key, _, err := ca.NewRandomTLSKeyPair(ca.KeyPairTypeP256)
	if err != nil {
		t.Fatal(err)
	}
	data, err := json.Marshal(map[string]any{
		"mode": "rule", "rules": []string{"MATCH,DIRECT"},
		"proxies": []map[string]any{{"name": "A", "type": "http", "server": "test.invalid", "port": 443,
			"tls": true, "certificate": cert, "private-key": key}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if d := check(data); d != nil {
		t.Fatal(d)
	}
}

func TestCommand(t *testing.T) {
	if os.Getenv("WAYLINE_CHECK_CHILD") == "1" {
		os.Args = []string{"WaylineCore", "check"}
		main()
		os.Exit(0)
	}
	command := exec.Command(os.Args[0], "-test.run=^TestCommand$")
	command.Env = []string{"WAYLINE_CHECK_CHILD=1", "HOME=" + t.TempDir(), "TMPDIR=" + t.TempDir()}
	command.Stdin = bytes.NewBufferString("mode: rule\nrules: ['DOMAIN,example.org,DIRECT','MATCH,private-marker']")
	data, err := command.CombinedOutput()
	var response result
	if err == nil || command.ProcessState.ExitCode() != 1 || bytes.Contains(data, []byte("private-marker")) ||
		json.Unmarshal(data, &response) != nil || response.SchemaVersion != 1 || response.Valid ||
		len(response.Diagnostics) != 1 || response.Diagnostics[0].Index == nil || *response.Diagnostics[0].Index != 1 {
		t.Fatal("expected one redacted rule diagnostic")
	}
}
