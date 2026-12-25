package main

/*
#cgo wayline_debug CFLAGS: -DWAYLINE_DEBUG_TUN=1
#ifdef WAYLINE_DEBUG_TUN
#define HELPER_REQUIREMENT "identifier \"local.wayline.helper.dev\""
#define TUN_SOCKET_PREFIX "/private/var/run/local.wayline.tun."
#else
#define WAYLINE_DEBUG_TUN 0
#define HELPER_REQUIREMENT "identifier \"local.wayline.helper\""
#define TUN_SOCKET_PREFIX "/private/var/run/local.wayline.tun.release."
#endif
#cgo LDFLAGS: -framework Security -framework CoreFoundation -lbsm
#include <Security/Security.h>
#include <bsm/libbsm.h>
#include <fcntl.h>
#include <net/if.h>
#include <net/if_utun.h>
#include <sys/kern_control.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/sys_domain.h>
#include <unistd.h>
#include <uuid/uuid.h>

static CFDataRef signer(SecCodeRef code) {
    SecStaticCodeRef image = NULL;
    CFDictionaryRef info = NULL;
    CFDataRef result = NULL;
    if (!SecCodeCopyStaticCode(code, 0, &image) &&
        !SecCodeCopySigningInformation(image, kSecCSSigningInformation, &info)) {
        CFArrayRef chain = CFDictionaryGetValue(info, kSecCodeInfoCertificates);
        if (chain && CFArrayGetCount(chain))
            result = SecCertificateCopyData((SecCertificateRef)CFArrayGetValueAtIndex(chain, 0));
    }
    if (info) CFRelease(info);
    if (image) CFRelease(image);
    return result;
}

static int trusted_helper(int fd) {
    audit_token_t token;
    socklen_t size = sizeof(token);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) ||
        size != sizeof(token) || audit_token_to_euid(token) || audit_token_to_ruid(token)) return 0;
    CFDataRef data = CFDataCreate(NULL, (UInt8 *)&token, size);
    const void *key = kSecGuestAttributeAudit, *value = data;
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, &key, &value, 1, NULL, NULL);
    SecCodeRef peer = NULL, self = NULL;
    SecRequirementRef req = NULL;
    CFDataRef a = NULL, b = NULL;
    int ok = attrs && data && !SecCodeCopySelf(0, &self) &&
        !SecCodeCopyGuestWithAttributes(NULL, attrs, 0, &peer) &&
        !SecRequirementCreateWithString(CFSTR(HELPER_REQUIREMENT), 0, &req) &&
        !SecCodeCheckValidity(peer, 0, req) && (a = signer(self)) && (b = signer(peer)) && CFEqual(a, b);
    if (a) CFRelease(a);
    if (b) CFRelease(b);
    if (req) CFRelease(req);
    if (peer) CFRelease(peer);
    if (self) CFRelease(self);
    if (attrs) CFRelease(attrs);
    if (data) CFRelease(data);
    return ok;
}

// Native same-boot journal shared with CWaylineTUN. Only a read-only root
// lease from the authenticated socket may identify the following device.
static int active_lease(int lease, uint8_t version, const char *id, int fd, char *name) {
    struct { uint8_t revoked, version; uuid_t session; uint32_t index; char name[IFNAMSIZ]; } record;
    struct stat st;
    uuid_t expected;
    if (uuid_parse(id, expected) || uuid_is_null(expected) ||
        fstat(lease, &st) || st.st_uid || !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
        (st.st_mode & 07777) != 0600 || st.st_size != sizeof(record) ||
        (fcntl(lease, F_GETFL) & O_ACCMODE) != O_RDONLY ||
        pread(lease, &record, sizeof(record), 0) != sizeof(record) ||
        record.revoked || record.version != version || uuid_compare(record.session, expected)) return 0;
    if (fd < 0) return 1;
    socklen_t size = IFNAMSIZ;
    return !getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, name, &size) &&
        size && size <= IFNAMSIZ && memchr(name, 0, IFNAMSIZ) && !memcmp(name, record.name, IFNAMSIZ) &&
        record.index && if_nametoindex(name) == record.index;
}
*/
import "C"

