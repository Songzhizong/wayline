// Test-only upstream reference. Build from WaylineCore with -mod=readonly,
// outside the patched vendor tree. The harness supplies a private home,
// synthetic JSON on one line and a loopback-only sandbox.
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/log"
	RP "github.com/metacubex/mihomo/rules/provider"
)

func main() {
	log.SetLevel(log.SILENT)
	C.SetHomeDir(os.Getenv("HOME"))
	in := bufio.NewReader(os.Stdin)
	data, err := in.ReadBytes('\n')
	if err != nil {
		os.Exit(2)
	}
	if os.Args[1] == "mrs" {
		behavior, err := P.ParseBehavior(os.Args[2])
		if err != nil || RP.ConvertToMrs(data, behavior, P.TextRule, os.Stdout) != nil {
			os.Exit(2)
		}
		return
	}
	cfg, err := config.Parse(data)
	if err != nil {
		// Compare the native location without emitting rule text.
		if os.Args[1] == "check" && len(os.Args) == 3 && !strings.HasPrefix(err.Error(), os.Args[2]) {
			os.Exit(2)
		}
		fmt.Println("invalid")
		return
	}
	if os.Args[1] == "check" {
		fmt.Println("valid")
		return
	}
	if os.Args[1] == "members" {
		pool := cfg.Providers["Pool"]
		if pool.Update() != nil {
			fmt.Println("null")
			return
		}
		var members [][2]string
		for _, proxy := range pool.Proxies() {
			members = append(members, [2]string{proxy.Name(), proxy.Type().String()})
		}
		_ = json.NewEncoder(os.Stdout).Encode(members)
		return
	}
	executor.ApplyConfig(cfg, true)
	fmt.Println("ready")
	_, _ = in.ReadByte()
	executor.Shutdown()
}
