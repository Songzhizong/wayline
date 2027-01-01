import Darwin
import Foundation
import Security
import WaylineProxyService
import os

struct ListenerOwner {
    let uid: uid_t
    private let requirement: SecRequirement
    // Proxy renewal can happen inside admission or on an independent timer.
    // Never take the supervisor's lock while holding the proxy lease lock.
    private let managed = OSAllocatedUnfairLock<Process?>(initialState: nil)

    init(uid: uid_t) throws {
        self.uid = uid
        var rule: SecRequirement?
        let expression = try HelperIdentity.requirement(client: false, core: true)
        guard SecRequirementCreateWithString(expression as CFString, [], &rule) == errSecSuccess,
              let rule else { throw HelperFailure.identity }
        requirement = rule
    }

    func register(_ child: Process?) {
        managed.withLock { $0 = child }
    }

    func owns(_ plan: ProxyPlan) -> Bool {
        let ports = Set([plan.http, plan.https, plan.socks].compactMap { $0 })
        if let child = managed.withLock({ $0 }) {
            return child.isRunning && verified(ports, pid: child.processIdentifier, supervised: true)
                && child.isRunning && managed.withLock { $0 === child }
        }
        return cores(UInt32(PROC_UID_ONLY), uid).contains { verified(ports, pid: $0) }
    }

    func ownsDNS(_ pid: pid_t, port: Int) -> Bool {
        verified([port], pid: pid, udp: true)
    }

    private func cores(_ selector: UInt32, _ user: uid_t) -> [pid_t] {
        let size = proc_listpids(selector, user, nil, 0)
        guard size > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(size) / MemoryLayout<pid_t>.stride + 64)
        let length = pids.withUnsafeMutableBytes {
            proc_listpids(selector, user, $0.baseAddress, Int32($0.count))
        }
        guard length > 0 else { return [] }
        return pids.filter { pid in
            guard pid > 1 else { return false }
            var name = [CChar](repeating: 0, count: 64)
            return proc_name(pid, &name, 64) > 0 && name.withUnsafeBufferPointer {
                String(cString: $0.baseAddress!) == "WaylineCore"
            }
        }
    }

    // Another edition's live proxy would have its own outbound connections
    // captured. An idle GUI, a DNS server, and isolated probes are harmless.
    func otherProxyRunning() -> Bool {
        let own = managed.withLock { $0?.processIdentifier }
        return cores(UInt32(PROC_ALL_PIDS), 0).contains { pid in
            guard pid != own else { return false }
            var controller = false, listener = false
            return sockets(pid) { socket in
                if socket.soi_kind == SOCKINFO_UN {
                    let path = withUnsafeBytes(of: socket.soi_proto.pri_un.unsi_addr.ua_sun.sun_path) {
                        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
                    }
                    if path == "core.sock" || path.hasSuffix("/core.sock") { controller = true }
                } else if socket.soi_kind == SOCKINFO_TCP, socket.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN {
                    listener = true
                }
                return controller && listener
            }
        }
    }

    private func verified(_ ports: Set<Int>, pid: pid_t, supervised: Bool = false, udp: Bool = false) -> Bool {
        var guest: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)]
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
              let guest, SecCodeCheckValidity(guest, [], requirement) == errSecSuccess else { return false }
        var process = proc_bsdinfo()
        let owner = supervised ? 0 : uid
        let count = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &process, count) == count,
              process.pbi_uid == owner, process.pbi_ruid == owner,
              !supervised || process.pbi_ppid == getpid() else { return false }
        var remaining = ports
        var datagram = !udp
        let found = sockets(pid) { socket in
            if udp && socket.soi_family == AF_INET && socket.soi_kind == SOCKINFO_IN && socket.soi_protocol == IPPROTO_UDP {
                let info = socket.soi_proto.pri_in
                if info.insi_laddr.ina_46.i46a_addr4.s_addr == INADDR_LOOPBACK.bigEndian,
                   ports.contains(Int(UInt16(truncatingIfNeeded: info.insi_lport).bigEndian)) {
                    datagram = true
                }
            }
            if socket.soi_kind == SOCKINFO_TCP {
                let tcp = socket.soi_proto.pri_tcp
                guard tcp.tcpsi_state == TSI_S_LISTEN else { return false }
                let info = tcp.tcpsi_ini
                let address = info.insi_laddr.ina_46.i46a_addr4.s_addr
                if socket.soi_family == AF_INET {
                    guard address == INADDR_LOOPBACK.bigEndian || (!udp && address == INADDR_ANY) else { return false }
                } else {
                    // Go's wildcard TCP listener is normally dual-stack on macOS.
                    // Only accept it when it also serves the IPv4 loopback endpoint.
                    guard !udp, socket.soi_family == AF_INET6, info.insi_vflag & UInt8(INI_IPV4) != 0,
                          withUnsafeBytes(of: info.insi_laddr.ina_6, { $0.allSatisfy { $0 == 0 } }) else { return false }
                }
                remaining.remove(Int(UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport).bigEndian))
            }
            return datagram && remaining.isEmpty
        }
        return found && SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
    }

    private func sockets(_ pid: pid_t, matches: (socket_info) -> Bool) -> Bool {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0, size < 16_777_216 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var files = [proc_fdinfo](repeating: .init(), count: Int(size) / stride + 64)
        let length = files.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard length > 0 else { return false }
        for file in files.prefix(Int(length) / stride) where file.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let bytes = Int32(MemoryLayout<socket_fdinfo>.size)
            if proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &socket, bytes) == bytes,
               matches(socket.psi) { return true }
        }
        return false
    }
}