import (
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"regexp"
	"strings"
	"time"
	"unsafe"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/config"
	lc "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	tun "github.com/metacubex/sing-tun"
	"golang.org/x/sys/unix"
)

const debugTUN = C.WAYLINE_DEBUG_TUN != 0

var singleTargetID = regexp.MustCompile("^[0-9A-F]{8}-[0-9A-F]{4}-4[0-9A-F]{3}-[89AB][0-9A-F]{3}-[0-9A-F]{12}$")

func receiveFD(conn *net.UnixConn) (int, error) {
	var tag [1]byte
	control := make([]byte, unix.CmsgSpace(4))
	n, size, flags, _, err := conn.ReadMsgUnix(tag[:], control)
	if err != nil {
		return -1, err
	}
	messages, err := unix.ParseSocketControlMessage(control[:size])
	if err != nil || len(messages) != 1 {
		return -1, net.ErrClosed
	}
	rights, err := unix.ParseUnixRights(&messages[0])
	if err != nil || len(rights) != 1 || n != 1 || tag[0] != 'F' || flags&unix.MSG_CTRUNC != 0 || rights[0] <= 2 {
		for _, fd := range rights {
			unix.Close(fd)
		}
		return -1, net.ErrClosed
	}
	unix.CloseOnExec(rights[0])
	return rights[0], nil
}

func exchange(conn *net.UnixConn, send byte) byte {
	var ack [1]byte
	if _, err := conn.Write([]byte{send}); err != nil {
		return 0
	}
	if _, err := io.ReadFull(conn, ack[:]); err != nil {
		return 0
	}
	return ack[0]
}

// Legacy replies remain single bytes. An extended diagnostic can never authorize
// activation, even if truncated or carrying a success byte in either field.
func readRouteFailure(r io.Reader, reply byte) string {
	if reply != '!' && reply != '?' {
		return routeFailure(reply)
	}
	// Version 6 appends the write ordinal and uses 8 table points,
	// 8 lookup points and one byte-wide installed-set comparison.
	var frame [15]byte
	size, maxPoint := 14, byte(5)
	if reply == '?' {
		size, maxPoint = 15, 17
	}
	if _, err := io.ReadFull(r, frame[:size]); err != nil || frame[0] < 'a' || frame[0] > 'n' {
		return "routeReply"
	}
	stage := routeFailure(frame[0])
	if frame[2] > maxPoint || frame[3] > 31 || frame[14] > 8 {
		return stage
	}
	reason := routeFailure(frame[1])
	if frame[1] == 0 && frame[14] != 0 {
		reason = ""
	} else if reason == "" || reason == "routeReply" || frame[1] >= 'a' {
		return stage
	}
	message := fmt.Sprintf("%s|%s|%d|%d|%d|%d|%d|%d", stage, reason, frame[2], frame[3],
		frame[4], frame[5], binary.BigEndian.Uint32(frame[6:10]), binary.BigEndian.Uint32(frame[10:14]))
	if reply == '?' {
		message += fmt.Sprintf("|%d", frame[14])
	}
	return message
}

