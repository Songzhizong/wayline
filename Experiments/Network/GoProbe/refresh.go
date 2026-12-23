//go:build synthetic

package main

import (
	"fmt"
	R "github.com/metacubex/mihomo/component/resolver"
	"os"
	"os/exec"
	"strings"
	"time"
)

func main() {
	if os.Getenv("LAB_LOCAL") != "1" {
		os.Exit(2)
	}
	a, b := startDNS("A"), startDNS("B")
	os.Setenv("FIX_A", a.addr)
	os.Setenv("FIX_B", b.addr)
	r := R.SystemResolver
	id := os.Args[1]
	switch id {
	case "empty", "failure":
		// Fallback endpoints must be supplied before dns.init constructs the client.
		if os.Getenv("FIX_C") == "" {
			c, d := startDNS("C"), startDNS("D")
			exe, err := os.Executable()
			must(err)
			child := exec.Command(exe, id)
			child.Env = append(os.Environ(), "FIX_C="+c.addr, "FIX_D="+d.addr)
			data, err := child.Output()
			must(err)
			time.Sleep(80 * time.Millisecond)
			result := strings.TrimSpace(string(data))
			emit("B16-"+id, result, (result == "C" || result == "D") && len(entries()) == 2)
			return
		}
		os.Setenv("SYNTHETIC_DNS", id)
		result := answer(r, "b16")
		fmt.Print(result)
	case "refresh", "dead", "reset":
		os.Setenv("SYNTHETIC_DNS", "A")
		t := time.Now()
		first := answer(r, "b17start")
		if id == "refresh" {
			emit("B17-start", first, first == "A")
		}
		os.Setenv("SYNTHETIC_DNS", "B")
		if id == "reset" {
			r.ResetConnection()
			afterReset := answer(r, "b17reset")
			r.ClearCache()
			afterClear := answer(r, "b17clear")
			emit("B17-reset", first+afterReset+afterClear, first+afterReset+afterClear == "AAA" && onlyA() && len(entries()) == 3)
			return
		}
		if id == "dead" {
			result := answer(r, "b18dead")
			time.Sleep(200 * time.Millisecond)
			emit("B18", result, result == "error" && len(entries()) > 1 && onlyA())
			return
		}
		for _, sec := range []int{0, 1, 5, 30, 60, 299, 301, 360} {
			time.Sleep(time.Until(t.Add(time.Duration(sec) * time.Second)))
			result := answer(r, fmt.Sprintf("b17t%d", sec))
			want := "A"
			if sec > 300 {
				want = "B"
			}
			emit(fmt.Sprintf("B17-%d", sec), result, result == want)
		}
	default:
		os.Exit(2)
	}
}

func onlyA() bool {
	for _, e := range entries() {
		if e.Server != "A" {
			return false
		}
	}
	return true
}
