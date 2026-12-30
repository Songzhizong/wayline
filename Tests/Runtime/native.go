// Test-only upstream reference. Build from WaylineCore with -mod=readonly,
// outside the patched vendor tree. The harness supplies a private home,
// synthetic JSON on one line and a loopback-only sandbox.
package main

import (
	"bufio"
	"fmt"
	"os"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/log"
)

func main() {
	log.SetLevel(log.SILENT)
	C.SetHomeDir(os.Getenv("HOME"))
	in := bufio.NewReader(os.Stdin)
	data, err := in.ReadBytes('\n')
	if err != nil {
		os.Exit(2)
	}
	cfg, err := config.Parse(data)
	if err != nil {
		fmt.Println("invalid")
		return
	}
	if os.Args[1] == "check" {
		fmt.Println("valid")
		return
	}
	executor.ApplyConfig(cfg, true)
	fmt.Println("ready")
	_, _ = in.ReadByte()
	executor.Shutdown()
}
