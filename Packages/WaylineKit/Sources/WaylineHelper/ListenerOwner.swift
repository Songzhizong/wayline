import Darwin
import Foundation
import Security
import WaylineProxyService

struct ListenerOwner {
    let uid: uid_t
    private let requirement: SecRequirement

    init(uid: uid_t) throws {
        self.uid = uid
        var rule: SecRequirement?
        let expression = try HelperIdentity.requirement(client: false, core: true)
        guard SecRequirementCreateWithString(expression as CFString, [], &rule) == errSecSuccess,
              let rule else { throw HelperFailure.identity }
        requirement = rule
    }

    func owns(_ plan: ProxyPlan) -> Bool {
        let ports = Set([plan.http, plan.https, plan.socks].compactMap { $0 })
        let size = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard size > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(size) / MemoryLayout<pid_t>.stride + 64)
        let length = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), uid, $0.baseAddress, Int32($0.count))
        }
        guard length > 0 else { return false }
        for pid in pids where pid > 1 {
            var name = [CChar](repeating: 0, count: 64)
            guard proc_name(pid, &name, 64) > 0, name.withUnsafeBufferPointer({
                String(cString: $0.baseAddress!) == "WaylineCore"
            }) else { continue }
            var guest: SecCode?
            let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)]
            guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
                  let guest, SecCodeCheckValidity(guest, [], requirement) == errSecSuccess,
                  contains(ports, pid: pid),
                  SecCodeCheckValidity(guest, [], requirement) == errSecSuccess else { continue }
            return true
        }
        return false
    }

    func ownsDNS(_ pid: pid_t, port: Int) -> Bool {
        var guest: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)]
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
              let guest, SecCodeCheckValidity(guest, [], requirement) == errSecSuccess,
              contains([port], pid: pid, udp: true) else { return false }
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
    }

    private func contains(_ ports: Set<Int>, pid: pid_t, udp: Bool = false) -> Bool {
        var process = proc_bsdinfo()
        let count = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &process, count) == count,
              process.pbi_uid == uid, process.pbi_ruid == uid else { return false }
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0, size < 16_777_216 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var files = [proc_fdinfo](repeating: .init(), count: Int(size) / stride + 64)
        let length = files.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard length > 0 else { return false }
        var remaining = ports
        var datagram = !udp
        for file in files.prefix(Int(length) / stride) where file.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let bytes = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &socket, bytes) == bytes,
                  socket.psi.soi_family == AF_INET else { continue }
            if udp && socket.psi.soi_kind == SOCKINFO_IN && socket.psi.soi_protocol == IPPROTO_UDP {
                let info = socket.psi.soi_proto.pri_in
                if info.insi_laddr.ina_46.i46a_addr4.s_addr == INADDR_LOOPBACK.bigEndian,
                   ports.contains(Int(UInt16(truncatingIfNeeded: info.insi_lport).bigEndian)) {
                    datagram = true
                    if remaining.isEmpty { return true }
                }
            }
            guard socket.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = socket.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN,
                  tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr == INADDR_LOOPBACK.bigEndian else { continue }
            remaining.remove(Int(UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport).bigEndian))
            if datagram && remaining.isEmpty { return true }
        }
        return false
    }
}
