import WaylineRuntimeAPI
import Darwin
import Foundation
import os
import WaylineDomain

public struct DNSRoutes: Sendable, Equatable {
    public let names: [String:String]
    let version: String?
}

public enum DNSChannel {
    private struct State: Sendable {
        var owner: UUID?
        var names = [String:String]()
        var version: String?
        var waiter: AsyncStream<Void>.Continuation?
    }
    private static let current = OSAllocatedUnfairLock(initialState: State())

    static func publish(_ names: [String:String], version: String?, owner: UUID) {
        guard let version, !version.isEmpty else { return }
        current.withLock { state in
            if state.version != version || state.names != names { state.waiter?.finish() }
            state.owner = owner
            state.version = version
            state.names = names
        }
    }

    static func withdraw(owner: UUID) {
        current.withLock { state in
            guard state.owner == owner else { return }
            state.waiter?.finish()
            state = State()
        }
    }

    public static func snapshot() -> DNSRoutes {
        current.withLock { DNSRoutes(names: $0.names, version: $0.version) }
    }

    // One long-lived resolver owns the lease. Wake its normal two-second
    // polling loop early when a verified runtime is replaced or withdrawn.
    @MainActor public static func wake() {
        current.withLock { $0.waiter?.finish() }
    }

    @MainActor public static func wait(after routes: DNSRoutes) async {
        let (stream, wake) = AsyncStream<Void>.makeStream()
        current.withLock { state in
            if state.version != routes.version || state.names != routes.names { wake.finish() }
            else { state.waiter = wake }
        }
        let timer = Task {
            try await Task.sleep(for: .seconds(2))
            wake.finish()
        }
        defer { timer.cancel() }
        for await _ in stream {}
    }
}

public struct DNSRequest: Encodable, Sendable {
    var op: String
    public var config: DNSSettings
    public var network: DNSNetwork
    let routes: [String:String]
    let version: String?
    public var canary = "", domain = "", kind = "A"
    public var tests: [DNSServer] = []
    public var https = false
    public var addresses: [String] = []
    public var follow = false
    private enum CodingKeys: String, CodingKey {
        case op, version, canary, config, network, routes, domain, kind, tests, https, addresses, follow
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(op, forKey: .op)
        try fields.encodeIfPresent(version, forKey: .version)
        try fields.encode(canary, forKey: .canary)
        // These commands operate on the installed policy. A renewed canary
        // and the current grant version still have to cross the pipe.
        if ["stats", "clear", "erase", "check"].contains(op) { return }
        try fields.encode(config, forKey: .config)
        try fields.encode(network, forKey: .network)
        try fields.encode(routes, forKey: .routes)
        try fields.encode(domain, forKey: .domain)
        try fields.encode(kind, forKey: .kind)
        try fields.encode(tests, forKey: .tests)
        try fields.encode(https, forKey: .https)
        if op == "https" {
            try fields.encode(addresses, forKey: .addresses)
            try fields.encode(follow, forKey: .follow)
        }
    }

    public init(_ op: String, config: DNSSettings, network: DNSNetwork, routes: DNSRoutes) {
        self.op = op; self.config = config; self.network = network; self.routes = routes.names
        version = routes.version
    }
}

public struct DNSRecord: Decodable, Sendable, Identifiable {
    public let id = UUID()
    public let name, kind, rule, source, route, transport, status, address: String
    public let ms, time, ttl: Int
    public let hit: Bool
    public let builtinRule: Bool?
    public let failure: String?
    public let failureCode: Int?
    public var failureTitle: String? {
        guard let failure, !failure.isEmpty else { return nil }
        return DNSProbeAttempt.failureTitle(failure, code: failureCode ?? 0, stage: "query")
    }
    public let probe: DNSProbeReport?
    enum CodingKeys: String, CodingKey {
        case failure = "Failure", failureCode = "FailureCode"
        case name = "Name", kind = "Kind", rule = "Rule", source = "Source", route = "Route"
        case transport = "Transport", status = "Status", address = "Address"
        case ms = "MS", time = "Time", ttl = "TTL", hit = "Hit", builtinRule = "BuiltinRule", probe = "Probe"
    }
}

public extension DNSRecord {
    var ruleTitle: String {
        guard builtinRule == true else { return rule }
        return switch rule {
        case "网络冲突": String(localized: "网络冲突", table: "DNS")
        case "内网保护": String(localized: "内网保护", table: "DNS")
        case "IPv6 已关闭": String(localized: "IPv6 已关闭", table: "DNS")
        case "代理节点": String(localized: "代理节点", table: "DNS")
        case "默认策略": String(localized: "默认策略", table: "DNS")
        case "直连出口": String(localized: "直连出口", table: "DNS")
        case "国内域名": String(localized: "国内域名", table: "DNS")
        case "其他域名": String(localized: "其他域名", table: "DNS")
        default: rule
        }
    }

