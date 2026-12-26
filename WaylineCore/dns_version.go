package main

import (
	"context"
	"crypto/rand"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rules/wrapper"
	"golang.org/x/sys/unix"
)

// Publication is serialized with the proxy graph under localRuntime.gate.
// A generation alone repeats after a restart. Use a fresh, opaque tag for
// each installed graph. The sibling-only socket remains the authority to dial.
type dnsRelays struct {
	version string
	proxies map[string]C.Proxy
	mu      sync.Mutex
	active  map[*net.UnixConn]context.CancelFunc
}

func (d *dnsRelays) rotate(proxies map[string]C.Proxy) error {
	if os.Getenv("WAYLINE_DNS_DIR") == "" {
		return nil
	}
	tag := "v-" + rand.Text()
	// Readlink is one atomic lookup even on a cache hit. No user data, names
	// or addresses are persisted in the private child directory.
	temp := linkPath(tag)
	if supervised != nil {
		temp = supervised.root + "/" + tag
		// Set ownership before rename so readers never see a root-only version.
		if err := supervised.newDNSLink(tag, tag); err != nil {
			return err
		}
	} else if err := os.Symlink(tag, temp); err != nil {
		return err
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := os.Rename(temp, linkPath("dns-version")); err != nil {
		os.Remove(temp)
		return err
	}
	d.retireLocked()
	d.version, d.proxies = tag, proxies
	return nil
}

func (d *dnsRelays) retireLocked() {
	for c, cancel := range d.active {
		cancel()
		c.Close()
	}
	clear(d.active)
}

func (d *dnsRelays) close() {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.retireLocked()
	d.proxies = nil
	if d.version != "" && currentDNSVersion(d.version) {
		os.Remove(linkPath("dns-version"))
	}
}

func dnsStandalone() bool {
	if os.Getenv("WAYLINE_DNS_DIR") == "" {
		return true
	}
	_, err := os.Lstat(linkPath("dns-version"))
	return os.IsNotExist(err)
}

func currentDNSVersion(version string) bool {
	if version == "" { // Standalone resolver without a proxy mapping.
		return true
	}
	v, err := os.Readlink(linkPath("dns-version"))
	return err == nil && v == version
}

// Caller holds d.mu through proxy selection and registration.
func (d *dnsRelays) trackLocked(conn *net.UnixConn, cancel context.CancelFunc) func() {
	if d.active == nil {
		d.active = make(map[*net.UnixConn]context.CancelFunc)
	}
	d.active[conn] = cancel
	return func() {
		d.mu.Lock()
		delete(d.active, conn)
		d.mu.Unlock()
		cancel()
	}
}

// The resolver owns this separate acknowledgement. A nonce also identifies
// a replacement of the DNS policy within the same proxy generation.
func publishDNS(version string) bool {
	return os.Symlink(version+":"+rand.Text()+":"+strconv.Itoa(os.Getpid()), linkPath("dns-ready")) == nil
}

func withdrawDNS() bool {
	if os.Getenv("WAYLINE_DNS_DIR") == "" {
		return false
	}
	err := os.Remove(linkPath("dns-ready"))
	return err == nil || os.IsNotExist(err)
}

// During cold startup, Initial may start a health check before the parent
// has received the new graph. Wait only for the node query, never block
// provider initialization or the parent's controller verification.
func (e *dnsEngine) waitForGraph(ctx context.Context) bool {
	version, err := os.Readlink(linkPath("dns-version"))
	if err != nil {
		return os.IsNotExist(err)
	}
	for {
		e.mu.Lock()
		ready := e.cfg != nil && e.cfg.Version == version
		changed := e.pending.Done()
		e.mu.Unlock()
		if ready {
			return true
		}
		select {
		case <-ctx.Done():
			return false
		case <-changed:
			if !currentDNSVersion(version) {
				return false
			}
		}
	}
}

// v1.19.35 treats lookup errors as an IP rule miss. Gate only the native
// ResolveIP callback, preserving no-resolve, nested rule short circuiting,
// and ordinary negative answers on an unchanged resolver.
type dnsGuard struct {
	C.RuleWrapper
	version string
}

func (cfg *runtimePlan) guardDNS(version string) {
	if version == "" {
		return
	}
	for i, rule := range cfg.Rules {
		switch rule.RuleType() {
		case C.IPCIDR, C.IPSuffix, C.GEOIP, C.IPASN, C.RuleSet, C.SubRules, C.AND, C.OR, C.NOT:
			r, ok := rule.(C.RuleWrapper)
			if !ok {
				r = wrapper.NewRuleWrapper(rule)
			}
			cfg.Rules[i] = dnsGuard{r, version}
		}
	}
}

// A new TUN attachment can reuse the same proxy graph. Compare the actual
// policy across a lookup, just as standalone DNS compares its publication.
type dnsAdmission struct {
	policy *dnsEngine
	marker string
}

func (g dnsGuard) admission() (dnsAdmission, bool) {
	if s := dailyResolver.current.Load(); s != nil {
		e := s.policy.Load()
		if e == nil || e.cfg.Version != g.version || !e.cfg.egress.current() {
			return dnsAdmission{}, false
		}
		return dnsAdmission{policy: e}, true
	}
	if _, err := os.Stat(linkPath("rule")); os.IsNotExist(err) {
		return dnsAdmission{}, os.Getenv("WAYLINE_TUN_SESSION") == ""
	}
	token, err := os.Readlink(linkPath("dns-ready"))
	return dnsAdmission{marker: token}, err == nil && strings.HasPrefix(token, g.version+":") && currentDNSVersion(g.version)
}

func (g dnsGuard) Match(m *C.Metadata, h C.RuleMatchHelper) (bool, string) {
	resolve := h.ResolveIP
	if resolve == nil || m.Host == "" || m.Resolved() {
		return g.RuleWrapper.Match(m, h)
	}
	reject := false
	h.ResolveIP = func() {
		if reject || m.Resolved() {
			return
		}
		before, ok := g.admission()
		if !ok {
			reject = true
			return
		}
		resolve()
		after, ok := g.admission()
		reject = !ok || before != after
		if !reject && before.marker != "" && !m.Resolved() {
			// A killed resolver can leave both socket and marker behind.
			_, tail, _ := strings.Cut(before.marker, ":")
			_, owner, _ := strings.Cut(tail, ":")
			pid, err := strconv.Atoi(owner)
			if err != nil || pid <= 1 {
				reject = true
				return
			}
			info, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
			const zombie = 5 // SZOMB in Darwin sys/proc.h
			reject = err != nil || int(info.Eproc.Ppid) != desktopParent() || info.Proc.P_stat == zombie
		}
	}
	matched, target := g.RuleWrapper.Match(m, h)
	if reject {
		return true, "REJECT"
	}
	return matched, target
}
