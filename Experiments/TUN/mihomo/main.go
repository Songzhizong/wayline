// Standalone, unprivileged receiver. No controller, config file or proxy ports.
package main

/*
#cgo LDFLAGS: -framework CoreFoundation -framework Security -lbsm
#include <stdlib.h>
#include "recovery.h"
void receive_session(const char *session);
*/
import "C"

import (
	"errors"
	"fmt"
	"net/netip"
	"os"
	"strings"
	"unsafe"

	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	lc "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	tun "github.com/metacubex/sing-tun"
	"golang.org/x/sys/unix"
)

var listener *sing_tun.Listener

func options(fd int, addressed bool) lc.Tun {
	defaults := config.DefaultRawConfig().Tun
	opts := lc.Tun{
		Enable: true, FileDescriptor: fd, Stack: defaults.Stack,
		DNSMode: tun.DNSModeDisabled, RecvMsgX: defaults.RecvMsgX,
		SendMsgX: defaults.SendMsgX, ProcessorsPerChannel: defaults.ProcessorsPerChannel,
	}
	if addressed {
		opts.MTU = C.LAB_MTU
		opts.Inet4Address = []netip.Prefix{netip.MustParsePrefix(C.LAB_IP + "/30")}
	}
	return opts
}

//export startStack
func startStack(fd C.int, name *C.char, addressed C.int) C.int {
	if fd <= 2 || os.Geteuid() == 0 || listener != nil {
		return 0
	}
	opts := options(int(fd), addressed != 0)
	if opts.Stack != constant.TunMips || !opts.RecvMsgX {
		return 0
	}
	instance, err := sing_tun.New(opts, tunnel.Tunnel)
	if err != nil {
		code := "init"
		switch {
		case errors.Is(err, unix.EPERM), errors.Is(err, unix.EACCES):
			code = "permission"
		case errors.Is(err, unix.EINVAL):
			code = "invalid"
		case errors.Is(err, unix.ENOPROTOOPT):
			code = "socket-option"
		}
		fmt.Fprintln(os.Stderr, "stack failure", code)
		return 0
	}
	// Device was deliberately left empty. Only the fd lookup can supply the name.
	if instance.Config().FileDescriptor != int(fd) ||
		!strings.HasPrefix(instance.Address(), fmt.Sprintf("%s(fd=%d)(", C.GoString(name), fd)) {
		instance.Close()
		return 0
	}
	listener = instance
	return 1
}

//export stopStack
func stopStack() C.int {
	if listener == nil || listener.Close() != nil {
		return 0
	}
	listener = nil
	return 1
}

func main() {
	if (len(os.Args) != 2 && len(os.Args) != 4) || os.Geteuid() == 0 {
		os.Exit(64)
	}
	log.SetLevel(log.SILENT)
	if len(os.Args) == 4 {
		enableTraffic(os.Args[2], os.Args[3])
	}
	session := C.CString(os.Args[1])
	defer C.free(unsafe.Pointer(session))
	C.receive_session(session)
}