// The Helper only acknowledges a fully verified transaction with 'R'.
// Unknown or missing replies fail closed, including older Helpers.
func routeFailure(reply byte) string {
	switch reply {
	case '0':
		return "rowMismatch"
	case '1':
		return "rowDuplicate"
	case '2':
		return "upperLookup"
	case '3':
		return "linkProfile"
	case '4':
		return "linkRead"
	case '5':
		return "linkType"
	case '6':
		return "linkNotUp"
	case '7':
		return "linkWrite"
	case 'R':
		return ""
	case 'a':
		return "address"
	case 'b':
		return "journal"
	case 'c':
		return "owner"
	case 'd':
		return "baseline"
	case 'e':
		return "lower"
	case 'f':
		return "beforeFirst"
	case 'A':
		return "addressRead"
	case 'B':
		return "exitAddress"
	case 'C':
		return "tableRead"
	case 'D':
		return "tableRead6"
	case 'E':
		return "topology"
	case 'F':
		return "defaultExit"
	case 'G':
		return "overlap"
	case 'H':
		return "ipv6Path"
	case 'I':
		return "otherPath"
	case 'J':
		return "unknownPath"
	case 'K':
		return "extraRoute"
	case 'L':
		return "missingRoute"
	case 'M':
		return "duplicateRoute"
	case 'N':
		return "earlyRoute"
	case 'O':
		return "lookup"
	case 'P':
		return "lowerPath"
	case 'Q':
		return "upperPath"
	case 'S':
		return "loopPath"
	case 'T':
		return "gatewayPath"
	case 'U':
		return "ownership"
	case 'V':
		return "interfaceRecord"
	case 'W':
		return "intent"
	case 'X':
		return "leaseCheck"
	case 'Y':
		return "linkDown"
	case 'Z':
		return "connected"
	case 'g':
		return "addFirst"
	case 'h':
		return "checkFirst"
	case 'i':
		return "beforeSecond"
	case 'j':
		return "addSecond"
	case 'k':
		return "checkSecond"
	case 'l':
		return "beforeRaise"
	case 'm':
		return "raise"
	case 'n':
		return "checkRoutes"
	default:
		return "routeReply"
	}
}

type singleTarget struct {
	exit    *net.Interface
	guard   *tunExitGuard
	channel *net.UnixConn
	lease   int
	stack   *sing_tun.Listener
	health  *tunHealth
	lost    chan struct{}
}

func (t *singleTarget) close() {
	// Keep binding guarded until the stack has released its device.
	if t.guard != nil {
		t.guard.retired.Store(true)
	}
	t.channel.Close()
	if t.lost != nil {
		<-t.lost
	}
	if t.health != nil {
		t.health.socket.Close()
	}
	if t.stack != nil {
		t.stack.Close()
	}
	if t.guard != nil {
		dialer.DefaultInterfaceFinder.CompareAndSwap(t.guard, nil)
	}
	if t.lease >= 0 {
		unix.Close(t.lease)
	}
}

