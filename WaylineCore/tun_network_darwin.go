package main

import (
	"io"
	"net"
	"net/netip"
	"os"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	tun "github.com/metacubex/sing-tun"
	"golang.org/x/net/route"
	"golang.org/x/sys/unix"
)

// The separate DNS process pins one grant to a physical network. A device
// may retain its name and index across a DHCP reconfiguration.
type tunNetwork struct {
	index     int
	name      string
	gateway   netip.Addr
	addresses []netip.Prefix
}

func readTUNNetwork(index int) (tunNetwork, error) {
	dev, err := net.InterfaceByIndex(index)
	if err != nil || dev.Flags&net.FlagUp == 0 || dev.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 ||
		strings.HasPrefix(dev.Name, "utun") {
		return tunNetwork{}, unavailable
	}
	gateway, err := defaultGateway(index)
	if err != nil {
		return tunNetwork{}, err
	}
	addrs, err := dev.Addrs()
	if err != nil {
		return tunNetwork{}, err
	}
	n := tunNetwork{index: dev.Index, name: dev.Name, gateway: gateway}
	for _, addr := range addrs {
		if ip, ok := addr.(*net.IPNet); ok && ip.IP.To4() != nil && ip.IP.IsGlobalUnicast() {
			bits, size := ip.Mask.Size()
			if size != 32 {
				return tunNetwork{}, unavailable
			}
			a, _ := netip.AddrFromSlice(ip.IP.To4())
			n.addresses = append(n.addresses, netip.PrefixFrom(a, bits))
		}
	}
	if len(n.addresses) == 0 {
		return tunNetwork{}, unavailable
	}
	slices.SortFunc(n.addresses, netip.Prefix.Compare)
	return n, nil
}

func (n tunNetwork) matches(now tunNetwork) bool {
	return n.index == now.index && n.name == now.name && n.gateway == now.gateway &&
		len(n.addresses) > 0 && slices.Equal(n.addresses, now.addresses)
}

func (n tunNetwork) current() bool {
	now, err := readTUNNetwork(n.index)
	return err == nil && n.matches(now)
}

// Native detection can switch to another valid interface. A single-target
// grant cannot follow it. Never return an empty name (unbound dial).
type tunExitGuard struct {
	network tunNetwork
	native  dialer.InterfaceFinder
	retired atomic.Bool
}

func guardTUNExit(dev *net.Interface) *tunExitGuard {
	n, err := readTUNNetwork(dev.Index)
	if err != nil || n.name != dev.Name {
		return nil
	}
	g := &tunExitGuard{network: n, native: dialer.DefaultInterfaceFinder.Load()}
	if g.native == nil || !dialer.DefaultInterfaceFinder.CompareAndSwap(g.native, g) {
		return nil
	}
	return g
}

func (g *tunExitGuard) current() bool {
	if g.retired.Load() {
		return false
	}
	if dialer.DefaultInterfaceFinder.Load() != g || dialer.DefaultInterface.Load() != "" ||
		g.native.FindInterfaceName(singleTargetIP) != g.network.name || !g.network.current() {
		g.retired.Store(true)
		return false
	}
	return !g.retired.Load()
}

func (g *tunExitGuard) FindInterfaceName(dst netip.Addr) string {
	if g.current() {
		name := g.native.FindInterfaceName(dst)
		if (dst.IsLoopback() || name == g.network.name) && !g.retired.Load() {
			return name
		}
	}
	g.retired.Store(true)
	return "<invalid>"
}

// The GUI, Helper and controller namespaces differ between release and
// development. The host routing table does not. Keep one kernel-owned lock
// through final detach, including cleanup after a partially failed New.
func nativeLockFile(flags int) (*os.File, error) {
	if os.Getuid() != 0 || os.Geteuid() != 0 {
		return nil, unavailable
	}
	const path = "/private/var/run/local.wayline.native-tun.lock"
	fd, err := unix.Open(path, flags|unix.O_NOFOLLOW|unix.O_CLOEXEC|unix.O_NONBLOCK, 0600)
	if err != nil {
		return nil, err
	}
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Uid != 0 || st.Nlink != 1 || st.Mode != unix.S_IFREG|0600 {
		unix.Close(fd)
		return nil, unavailable
	}
	return os.NewFile(uintptr(fd), path), nil
}

func lockNativeTUN() (*os.File, error) {
	f, err := nativeLockFile(unix.O_CREAT | unix.O_RDWR)
	if err == nil {
		if err = unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
			f.Close()
			return nil, err
		}
	}
	return f, err
}

// The Helper runs this after the supervised process exits unexpectedly. A
// later session cannot publish its UUID until the reserved address and routes
// are free, so its live interface is never attributed to the old process.
func verifyNativeSession(id string) bool {
	if !singleTargetID.MatchString(id) {
		return false
	}
	f, err := nativeLockFile(unix.O_RDONLY)
	if err != nil {
		return os.IsNotExist(err) && verifyNativeDetach(0)
	}
	defer f.Close()
	locked := unix.Flock(int(f.Fd()), unix.LOCK_SH|unix.LOCK_NB) == nil
	var token [37]byte
	n, err := f.ReadAt(token[:], 0)
	if err != io.EOF {
		return false
	}
	if current := string(token[:n]); current != id && singleTargetID.MatchString(current) {
		return true
	}
	return locked && verifyNativeDetach(0)
}

var nativeTUNAddress = netip.MustParsePrefix("198.18.0.1/30")

func nativeRoutes() ([]route.Message, error) {
	rib, err := route.FetchRIB(unix.AF_UNSPEC, route.RIBTypeRoute, 0)
	if err != nil {
		return nil, err
	}
	return route.ParseRIB(route.RIBTypeRoute, rib)
}

