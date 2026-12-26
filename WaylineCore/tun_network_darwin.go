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
	"golang.org/x/net/route"
	"golang.org/x/sys/unix"
)

// A changed unscoped IPv4 gateway is a new network even if macOS reuses
// the same device. The controlled /32 never changes that default.
func defaultGateway(index int) (netip.Addr, error) {
	rib, err := route.FetchRIB(unix.AF_INET, route.RIBTypeRoute, 0)
	if err != nil {
		return netip.Addr{}, err
	}
	messages, err := route.ParseRIB(route.RIBTypeRoute, rib)
	if err != nil {
		return netip.Addr{}, err
	}
	return physicalGateway(index, messages)
}

// More-specific capture routes must never become the original exit.
// Require the original unscoped default to remain unique and usable.
func physicalGateway(index int, messages []route.Message) (netip.Addr, error) {
	if index <= 0 {
		return netip.Addr{}, unavailable
	}
	var result netip.Addr
	for _, msg := range messages {
		r, ok := msg.(*route.RouteMessage)
		if !ok || len(r.Addrs) <= unix.RTAX_NETMASK || r.Flags&unix.RTF_IFSCOPE != 0 {
			continue
		}
		dst, ok := r.Addrs[unix.RTAX_DST].(*route.Inet4Addr)
		mask, hasMask := r.Addrs[unix.RTAX_NETMASK].(*route.Inet4Addr)
		if !ok || !hasMask || dst.IP != [4]byte{} || mask.IP != [4]byte{} {
			continue
		}
		gw, ok := r.Addrs[unix.RTAX_GATEWAY].(*route.Inet4Addr)
		if !ok || result.IsValid() || r.Index != index || r.Flags&(unix.RTF_UP|unix.RTF_GATEWAY) != unix.RTF_UP|unix.RTF_GATEWAY ||
			r.Flags&(unix.RTF_REJECT|unix.RTF_BLACKHOLE) != 0 {
			return netip.Addr{}, unavailable
		}
		result = netip.AddrFrom4(gw.IP)
	}
	if !result.IsGlobalUnicast() {
		return netip.Addr{}, unavailable
	}
	return result, nil
}

// Fixed-route FD experiments only. Daily DNS uses the native Core grant.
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
// native utun FD is private to that process. Its death closes the FD. The
// exclusive lock distinguishes a still-live owner from a later session.
func verifyNativeSession(id string) bool {
	if !singleTargetID.MatchString(id) {
		return false
	}
	f, err := nativeLockFile(unix.O_RDONLY)
	if err != nil {
		return os.IsNotExist(err)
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
	return locked
}

var nativeTUNAddress = netip.MustParsePrefix("198.18.0.1/30")

// Only the device returned by this listener belongs to this mount.
func verifyNativeDetach(own net.Interface) bool {
	if own.Index == 0 {
		return true
	}
	until := time.Now().Add(1500 * time.Millisecond)
	for {
		if devices, err := net.Interfaces(); err == nil &&
			!slices.ContainsFunc(devices, func(d net.Interface) bool { return d.Index == own.Index && d.Name == own.Name }) {
			return true
		}
		if !time.Now().Before(until) {
			return false
		}
		time.Sleep(50 * time.Millisecond)
	}
}
