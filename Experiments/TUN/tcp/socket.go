// Test overlay for package net, never part of a shipped core.
package net

import "syscall"

// WaylineTCPStop is returned only after inspecting the actual dial socket.
// No IP stream other than loopback may reach the system connect call.
type WaylineTCPStop struct {
	Port, Index int
}

func (*WaylineTCPStop) Error() string { return "TCP inspection complete" }

// The fixture also observes the asynchronous connection of the selected node.
var WaylineRecordTCP func(port, index int)

func waylineConnect(fd int, peer syscall.Sockaddr) error {
	switch addr := peer.(type) {
	case *syscall.SockaddrUnix:
		return connectFunc(fd, peer)
	case *syscall.SockaddrInet4:
		if addr.Addr == [4]byte{127, 0, 0, 1} && addr.Port == 0 {
			return &WaylineTCPStop{}
		}
		if addr.Addr[0] == 127 {
			return connectFunc(fd, peer)
		}
		kind, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_TYPE)
		if err != nil || addr.Addr != [4]byte{192, 0, 2, 12} {
			return syscall.EPERM
		}
		if kind == syscall.SOCK_DGRAM && addr.Port == 1053 {
			// Existing no-write UDP route probes.
			return connectFunc(fd, peer)
		}
		if kind == syscall.SOCK_STREAM {
			index, err := syscall.GetsockoptInt(fd, syscall.IPPROTO_IP, syscall.IP_BOUND_IF)
			if err != nil {
				return err
			}
			if WaylineRecordTCP != nil {
				WaylineRecordTCP(addr.Port, index)
			}
			return &WaylineTCPStop{Port: addr.Port, Index: index}
		}
	case *syscall.SockaddrInet6:
		if IP(addr.Addr[:]).IsLoopback() {
			return connectFunc(fd, peer)
		}
	}
	return syscall.EPERM
}