    var sourceTitle: String {
        builtinRule == true && rule == "内网保护" ? String(localized: "专用 DNS", table: "DNS") : source
    }

    static func statusTitle(_ status: String) -> String {
        switch status {
        case "已保护": String(localized: "已保护")
        case "失败": String(localized: "失败")
        case "出口或服务器不可用": String(localized: "出口或服务器不可用", table: "DNS")
        case "NOERROR · 跳过 HTTPS": String(localized: "NOERROR · 跳过 HTTPS", table: "DNS")
        case "NOERROR · 域名无效": String(localized: "NOERROR · 域名无效", table: "DNS")
        case "NOERROR · HTTPS 失败": String(localized: "NOERROR · HTTPS 失败", table: "DNS")
        default: status
        }
    }
}

public enum TUNDNSOperation: Equatable, Sendable {
    case stats, clear, erase, update(DNSSettings, UInt64)
}

public struct DNSResponse: Decodable, Sendable {
    public let ok: Bool
    public let port, count, hits, size: Int
    public let records: [DNSRecord]?
    public let web: [DNSProbeAttempt]?
    public let cursor, revision: UInt64?
    public let recording: Bool?
    let tunFailure: String?
    enum CodingKeys: String, CodingKey {
        case cursor = "Cursor", revision = "Revision", recording = "Recording"
        case tunFailure = "TUNFailure"
        case web = "Web"
        case ok = "OK", port = "Port", count = "Count", hits = "Hits", size = "Size", records = "Records"
    }
}

