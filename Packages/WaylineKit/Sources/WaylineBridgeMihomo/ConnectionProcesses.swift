import Darwin
import Foundation
import Synchronization
import WaylineDomain

/// Shared only by the lazy observations of one poll. RuntimeSession resolves new IDs once.
final class ConnectionProcesses: Sendable {
    struct Peer: Hashable, Sendable {
        let source, listener: UInt16
        let udp: Bool
    }

    struct Owner: Equatable, Sendable {
        let pid: Int
        let path: String
        let started: Date
    }

    typealias Owners = [Peer: [Owner]]
    private let listeners: Set<UInt16>
    private let lookup: @Sendable (Set<UInt16>) -> Owners
    private let snapshot = Mutex<Owners?>(nil)
    private typealias App = (name: String, id: String?, path: String)
    private let applications = Mutex<[String: App]>([:])

    init(listeners: ProxySettings,
         lookup: @escaping @Sendable (Set<UInt16>) -> Owners = ConnectionProcesses.localOwners) {
        self.listeners = Set([listeners.httpPort, listeners.socksPort, listeners.mixedPort]
            .filter(\.enabled).compactMap { UInt16(exactly: $0.port) })
        self.lookup = lookup
    }

    func resolve(_ meta: MihomoController.Metadata, started: Date?,
                 mode: KernelSettings.ProcessMode) -> Connection.Process {
        if meta.type == "Inner" { return .init(isCore: true) }
        guard mode != .off else { return .init(evidence: .disabled) }
        let reported = meta.processPath.isEmpty ? nil : meta.processPath
        let name = meta.process.isEmpty ? nil : meta.process
        if mode == .strict, reported == nil, name == nil { return .init(evidence: .onDemand) }

        let owner = owner(meta, started: started)
        let path = reported ?? owner?.path
        let process = name ?? path.map { URL(fileURLWithPath: $0).lastPathComponent }
        let app = path.flatMap { path -> App? in
            guard path.hasPrefix("/"), path.lowercased().contains(".app/") else { return nil }
            return applications.withLock { cache in
                if let cached = cache[path] { return cached }
                let app = Self.application(path)
                cache[path] = app
                return app
            }
        }
        let evidence: Connection.Process.Evidence
        if owner != nil { evidence = reported == nil ? .socket : .verified }
        else { evidence = process == nil ? .missing : .kernel }
        return .init(app: app?.name, bundleID: app?.id, bundle: app?.path, name: process,
                     path: path, pid: owner?.pid, evidence: evidence)
    }

    private func owner(_ meta: MihomoController.Metadata, started: Date?) -> Owner? {
        guard let started, meta.sourceIP == "127.0.0.1",
              let port = UInt16(meta.sourcePort), port != 0,
              let listener = UInt16(meta.inboundPort), listeners.contains(listener),
              ["tcp", "udp"].contains(meta.network.lowercased()) else { return nil }
        let peer = Peer(source: port, listener: listener, udp: meta.network.lowercased() == "udp")
        let matches = snapshot.withLock { value in
            if value == nil { value = lookup(listeners) }
            return value?[peer] ?? []
        }
        guard matches.count == 1, let owner = matches.first, owner.started <= started,
              meta.processPath.isEmpty || meta.processPath == owner.path,
              meta.process.isEmpty || meta.process == URL(fileURLWithPath: owner.path).lastPathComponent
        else { return nil }
        return owner
    }

    // Start at the outer app so nested Chromium and Electron helpers share its identity.
    private static func application(_ path: String) -> App? {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let parts = url.pathComponents
        for index in parts.indices.dropLast() where parts[index].lowercased().hasSuffix(".app")
            && parts[index + 1] == "Contents" {
            let parent = URL(fileURLWithPath: NSString.path(withComponents: Array(parts[...index])), isDirectory: true)
            guard let bundle = Bundle(url: parent), let executable = bundle.executableURL,
                  FileManager.default.isExecutableFile(atPath: executable.path) else { continue }
            let name = ["CFBundleDisplayName", "CFBundleName"].lazy.compactMap {
                bundle.object(forInfoDictionaryKey: $0) as? String
            }.first { !$0.isEmpty }
            return (name ?? parent.deletingPathExtension().lastPathComponent, bundle.bundleIdentifier, parent.path)
        }
        return nil
    }

    /// Inspect current-user sockets once, off the UI thread. Only connected loopback pairs
    /// ending at our listeners qualify. Never infer a PID from a port or executable name alone.
    private static func localOwners(_ listeners: Set<UInt16>) -> Owners {
        let uid = getuid()
        let size = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard size > 0 else { return [:] }
        var pids = [pid_t](repeating: 0, count: Int(size) / MemoryLayout<pid_t>.stride + 64)
        let length = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), uid, $0.baseAddress, Int32($0.count))
        }
        guard length > 0 else { return [:] }
        var owners = Owners()
        for pid in pids.prefix(Int(length) / MemoryLayout<pid_t>.stride) where pid > 1 {
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0, size < 16_777_216 else { continue }
            let stride = MemoryLayout<proc_fdinfo>.stride
            var files = [proc_fdinfo](repeating: .init(), count: Int(size) / stride + 32)
            let read = files.withUnsafeMutableBytes {
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
            }
            guard read > 0 else { continue }
            var peers = Set<Peer>()
            for file in files.prefix(Int(read) / stride) where file.proc_fdtype == PROX_FDTYPE_SOCKET {
                var socket = socket_fdinfo()
                let bytes = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &socket, bytes) == bytes,
                      let peer = peer(socket.psi), listeners.contains(peer.listener) else { continue }
                peers.insert(peer)
            }
            guard !peers.isEmpty else { continue }
            var process = proc_bsdinfo()
            let count = Int32(MemoryLayout<proc_bsdinfo>.stride)
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &process, count) == count, process.pbi_uid == uid,
                  proc_pidpath(pid, &path, 4096) > 0 else { continue }
            let start = Double(process.pbi_start_tvsec) + Double(process.pbi_start_tvusec) / 1_000_000
            let owner = Owner(pid: Int(pid), path: path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) },
                              started: Date(timeIntervalSince1970: start))
            for peer in peers { owners[peer, default: []].append(owner) }
        }
        return owners
    }

    private static func peer(_ socket: socket_info) -> Peer? {
        let info: in_sockinfo
        if socket.soi_kind == SOCKINFO_TCP, socket.soi_proto.pri_tcp.tcpsi_state == TSI_S_ESTABLISHED {
            info = socket.soi_proto.pri_tcp.tcpsi_ini
        } else if socket.soi_kind == SOCKINFO_IN, socket.soi_protocol == IPPROTO_UDP {
            info = socket.soi_proto.pri_in
        } else { return nil }
        guard info.insi_vflag & UInt8(INI_IPV4) != 0,
              info.insi_laddr.ina_46.i46a_addr4.s_addr == INADDR_LOOPBACK.bigEndian,
              info.insi_faddr.ina_46.i46a_addr4.s_addr == INADDR_LOOPBACK.bigEndian else { return nil }
        return Peer(source: UInt16(truncatingIfNeeded: info.insi_lport).bigEndian,
                    listener: UInt16(truncatingIfNeeded: info.insi_fport).bigEndian,
                    udp: socket.soi_protocol == IPPROTO_UDP)
    }
}