func (rt *localRuntime) attach(id string) (*singleTarget, string) {
	if !singleTargetID.MatchString(id) || os.Geteuid() == 0 || os.Geteuid() != os.Getuid() {
		return nil, "identity"
	}
	conn, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: C.TUN_SOCKET_PREFIX + id, Net: "unix"})
	if err != nil {
		return nil, "helperConnect"
	}
	t := &singleTarget{channel: conn, lease: -1}
	defer func() {
		if t.lost == nil {
			t.close()
		}
	}()
	raw, err := conn.SyscallConn()
	trusted := false
	if err != nil || raw.Control(func(fd uintptr) { trusted = C.trusted_helper(C.int(fd)) != 0 }) != nil || !trusted {
		return nil, "helperTrust"
	}
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	if len(os.Args) != 2 {
		return nil, "protocol"
	}
	protocol, journal := tunProtocol(os.Args[1])
	if protocol == "" {
		return nil, "protocol"
	}
	version := C.uint8_t(journal)
	if _, err = io.WriteString(conn, protocol+id); err != nil {
		return nil, "handshake"
	}
	var original uint32
	if binary.Read(conn, binary.BigEndian, &original) != nil || original == 0 || version == 0 {
		return nil, "preflight"
	}
	session := C.CString(id)
	defer C.free(unsafe.Pointer(session))
	t.lease, err = receiveFD(conn)
	active := func() bool { return C.active_lease(C.int(t.lease), version, session, -1, nil) != 0 }
	if err != nil || !active() {
		return nil, "lease"
	}
	if _, err = conn.Write([]byte{'L'}); err != nil {
		return nil, "lease"
	}
	fd, err := receiveFD(conn)
	if err != nil {
		return nil, "device"
	}
	var name [C.IFNAMSIZ]C.char
	if C.active_lease(C.int(t.lease), version, session, C.int(fd), &name[0]) == 0 || exchange(conn, 'T') != 'C' {
		unix.Close(fd)
		return nil, "deviceCheck"
	}
	defaults := config.DefaultRawConfig().Tun
	opts := lc.Tun{Enable: true, AutoDetectInterface: true, FileDescriptor: fd, Stack: defaults.Stack, DNSMode: tun.DNSModeDisabled,
		RecvMsgX: defaults.RecvMsgX, SendMsgX: defaults.SendMsgX, ProcessorsPerChannel: defaults.ProcessorsPerChannel,
		MTU: 1500, Inet4Address: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")}}
	if protocol == "WLTA" {
		// sing-tun relays TCP and UDP queries that actually enter this
		// interface. Never publish or replace a macOS system resolver.
		opts.DNSHijack = []string{"any:53"}
	}
	inbound := rt.Tunnel
	if version >= 3 {
		var failure tunIssue
		t.health, failure = openHealth(inbound, C.GoString(&name[0]))
		if failure != "" {
			unix.Close(fd)
			return nil, string(failure)
		}
		inbound = t.health
	}
	// sing-tun takes ownership when it constructs the device.
	t.stack, err = sing_tun.New(opts, inbound)
	if err != nil {
		// Initialization may fail before sing-tun takes ownership. Never
		// close a recycled descriptor after the library has already closed it.
		if C.active_lease(C.int(t.lease), version, session, C.int(fd), &name[0]) != 0 {
			unix.Close(fd)
		}
		return nil, "stack"
	}
	if t.stack.Config().FileDescriptor != fd ||
		!strings.HasPrefix(t.stack.Address(), fmt.Sprintf("%s(fd=%d)(", C.GoString(&name[0]), fd)) ||
		C.active_lease(C.int(t.lease), version, session, C.int(fd), &name[0]) == 0 {
		return nil, "stackCheck"
	}
	exit, err := net.InterfaceByIndex(int(original))
	if err != nil || !validTUNExit(exit, C.GoString(&name[0])) {
		return nil, "exit"
	}
	t.guard = guardTUNExit(exit)
	if t.guard == nil || !t.guard.current() {
		return nil, "guardExit"
	}
	if reason := readRouteFailure(conn, exchange(conn, 'M')); reason != "" {
		return nil, reason
	}
	if !active() {
		return nil, "leaseLost"
	}
	if reason := rt.verifyTUNExit(exit, debugTUN && protocol == "WLT9"); reason != "" {
		return nil, reason
	}
	if t.health != nil {
		if failure := t.health.check(); failure != "" {
			return nil, string(failure)
		}
	}
	if !t.guard.current() {
		return nil, "exitChanged"
	}
	if !active() {
		return nil, "leaseLost"
	}
	t.exit = exit
	t.lost = make(chan struct{})
	go func() {
		defer close(t.lost)
		key := C.CString(id)
		defer C.free(unsafe.Pointer(key))
		var b [1]byte
		defer t.guard.retired.Store(true)
		var nextBeat time.Time
		for C.active_lease(C.int(t.lease), version, key, -1, nil) != 0 && t.guard.current() {
			if now := time.Now(); !now.Before(nextBeat) {
				if t.health != nil && t.health.check() != "" {
					return
				}
				if conn.SetWriteDeadline(now.Add(time.Second)) != nil {
					return
				}
				if _, err := conn.Write([]byte{'H'}); err != nil {
					return
				}
				nextBeat = now.Add(500 * time.Millisecond)
			}
			conn.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
			if _, err := conn.Read(b[:]); !os.IsTimeout(err) {
				return
			}
		}
	}()
	return t, ""
}
