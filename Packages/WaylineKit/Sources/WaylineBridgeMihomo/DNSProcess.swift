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
    public let probe: DNSProbeReport?
    enum CodingKeys: String, CodingKey {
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

public struct DNSResponse: Decodable, Sendable {
    public let ok: Bool
    public let port, count, hits, size: Int
    public let records: [DNSRecord]?
    let tunFailure: String?
    enum CodingKeys: String, CodingKey {
        case tunFailure = "TUNFailure"
        case ok = "OK", port = "Port", count = "Count", hits = "Hits", size = "Size", records = "Records"
    }
}

// One owner per child. Probes get their own short-lived process and cannot
// hold up the system resolver's lease renewal or its shutdown.
public actor DNSProcess {
    // A synchronous activation exchange occupies this actor. Keep only the
    // pending daily worker reachable for revocation, never its pipe handles.
    private let activation = OSAllocatedUnfairLock<(id: UUID, process: Process)?>(initialState: nil)

    public nonisolated func revokeActivation(_ id: UUID) {
        activation.withLock { current in
            guard let pending = current, pending.id == id else { return }
            current = nil
            guard pending.process.isRunning else { return }
            // EOF or SIGTERM can leave a suspended worker able to resume
            // with an already buffered activation. stop() still reaps it.
            let pid = pending.process.processIdentifier
            if pid > 1 { kill(pid, SIGKILL) }
        }
    }

    private var child: Child?
    private var ownsListeners = false
    private let probeDirectory: String?
    public init() { probeDirectory = nil }
    init(probeDirectory: String?) { self.probeDirectory = probeDirectory }
    public var pid: Int32 { child?.process.processIdentifier ?? 0 }

    public func send(_ request: DNSRequest) async throws -> DNSResponse {
        try await send(request, tunGrant: nil)
    }

    func send(_ request: DNSRequest, tunGrant: TUNGrant?,
              verifyNetwork: (@MainActor @Sendable () throws -> Void)? = nil) async throws -> DNSResponse {
        try Task.checkCancellation()
        if request.op == "start" || request.op == "probe" || (request.op == "measure" && child == nil) {
            guard child == nil else { throw DNSIssue(String(localized: "已有 DNS 服务运行。", table: "DNS")) }
            let contents = Bundle.main.bundleURL.appending(path: "Contents")
            let hash = try Data(contentsOf: contents.appending(path: "Resources/Core.sha256"))
            child = try Child.launch(contents.appending(path: "Helpers/WaylineCore"), digest: hash,
                                     lockDirectory: nil, country: nil, delayOnly: false, tunGrant: tunGrant, dns: true, probeDirectory: probeDirectory)
            ownsListeners = request.op == "start"
        }
        guard let child else { throw DNSIssue(String(localized: "DNS 服务未启动。", table: "DNS")) }
        if ownsListeners {
            let response = try exchange(request, child: child)
            guard let tunGrant, response.ok else { return response }
            // The worker has tested its sockets but has no resolver policy yet.
            guard tunGrant.scope == .dailyIPv4 else {
                return try exchange(request, child: child, activate: true)
            }
            guard let verifyNetwork else { throw TUNStartupFailure.network }
            let process = child.process
            activation.withLock { $0 = (tunGrant.id, process) }
            defer { activation.withLock { if $0?.id == tunGrant.id { $0 = nil } } }
            try await verifyNetwork()
            guard self.child === child, !child.stopping else { throw CancellationError() }
            do { return try exchange(request, child: child, activate: true) }
            catch {
                // A timeout or cancellation may leave activate in the pipe.
                revokeActivation(tunGrant.id)
                throw error
            }
        }
        // Closing stdin alone does not interrupt a Go worker blocked on a
        // resolver. Only short-lived probe workers may be stopped immediately.
        let process = child.process
        return try await withTaskCancellationHandler {
            try exchange(request, child: child)
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    private func exchange(_ request: DNSRequest, child: Child, activate: Bool = false) throws -> DNSResponse {
        let failure = DNSIssue(String(localized: "DNS 服务连接中断或超时。", table: "DNS"))
        var data = activate ? Data("activate".utf8) : try JSONEncoder().encode(request)
        data.append(10)
        // Core allows 12 s for DNS plus an independent 5 s HTTPS probe.
        let timeout: Int = switch request.op {
        case "probe": request.https ? 20 : 15
        case "check": 15
        case "measure": 7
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