// One owner per child. Probes get their own short-lived process and cannot
// hold up the system resolver's lease renewal or its shutdown.
public actor DNSProcess {
    // Each child uses synchronous pipes. Keep launch and poll off Swift's
    // cooperative executor without allowing overlapping exchanges on a child.
    private nonisolated let io = DispatchSerialQueue(label: "Wayline.dns.process")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { io.asUnownedSerialExecutor() }

    private var child: Child?
    private var ownsListeners = false
    private let probeDirectory: String?
    private let protectedCore: ProtectedCore?

    public init(protectedCore: ProtectedCore? = nil) {
        self.init(probeDirectory: nil, protectedCore: protectedCore)
    }

    init(probeDirectory: String?, protectedCore: ProtectedCore?) {
        _ = ControllerResources.prepare
        self.probeDirectory = probeDirectory
        self.protectedCore = protectedCore
    }
    public var pid: Int32 { child?.process.processIdentifier ?? 0 }

    public func send(_ request: DNSRequest) async throws -> DNSResponse {
        try await send(request, tunGrant: nil)
    }

    private func launch(_ tunGrant: TUNGrant?) throws {
        guard child == nil else { throw DNSIssue(String(localized: "已有 DNS 服务运行。", table: "DNS")) }
        let contents = Bundle.main.bundleURL.appending(path: "Contents")
        let hash = try Data(contentsOf: contents.appending(path: "Resources/Core.sha256"))
        child = try Child.launch(contents.appending(path: "Helpers/WaylineCore"), digest: hash,
                                 lockDirectory: nil, country: nil, delayOnly: false, tunGrant: tunGrant, dns: true,
                                 probeDirectory: probeDirectory, protectedCore: protectedCore)
    }

    func send(_ request: DNSRequest, tunGrant: TUNGrant?) async throws -> DNSResponse {
        try Task.checkCancellation()
        if request.op == "start" || request.op == "probe" || (request.op == "https" && child == nil) {
            try launch(tunGrant)
            ownsListeners = request.op == "start"
        }
        guard let child else { throw DNSIssue(String(localized: "DNS 服务未启动。", table: "DNS")) }
        if ownsListeners { return try exchange(request, child: child) }
        // Closing stdin alone does not interrupt a Go worker blocked on a
        // resolver. Only short-lived probe workers may be stopped immediately.
        let process = child.process
        return try await withTaskCancellationHandler {
            try exchange(request, child: child)
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    private func exchange(_ request: DNSRequest, child: Child) throws -> DNSResponse {
        let failure = DNSIssue(String(localized: "DNS 服务连接中断或超时。", table: "DNS"))
        var data = try JSONEncoder().encode(request)
        data.append(10)
        // Core allows 12 s for DNS plus an independent 5 s HTTPS probe.
        let timeout: Int = switch request.op {
        case "probe": request.https ? 20 : 15
        case "check": 15
        case "https": 7
        default: 4
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        var buffer = [UInt8](repeating: 0, count: 65536)
        var response = Data()
        var offset = 0
        while .now < deadline && response.count < 8 << 20 {
            try Task.checkCancellation()
            let writing = offset < data.count
            var fd = pollfd(fd: (writing ? child.input : child.output).fileDescriptor,
                            events: Int16(writing ? POLLOUT : POLLIN), revents: 0)
            if poll(&fd, 1, 80) <= 0 { continue }
            let n = writing ? data.withUnsafeBytes { ptr in
                Darwin.write(fd.fd, ptr.baseAddress!.advanced(by: offset), ptr.count - offset)
            } : Darwin.read(fd.fd, &buffer, buffer.count)
            if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            guard n > 0 else { throw failure }
            if writing { offset += n; continue }
            response.append(contentsOf: buffer.prefix(n))
            if response.last == 10 { return try JSONDecoder().decode(DNSResponse.self, from: response) }
        }
        throw failure
    }

    // A fresh child belongs to this run only. Keep both pipes moving even when
    // the sender fills the input pipe while a large reply fills the output pipe.
    func measure(_ ids: [String], server: DNSServer, config: DNSSettings, network: DNSNetwork,
                 routes: DNSRoutes, limit: Int,
                 receive: @MainActor @Sendable (String, DNSRecord?) -> Bool) async {
        struct Job: Encodable {
            let index: Int
            let route: String
            let proxy: String?
        }
        struct Reply: Decodable {
            let index: Int
            let records: [DNSRecord]?
            enum CodingKeys: String, CodingKey {
                case index = "Index", records = "Records"
            }
        }
        guard !ids.isEmpty, !Task.isCancelled else { return }
        var next = 0
        var pending = [Int: ContinuousClock.Instant]()
        let failure = CoreProcessError.unavailable
        do {
            try launch(nil)
            guard let child else { throw failure }
            var header = DNSRequest("measureStream", config: config, network: network,
                                    routes: DNSRoutes(names: [:], version: routes.version))
            header.domain = "example.com"
            header.tests = [server]
            let encoder = JSONEncoder()
            var outgoing = try encoder.encode(header)
            var outgoingIndex: Int?
            outgoing.append(10)
            var incoming = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            var writeDeadline = ContinuousClock.now.advanced(by: .seconds(7))
            while !outgoing.isEmpty || next < ids.count || !pending.isEmpty {
                try Task.checkCancellation()
                if outgoing.isEmpty && pending.count < limit && next < ids.count {
                    let id = ids[next]
                    outgoing = try encoder.encode(Job(index: next, route: id, proxy: routes.names[id]))
                    outgoing.append(10)
                    writeDeadline = .now.advanced(by: .seconds(7))
                    outgoingIndex = next
                    next += 1
                }
                let now = ContinuousClock.now
                guard (outgoing.isEmpty || now < writeDeadline), !pending.values.contains(where: { $0 <= now })
                else { throw failure }
                var fds = [pollfd(fd: child.output.fileDescriptor, events: Int16(POLLIN), revents: 0),
                           pollfd(fd: outgoing.isEmpty ? -1 : child.input.fileDescriptor, events: Int16(POLLOUT), revents: 0)]
                let ready = poll(&fds, 2, 80)
                if ready < 0 && errno != EINTR { throw failure }
                if ready <= 0 { continue }
                if fds[1].revents != 0 {
                    let fd = fds[1].fd
                    let n = outgoing.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
                    if n > 0 {
                        outgoing.removeFirst(n)
                        // Only a complete, newline-terminated job can be processed.
                        if outgoing.isEmpty, let index = outgoingIndex {
                            pending[index] = writeDeadline
                            outgoingIndex = nil
                        }
                    } else if errno != EAGAIN && errno != EINTR { throw failure }
                }
                if fds[0].revents == 0 { continue }
                let n = Darwin.read(fds[0].fd, &buffer, buffer.count)
                if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                guard n > 0 else { throw failure }
                incoming.append(contentsOf: buffer.prefix(n))
                while let end = incoming.firstIndex(of: 10) {
                    let reply = try JSONDecoder().decode(Reply.self, from: incoming[..<end])
                    incoming.removeSubrange(...end)
                    guard pending.removeValue(forKey: reply.index) != nil else { throw failure }
                    let id = ids[reply.index]
                    let row = reply.records?.first
                    try Task.checkCancellation()
                    guard await receive(id, row?.route == id ? row : nil) else {
                        await stop()
                        return
                    }
                }
                guard incoming.count < 8 << 20 else { throw failure }
            }
        } catch {
            await stop()
            // Leave unsent outlets untested. Only fail outstanding requests.
            for index in pending.keys.sorted() {
                guard !Task.isCancelled, await receive(ids[index], nil) else { break }
            }
            return
        }
        await stop()
    }

    public func stop() async {
        guard let instance = child else { return }
        if !instance.stopping {
            instance.stopping = true
            try? instance.input.close()
            // A suspended resolver cannot observe EOF or SIGTERM. Give it
            // the same bounded graceful shutdown as other app-owned children.
            instance.requestStop()
        }
        await instance.exit.value
        if child === instance {
            if ownsListeners, let path = Child.linkDirectory {
                for name in ["node", "direct", "rule", "dns-ready"] { _ = unlink(path + "/" + name) }
            }
            child = nil
        }
    }
}
