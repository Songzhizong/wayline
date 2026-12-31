// WaylineCore hosts the offline checker and supervised local runtime.
package main

import (
	"encoding/json"
	"io"
	"net"
	"os"
	"runtime/debug"
	"strings"
	"syscall"

	"github.com/metacubex/mihomo/common/queue"
	mihomoHTTP "github.com/metacubex/mihomo/component/http"
	"github.com/metacubex/mihomo/component/mmdb"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/component/resource"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener/inner"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

// Reject builds that resolve the unpatched upstream dependency.
const _ = queue.WaylineHealthQueueRevision

type diagnostic struct {
	Code    string `json:"code"`
	Section string `json:"section,omitempty"`
	Group   *int   `json:"group,omitempty"`
	Index   *int   `json:"index,omitempty"`
}

type result struct {
	SchemaVersion int                   `json:"schemaVersion"`
	MihomoVersion string                `json:"mihomoVersion"`
	Valid         bool                  `json:"valid"`
	Countries     []string              `json:"countries,omitempty"`
	Groups        map[string]groupState `json:"groups,omitempty"`
	Diagnostics   []diagnostic          `json:"diagnostics"`
}

func moduleVersion() string {
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, dep := range info.Deps {
			if dep.Path == "github.com/metacubex/mihomo" && dep.Replace == nil {
				return dep.Version
			}
		}
	}
	return ""
}

func isTUNCommand(cmd string) bool {
	protocol, _ := tunProtocol(cmd)
	return protocol != ""
}

func tunProtocol(cmd string) (string, uint8) {
	if !debugTUN {
		return "", 0
	}
	switch cmd {
	case "run-single-target-v2":
		return "WLT3", 2
	case "run-dual-target-v1":
		return "WLT6", 3
	case "run-default-ipv4-v1":
		return "WLT7", 6
	case "run-scoped-ipv4-v1":
		return "WLT9", 5
	case "check-default-ipv4-v1":
		return "WLT8", 0
	default:
		return "", 0
	}
}

func main() {
	// The upstream parser logs raw rule and provider text. Keep a private
	// descriptor for JSON only, including on panic or library-level exit.
	fd, err := syscall.Dup(1)
	if err != nil {
		os.Exit(1)
	}
	syscall.CloseOnExec(fd)
	out := os.NewFile(uintptr(fd), "result")
	null, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
	if err != nil || syscall.Dup2(int(null.Fd()), 1) != nil || syscall.Dup2(int(null.Fd()), 2) != nil {
		os.Exit(1)
	}
	log.SetLevel(log.SILENT)
	if len(os.Args) == 2 && os.Args[1] == "verify-native-detach-v1" {
		if !verifyNativeSession(os.Getenv("WAYLINE_RECOVER_SESSION")) {
			os.Exit(1)
		}
		return
	}
	if len(os.Args) == 2 && (os.Args[1] == "dns" || os.Args[1] == "dns-tun-v1") {
		grant := os.Getenv("WAYLINE_TUN_SESSION")
		if (os.Args[1] == "dns-tun-v1") != (grant != "") {
			return
		}
		serveDNS(out, grant)
		return
	}

	if len(os.Args) == 2 && (os.Args[1] == "run" || os.Args[1] == managedCommand || isTUNCommand(os.Args[1]) || os.Args[1] == "measure") {
		rt := new(localRuntime)
		if code := rt.serveCore(json.NewEncoder(out), os.Args[1] == "measure"); code != "" {
			failure := map[string]any{"event": "failed", "code": code}
			if evidence := rt.events.startupEvidence(); len(evidence) > 0 {
				failure["providers"] = evidence
			}
			_ = json.NewEncoder(out).Encode(failure)
			os.Exit(1)
		}
		return
	}
	response := result{SchemaVersion: 1, MihomoVersion: moduleVersion(), Diagnostics: []diagnostic{}}
	if failure := run(&response); failure != nil {
		response.Diagnostics = append(response.Diagnostics, *failure)
	} else {
		response.Valid = true
	}
	if json.NewEncoder(out).Encode(response) != nil || !response.Valid {
		os.Exit(1)
	}
}

func run(response *result) *diagnostic {
	if len(os.Args) != 2 || (os.Args[1] != "check" && os.Args[1] != "countries" && os.Args[1] != "preview") {
		return &diagnostic{Code: "invalid_command"}
	}
	data, err := io.ReadAll(io.LimitReader(os.Stdin, maxConfig+1))
	if err != nil || len(data) == 0 || len(data) > maxConfig {
		return &diagnostic{Code: "invalid_input"}
	}
	if os.Args[1] == "countries" {
		var addresses []string
		if json.Unmarshal(data, &addresses) != nil || len(addresses) > 4096 {
			return &diagnostic{Code: "invalid_input"}
		}
		snapshot, err := readCountry(os.Getenv("WAYLINE_COUNTRY_SHA256"))
		if err != nil {
			return &diagnostic{Code: "invalid_input"}
		}
		mmdb.LoadFromBytes(snapshot)
		db := mmdb.IPInstance()
		for _, address := range addresses {
			ip := net.ParseIP(address)
			code := ""
			if ip != nil && ip.IsGlobalUnicast() && !ip.IsPrivate() {
				for _, label := range db.LookupCode(ip) {
					if len(label) == 2 {
						code = strings.ToUpper(label)
						break
					}
				}
			}
			response.Countries = append(response.Countries, code)
		}
		return nil
	}
	dir, err := os.MkdirTemp("", "wayline-check-")
	if err != nil {
		return &diagnostic{Code: "workspace_failed"}
	}
	defer os.RemoveAll(dir)
	C.SetHomeDir(dir)
	if os.Args[1] == "preview" {
		syscall.Umask(0077)
		C.Version = moduleVersion()
		plan := &runtimePlan{preview: true}
		if failure := checkedConfig(data, plan, nil); failure != nil {
			return failure
		}
		defer closeProviders(plan)
		// Preview skips ApplyConfig. Match its address family and hosts settings
		// before the first native provider dial in this one-shot process.
		resolver.DisableIPv6 = !plan.General.IPv6
		resolver.DefaultHosts = resolver.NewHosts(plan.Hosts)
		resolver.UseSystemHosts = plan.DNS.UseSystemHosts
		// HttpRequest uses a plain dialer when inner is uninitialized.
		// Install only the preview exits, without listeners or live rules.
		mihomoHTTP.SetUA(plan.General.GlobalUA)
		resource.SetETag(plan.General.ETagSupport)
		tunnel.UpdateProxies(plan.Proxies, plan.Providers)
		tunnel.OnInnerLoading()
		inner.New(tunnel.Tunnel)
		plan.startProviders()
		response.Groups = plan.groupStates("")
		return nil
	}
	return check(data)
}