// Read only. Use the ranges chosen by the linked version of sing-tun. macOS
// adds its own flags and host routes; they are not a transaction journal.
func nativePaths(rows []route.Message, own int) (int, string) {
	opts := tun.Options{AutoRoute: true, Inet4Address: []netip.Prefix{nativeTUNAddress}}
	ranges, err := opts.BuildAutoRouteRanges(false)
	if err != nil || len(ranges) == 0 {
		return 0, "preflight"
	}
	wanted := make(map[netip.Prefix]bool, len(ranges))
	for _, p := range ranges {
		wanted[p] = true
	}
	var exit int
	for _, msg := range rows {
		r, ok := msg.(*route.RouteMessage)
		if !ok || len(r.Addrs) <= unix.RTAX_NETMASK || r.Flags&unix.RTF_UP == 0 ||
			r.Flags&(unix.RTF_IFSCOPE|unix.RTF_REJECT|unix.RTF_BLACKHOLE) != 0 {
			continue
		}
		if dst, ok := r.Addrs[unix.RTAX_DST].(*route.Inet6Addr); ok {
			ip := netip.AddrFrom16(dst.IP)
			// Scoped link-local defaults are common even without IPv6 service.
			if ip.IsUnspecified() || (ip.IsGlobalUnicast() && !ip.IsPrivate()) {
				return 0, "ipv6Path"
			}
			continue
		}
		dst, ok := r.Addrs[unix.RTAX_DST].(*route.Inet4Addr)
		if !ok {
			continue
		}
		bits := 32
		if mask, ok := r.Addrs[unix.RTAX_NETMASK].(*route.Inet4Addr); ok {
			bits, _ = net.IPMask(mask.IP[:]).Size()
		}
		ip := netip.AddrFrom4(dst.IP)
		if ip.IsUnspecified() && bits == 0 {
			exit = r.Index
			continue
		}
		prefix := netip.PrefixFrom(ip, bits)
		if own == 0 && prefix.Overlaps(nativeTUNAddress) {
			return 0, "overlap"
		}
		if wanted[prefix] {
			if own == 0 || r.Index != own {
				return 0, "otherPath"
			}
			delete(wanted, prefix)
			continue
		}
		// A static interface route can win longest-prefix lookup even
		// without a gateway. Ignore local hosts, neighbors and clones.
		if r.Index != own && r.Flags&(unix.RTF_GATEWAY|unix.RTF_STATIC) != 0 &&
			r.Flags&(unix.RTF_WASCLONED|unix.RTF_LOCAL|unix.RTF_LLINFO) == 0 &&
			(ip.IsUnspecified() || (ip.IsGlobalUnicast() && !ip.IsPrivate())) {
			return 0, "otherPath"
		}
	}
	if own > 0 && len(wanted) != 0 {
		return 0, "missingRoute"
	}
	if _, err := physicalGateway(exit, rows); err != nil {
		return 0, "defaultExit"
	}
	return exit, ""
}

func nativeExit(own int) (*net.Interface, string) {
	rows, err := nativeRoutes()
	if err != nil {
		return nil, "tableRead"
	}
	index, failure := nativePaths(rows, own)
	if failure != "" {
		return nil, failure
	}
	if own == 0 && (!nativeDetached(rows, 0) || !nativeAddressFree()) {
		return nil, "overlap"
	}
	dev, err := net.InterfaceByIndex(index)
	if err != nil || dev.Flags&net.FlagUp == 0 || dev.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 ||
		strings.HasPrefix(dev.Name, "utun") {
		return nil, "defaultExit"
	}
	if fixed := dialer.DefaultInterface.Load(); fixed != "" && fixed != dev.Name {
		return nil, "guardExit"
	}
	if own > 0 {
		finder := dialer.DefaultInterfaceFinder.Load()
		if finder == nil || finder.FindInterfaceName(netip.IPv4Unspecified()) != dev.Name {
			return nil, "exitChanged"
		}
	}
	return dev, ""
}

func nativeAddressFree() bool {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return false
	}
	for _, addr := range addrs {
		if ip, ok := addr.(*net.IPNet); ok {
			if a, ok := netip.AddrFromSlice(ip.IP); ok && nativeTUNAddress.Contains(a.Unmap()) {
				return false
			}
		}
	}
	return true
}

// utun detach runs asynchronously. Never remove a route or interface by
// number, name or prefix. A failed New can have installed a subset of routes
// without returning a device index, so also check the reserved gateway.
func nativeDetached(rows []route.Message, own int) bool {
	for _, msg := range rows {
		r, ok := msg.(*route.RouteMessage)
		if !ok || len(r.Addrs) <= unix.RTAX_GATEWAY || r.Flags&unix.RTF_UP == 0 {
			continue
		}
		if own != 0 && r.Index == own {
			return false
		}
		for _, key := range []int{unix.RTAX_DST, unix.RTAX_GATEWAY} {
			if a, ok := r.Addrs[key].(*route.Inet4Addr); ok && nativeTUNAddress.Contains(netip.AddrFrom4(a.IP)) {
				return false
			}
		}
	}
	return true
}

func verifyNativeDetach(own int) bool {
	until := time.Now().Add(1500 * time.Millisecond)
	for {
		rows, err := nativeRoutes()
		if err == nil && nativeDetached(rows, own) && nativeAddressFree() {
			if own == 0 {
				return true
			}
			if devices, err := net.Interfaces(); err == nil &&
				!slices.ContainsFunc(devices, func(d net.Interface) bool { return d.Index == own }) {
				return true
			}
		}
		if !time.Now().Before(until) {
			return false
		}
		time.Sleep(50 * time.Millisecond)
	}
}
