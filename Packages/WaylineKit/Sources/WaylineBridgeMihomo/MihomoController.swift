internal import CWaylineHTTP
import Foundation
import WaylineApplication
import WaylineDomain

/// The controller returns membership and the observed selection, never node
/// definitions, servers, credentials or provider request parameters.
struct ProviderGroupState: Decodable, Sendable {
    struct Member: Decodable, Sendable {
        let ID, Name, Provider, Kind: String
        let Ambiguous: Bool?
    }
    let Members: [Member]
    let Current: String
    let Failed: Bool
}

enum ControllerError: Error, Sendable {
    case unavailable, descriptorLimit, invalidResponse, invalidRequest, rejected(Int)
}

// Only known stages, reasons and bounded route fields may reach the UI.
public enum TUNStartupFailure: String, LocalizedError, CaseIterable {
    case conflict, identity, helperConnect, helperTrust, `protocol`, handshake
    case preflight, lease, device, deviceCheck, healthOpen, stack
    case stackCheck, exit, guardExit, address, journal, owner
    case baseline, lower, beforeFirst, addFirst, checkFirst, beforeSecond
    case addSecond, checkSecond, beforeRaise, raise, checkRoutes, routeReply
    case leaseLost, direct, nativeDNS, source, boundDNS, health
    case exitChanged, grantDNS, controller, snapshot, dnsStart, verify
    case network
    case addressRead, exitAddress, tableRead, tableRead6, topology
    case defaultExit, overlap, ipv6Path, otherPath, unknownPath
    case extraRoute, missingRoute, duplicateRoute, earlyRoute, lookup
    case lowerPath, upperPath, loopPath, gatewayPath, ownership
    case interfaceRecord, intent, leaseCheck, linkDown, connected

    case rowMismatch, rowDuplicate, upperLookup, linkProfile, linkRead, linkType, linkNotUp, linkWrite

    static let routeReasons: Set<Self> = [
        .addressRead, .exitAddress, .tableRead, .tableRead6, .topology, .defaultExit, .overlap, .ipv6Path,
        .otherPath, .unknownPath, .extraRoute, .missingRoute, .duplicateRoute, .earlyRoute, .lookup,
        .lowerPath, .upperPath, .loopPath, .gatewayPath, .ownership, .interfaceRecord, .intent, .leaseCheck,
        .linkDown, .connected, .rowMismatch, .rowDuplicate, .upperLookup, .linkProfile, .linkRead, .linkType,
        .linkNotUp, .linkWrite
    ]

    fileprivate var text: String { NSLocalizedString("TUN." + rawValue, tableName: "Runtime", comment: "") }

    public var errorDescription: String? {
        Self.routeReasons.contains(self) ? String(localized: "TUN 启动失败", table: "Runtime") + " · " + text : text
    }

    static func diagnostic(status: Int, body: Data) -> Self {
        if status == 409 { return .conflict }
        guard status == 503, body.count <= 32, let code = String(data: body, encoding: .ascii),
              let reason = Self(rawValue: code) else { return .controller }
        return reason
    }
}

public struct TUNProbeDiagnostic: LocalizedError {
    enum Reason: String, CaseIterable, Sendable {
        case missingDirect, wrongDirect, guardRetired, openUDP, unwrap
        case descriptor, localAddress, bindingRead, unbound, otherInterface
        case selectSource, selectedAddress, noIPv4, exitAddresses, tunnelSource
        case otherSource, bypass, version, channel, grant
        case device, network, revoked, withdraw, config
        case tcpListen, udpListen, tcpTest, udpTest, roleLink
        case publish, handler, listen, bind, wrongTunnel
        case random, deadline, send, noChallenge, writeBack
        case noReturn, peer, challenge
        case openDevice, setupDevice, addRoutes
    }

    let stage: TUNStartupFailure
    let reason: Reason
    let family, systemError: UInt8

    init?(_ body: Data) {
        guard body.count <= 64, let text = String(data: body, encoding: .ascii) else { return nil }
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 4, let stage = TUNStartupFailure(rawValue: String(fields[0])),
              let reason = Reason(rawValue: String(fields[1])),
              let family = UInt8(fields[2]), [0, 4, 6].contains(family),
              let systemError = UInt8(fields[3]) else { return nil }
        if [.openDevice, .setupDevice, .addRoutes].contains(reason) {
            guard stage == .stack, family == 0 else { return nil }
        } else {
            guard [.direct, .nativeDNS, .source, .boundDNS, .dnsStart, .healthOpen, .health].contains(stage) else { return nil }
        }
        self.stage = stage
        self.reason = reason
        self.family = family
        self.systemError = systemError
    }

    public var errorDescription: String? {
        var message = stage.text + " " + NSLocalizedString("TUN.probe." + reason.rawValue, tableName: "Runtime", comment: "")
        if family != 0 { message += " [UDP\(family)]" }
        if systemError != 0 { message += " [errno \(systemError)]" }
        return message
    }
}

public struct TUNRouteDiagnostic: LocalizedError {
    let stage: TUNStartupFailure
    let reason: TUNStartupFailure?
    let ordinal: Int?
    let point, differences, expected, actual: Int
    let expectedFlags, actualFlags: UInt32

    init?(_ body: Data) {
        guard body.count <= 96, let text = String(data: body, encoding: .ascii) else { return nil }
        let fields = text.split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 8 || fields.count == 9 else { return nil }
        let ordinal = fields.count == 9 ? Int(fields[8]) : nil
        let reason = TUNStartupFailure(rawValue: String(fields[1]))
        guard fields.count == 8 || (0...8).contains(ordinal ?? -1),
              let stage = TUNStartupFailure(rawValue: String(fields[0])),
              [.owner, .baseline, .lower, .beforeFirst, .addFirst, .checkFirst, .beforeSecond, .addSecond, .checkSecond,
               .beforeRaise, .raise, .checkRoutes].contains(stage),
              reason.map(TUNStartupFailure.routeReasons.contains) ?? (fields[1].isEmpty && (ordinal ?? 0) > 0),
              let point = Int(fields[2]), (0...(ordinal == nil ? 5 : 17)).contains(point),
              let differences = Int(fields[3]), (0...31).contains(differences),
              let expected = UInt8(fields[4]), let actual = UInt8(fields[5]),
              ordinal != nil || point != 5 || (expected <= 3 && actual <= 3),
              let expectedFlags = UInt32(fields[6]), let actualFlags = UInt32(fields[7]) else { return nil }
        self.ordinal = ordinal
        self.stage = stage
        self.reason = reason
        self.point = point
        self.differences = differences
        self.expected = Int(expected)
        self.actual = Int(actual)
        self.expectedFlags = expectedFlags
        self.actualFlags = actualFlags
    }

    public var errorDescription: String? {
        func label(_ key: String) -> String { NSLocalizedString("TUN." + key, tableName: "Runtime", comment: "") }
        var message = stage.text
        if let ordinal, ordinal > 0 { message += " [\(ordinal)/8]" }
        if let reason { message += " " + reason.text }
        guard point != 0 else { return message }
        let isSet = point == (ordinal == nil ? 5 : 17)
        let location: String
        if ordinal == nil {
            location = label(["tableLower", "tableUpper", "selectedLower", "selectedUpper", "halves"][point - 1])
        } else if isSet {
            location = label("installedRoutes")
        } else {
            location = label(point <= 8 ? "routeTable" : "routeSelection") + " #\((point - 1) % 8 + 1)"
            if reason == .lookup || reason == .upperLookup { return message + " " + location }
        }
        func value(_ prefix: Int, _ flags: UInt32) -> String {
            if isSet {
                if ordinal == nil { return label(["none", "lowerHalf", "upperHalf", "both"][prefix]) }
                let slots = (1...8).filter { prefix & (1 << ($0 - 1)) != 0 }
                return slots.isEmpty ? label("none") : slots.map { String($0) }.joined(separator: ",")
            }
            return (prefix == 255 ? "/?" : "/\(prefix)") + String(format: " 0x%08X", flags)
        }
        message += " " + String(format: label("comparison"), location,
                                value(expected, expectedFlags), value(actual, actualFlags))
        let keys = ["interface", "family", "scopeField", "targetField", "gatewayField"]
        var changed = keys.indices.filter { differences & (1 << $0) != 0 }.map { label(keys[$0]) }
        if !isSet && expected != actual { changed.append(label("prefix")) }
        if expectedFlags != actualFlags { changed.append(label("flags")) }
        if !changed.isEmpty { message += " " + String(format: label("changed"), changed.joined(separator: ", ")) }
        return message
    }
}

// The desktop launch limit may be 256. Concurrent curl handles, cancellation
// descriptors and DNS pipes share the process budget. Never change the hard limit.
enum ControllerResources {
    static let prepare: Void = {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let desired = min(limit.rlim_max, 2048)
        guard limit.rlim_cur < desired else { return }
        limit.rlim_cur = desired
        // Failure is not a reason to block startup. Report actual socket exhaustion.
        _ = setrlimit(RLIMIT_NOFILE, &limit)
    }()
}

/// The socket and peer belong to one child. Requests never follow redirects or
/// inherit the system proxy. Only TUN startup accepts a fixed diagnostic on failure.
struct MihomoController: Sendable {
    let socketPath: String
    let pid: Int32
    let managed: Bool

    init(socketPath: String, pid: Int32, managed: Bool = false) {
        _ = ControllerResources.prepare
        self.socketPath = socketPath
        self.pid = pid
        self.managed = managed
    }

    struct Config: Decodable, Sendable {
        struct Tun: Decodable, Sendable { let enable: Bool; let session: String? }
        let port, mixedPort, socksPort, generation: Int
        let allowLan, udp: Bool
        let mode, bindAddress: String
        let tun: Tun
        let dnsVersion: String?
        let resets: [String: String]?
        enum CodingKeys: String, CodingKey {
            case port, mixedPort = "mixed-port", socksPort = "socks-port", mode, tun
            case allowLan = "allow-lan", bindAddress = "bind-address"
            case generation = "wayline-generation", udp = "wayline-udp"
            case resets = "wayline-resets"
            case dnsVersion = "wayline-dns-version"
        }
    }

    struct Proxy: Decodable, Sendable {
        let type: String
        let now: String?
        let all: [String]?
    }

    struct Rule: Decodable, Sendable {
        let index: Int
        let type, payload, proxy: String
        struct Extra: Decodable, Sendable {
            let hitCount: UInt64?
            let hitAt: String?

            var reading: RuleHits? {
                guard let hitCount else { return nil }
                var latest: Date?
                if hitCount > 0, let hitAt,
                   let time = try? Date.ISO8601FormatStyle(includingFractionalSeconds: hitAt.contains(".")).parse(hitAt),
                   time.timeIntervalSince1970 > 0 {
                    latest = time
                }
                return RuleHits(count: hitCount, latest: latest)
            }
        }
        var extra: Extra?
    }

    struct Metadata: Decodable, Sendable {
        let network, type: String
        let sourceIP: String?
        let destinationIP: String
        let sourcePort: String?
        let destinationPort: String
        let inboundPort: String?
        let inboundName, host, process, processPath, sniffHost: String
        var specialRules: String?
        var rematchName: String?
    }

    struct Connection: Decodable, Sendable {
        let id: UUID
        var ended: String?
        let start, rule, rulePayload: String
        let chains: [String]?
        let upload, download: Int64
        let metadata: Metadata
    }

    struct Snapshot: Decodable, Sendable {
        let uploadTotal, downloadTotal: Int64
        private let rows: [Connection]?
        var connections: [Connection] { rows ?? [] }
        enum CodingKeys: String, CodingKey { case uploadTotal, downloadTotal, rows = "connections" }
    }

    struct Dial: Decodable, Sendable {
        let at, failure, outlet: String
        let attempts: Int
        let retried: Bool
        let metadata: Metadata
    }

    struct Event: Decodable, Sendable {
        var dial: Dial?
        let id: UInt64
        let code: String
        let message: String?
        init(id: UInt64, code: String, message: String? = nil) {
            self.id = id
            self.code = code
            self.message = message
        }
    }

    func events(after id: UInt64) async throws -> [Event] {
        struct Response: Decodable { let events: [Event] }
        return try await get("/wayline/events?after=\(id)", Response.self).events
    }

    func version() async throws -> String {
        struct Version: Decodable { let version: String }
        return try await get("/version", Version.self).version
    }

    func configs() async throws -> Config { try await get("/configs", Config.self) }

    func setTUN(_ id: UUID, enabled: Bool) async throws {
        _ = try await request(enabled ? "/wayline/tun" : "/wayline/tun/stop", method: "PUT",
                              body: JSONEncoder().encode(["payload": id.uuidString]), timeout: 12000)
    }

    func installTUNDNS(_ id: UUID, settings: DNSSettings, network: DNSNetwork, routes: DNSRoutes) async throws {
        struct Policy: Encodable {
            let session: UUID
            let config: DNSSettings
            let network: DNSNetwork
            let routes: [String: String]
            let version: String
        }
        guard let version = routes.version else { throw TUNStartupFailure.snapshot }
        let policy = Policy(session: id, config: settings, network: network, routes: routes.names, version: version)
        _ = try await request("/wayline/tun/dns", method: "PUT", body: JSONEncoder().encode(policy))
    }

    func tunDNS(_ id: UUID, routes: DNSRoutes, operation: TUNDNSOperation, after: UInt64) async throws -> DNSResponse {
        struct Command: Encodable {
            let session: UUID
            let version, op: String
            let after: UInt64
            var config: DNSSettings?
            var revision: UInt64?
        }
        guard let version = routes.version else { throw ControllerError.invalidRequest }
        let op = switch operation {
        case .stats: "stats"
        case .clear: "clear"
        case .erase: "erase"
        case .update: "update"
        }
        var command = Command(session: id, version: version, op: op, after: after)
        if case .update(let settings, let revision) = operation {
            command.config = settings
            command.revision = revision
        }
        let data = try await request("/wayline/tun/dns/session", method: "POST",
                                     body: JSONEncoder().encode(command), timeout: 1500)
        let result = try JSONDecoder().decode(DNSResponse.self, from: data)
        guard result.ok, let cursor = result.cursor, cursor >= after, result.recording != nil,
              result.revision != nil, command.revision == nil || command.revision == result.revision else {
            throw ControllerError.invalidResponse
        }
        return result
    }

    func probeDNS(_ id: UUID?, routes: DNSRoutes, revision: UInt64,
                     query: DNSRequest, proxy: String? = nil) async throws -> DNSResponse {
        struct Probe: Encodable {
            let session: UUID?
            let version: String
            let revision: UInt64
            let query: DNSRequest
            let proxy: String?
        }
        guard let version = routes.version else { throw ControllerError.invalidRequest }
        let requestBody = Probe(session: id, version: version, revision: revision, query: query, proxy: proxy)
        let data = try await request("/wayline/tun/dns/probe", method: "POST",
                                     body: JSONEncoder().encode(requestBody), timeout: 20000)
        let result = try JSONDecoder().decode(DNSResponse.self, from: data)
        guard result.ok else { throw ControllerError.invalidResponse }
        return result
    }

    func group(_ name: String) async throws -> ProviderGroupState? {
        try await get("/wayline/groups?group=" + resource(name), [String: ProviderGroupState].self)[name]
    }

    struct Selections: Decodable, Sendable {
        let current: [String: String]
        let resets: [String: String]?
    }

    func selections() async throws -> Selections {
        try await get("/wayline/selections?report=1", Selections.self)
    }

    func proxies() async throws -> [String: Proxy] {
        struct Proxies: Decodable { let proxies: [String: Proxy] }
        return try await get("/proxies", Proxies.self).proxies
    }

    func select(group: String, member: String) async throws {
        _ = try await request("/proxies/" + resource(group), method: "PUT",
                              body: JSONEncoder().encode(["name": member]))
    }

    func delay(name: String, url: URL, generation: Int, timeout: Int = 5000, adapters: String? = nil) async throws -> Int {
        struct Delay: Decodable { let delay: Int }
        guard (1...60000).contains(timeout), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host != nil, url.user == nil, url.password == nil,
              let target = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw ControllerError.invalidRequest }
        let path = try "/proxies/" + resource(name) + "/delay?generation=\(generation)&timeout=\(timeout)&url=" + target
        if let adapters {
            let data = try await request(path, method: "POST", body: Data(adapters.utf8), timeout: timeout + 1000)
            return try JSONDecoder().decode(Delay.self, from: data).delay
        }
        return try await get(path, Delay.self, timeout: timeout + 1000).delay
    }

    func connection(_ endpoint: ServerEndpoint, generation: Int, timeout: Int) async throws -> ServerProbe {
        struct Check: Encodable {
            let generation, timeout: Int
            let host: String
            let port: UInt16
            let transport: String
            let serverName: String?
            let alpn: [String]?
        }
        struct Reply: Decodable {
            enum State: String, Decodable {
                case port, reachable, quic, timedOut, refused, dns, negotiation, failed
            }
            let state: State
            let ip: String?
        }
        guard endpoint.canProbe, let port = endpoint.port else { return ServerProbe(.unsupported) }
        let check = Check(generation: generation, timeout: timeout, host: endpoint.host, port: port,
                          transport: endpoint.tcp ? (endpoint.socksGreeting ? "socks5" : "tcp") : "quic",
                          serverName: endpoint.tcp ? nil : endpoint.serverName, alpn: endpoint.quicALPN)
        let data = try await request("/wayline/endpoint", method: "POST", body: JSONEncoder().encode(check),
                                     timeout: timeout * 1000 + 1000)
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        let state: ServerProbe.State = switch reply.state {
        case .port: .port
        case .reachable: .reachable
        case .quic: .quic
        case .timedOut: .timedOut
        case .refused: .refused
        case .dns: .dns
        case .negotiation: .negotiation
        case .failed: .failed
        }
        return ServerProbe(state, ip: reply.ip)
    }

    struct Check: Encodable {
        let address, method, proxy: String
        let timeout, generation: Int
        let follow: Bool
        var exitLookup = false
        var reference: Bool?
        var adapters: String?
    }
    struct Report: Decodable {
        struct Hop: Decodable {
            let code: Int
            let chain: [String]?
            let rule, payload: String
            enum CodingKeys: String, CodingKey {
                case code = "Code", chain = "Chain", rule = "Rule", payload = "Payload"
            }
        }
        let hops: [Hop]?
        let body: Data?
        let code, milliseconds: Int
        let relayMS, exitMS: Int?
        let samples: [ServiceSample]?
        let exit, rule, payload, failure: String
        let chain: [String]?
        enum CodingKeys: String, CodingKey {
            case samples = "Samples", hops = "Hops"
            case body = "Body", relayMS = "RelayMS", exitMS = "ExitMS"
            case code = "Code", milliseconds = "Milliseconds", exit = "Exit", rule = "Rule"
            case payload = "Payload", failure = "Failure", chain = "Chain"
        }
    }
    func compare(_ check: Check) async throws -> Report {
        let data = try await request("/wayline/compare", method: "POST", body: JSONEncoder().encode(check),
                                     timeout: check.timeout * 1000 + 3000)
        return try JSONDecoder().decode(Report.self, from: data)
    }

    func check(_ check: Check, measurement: Bool = false) async throws -> Report {
        let data = try await request(measurement ? "/wayline/probe" : "/wayline/check", method: "POST", body: JSONEncoder().encode(check),
                                     timeout: check.timeout * 1000 + 1500)
        return try JSONDecoder().decode(Report.self, from: data)
    }

    func rules() async throws -> [Rule] {
        struct Rules: Decodable { let rules: [Rule] }
        return try await get("/rules", Rules.self).rules
    }

    struct Closures: Decodable {
        let cursor: UInt64
        let rows: [Connection]
    }

    func resetTraffic(_ token: UUID?) async throws {
        _ = try await request("/wayline/traffic", method: "PUT",
                              body: JSONEncoder().encode(["payload": token?.uuidString ?? ""]))
    }

    func closedTraffic(_ token: UUID, after cursor: UInt64) async throws -> Closures {
        try await get("/wayline/traffic?token=\(token.uuidString)&after=\(cursor)", Closures.self)
    }

    func connections() async throws -> Snapshot { try await get("/connections", Snapshot.self) }

    func close(id: UUID) async throws {
        _ = try await request("/connections/" + id.uuidString.lowercased(), method: "DELETE")
    }

    func reload(yaml: Data, force: Bool = false) async throws {
        guard !yaml.isEmpty, yaml.count <= CoreProcess.configurationByteLimit, let text = String(data: yaml, encoding: .utf8)
        else { throw ControllerError.invalidRequest }
        _ = try await request(force ? "/configs?force=true" : "/configs", method: "PUT",
                              body: JSONEncoder().encode(["payload": text]), timeout: 15000)
    }

    private func resource(_ name: String) throws -> String {
        guard !name.isEmpty, name.utf8.count <= 128,
              name.utf8.allSatisfy({ isalnum(Int32($0)) != 0 || $0 == 95 || $0 == 45 })
        else { throw ControllerError.invalidRequest }
        return name
    }

    private func get<T: Decodable>(_ path: String, _ type: T.Type, timeout: Int = 3000) async throws -> T {
        let data = try await request(path, timeout: timeout)
        guard let result = try? JSONDecoder().decode(type, from: data) else { throw ControllerError.invalidResponse }
        return result
    }

    // Reserve workers for monitoring, stop and selection during batch tests.
    private static let batchLimit = KernelSettings.SpeedTest.concurrencyRange.upperBound
    private static let delayQueue = ControllerWorkers(batchLimit)
    private static let dnsProbeQueue = ControllerWorkers(batchLimit)
    // Overview and selection may each run a full batch. Match serviceCapacity in WaylineCore.
    private static let serviceQueue = ControllerWorkers(2 * batchLimit)
    private static let queue = ControllerWorkers(6)

    private func request(_ path: String, method: String = "GET", body: Data = Data(),
                         timeout: Int = 3000) async throws -> Data {
        try Task.checkCancellation()
        let transfer = Transfer(drain: path == "/wayline/compare")
        let result: (Int, Data) = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let queue: ControllerWorkers
                if path.contains("/delay?") || path == "/wayline/endpoint" || path == "/wayline/probe" { queue = Self.delayQueue }
                else if path == "/wayline/tun/dns/probe" { queue = Self.dnsProbeQueue }
                else if path == "/wayline/check" || path == "/wayline/compare" { queue = Self.serviceQueue }
                else { queue = Self.queue }
                transfer.enqueue(on: queue) {
                    guard !transfer.cancelled else { continuation.resume(returning: (0, Data())); return }
                    let status = body.withUnsafeBytes { bytes in
                        wayline_http(pid, socketPath, "http://localhost" + path, method, bytes.baseAddress,
                                     bytes.count, timeout, Unmanaged.passUnretained(transfer).toOpaque(), {
                            bytes, size, count, context in
                            guard let context, let bytes else { return 0 }
                            let transfer = Unmanaged<Transfer>.fromOpaque(context).takeUnretainedValue()
                            let n = size * count
                            guard n <= (32 << 20) - transfer.data.count else { return 0 }
                            transfer.data.append(UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: n)
                            return n
                        }, { context, socket in
                            guard let context else { return 1 }
                            return Unmanaged<Transfer>.fromOpaque(context).takeUnretainedValue().abort(socket) ? 1 : 0
                        })
                    }
                    continuation.resume(returning: (status, transfer.data))
                }
            }
        } onCancel: { transfer.cancel() }
        try Task.checkCancellation()
        if path == "/wayline/tun", result.0 != 204 {
            if result.0 == 503, let diagnostic = TUNProbeDiagnostic(result.1) { throw diagnostic }
            if result.0 == 503, let diagnostic = TUNRouteDiagnostic(result.1) { throw diagnostic }
            throw TUNStartupFailure.diagnostic(status: result.0, body: result.1)
        }
        if result.0 == -EMFILE || result.0 == -ENFILE { throw ControllerError.descriptorLimit }
        guard result.0 > 0 else { throw ControllerError.unavailable }
        guard result.0 == (method == "GET" || method == "POST" ? 200 : 204) else { throw ControllerError.rejected(result.0) }
        return result.1
    }
}

// curl blocks until the response arrives. Concurrent OperationQueues share a
// worker pool that stalled at 64 open requests in the loopback test. Admit work
// on one serial queue per category, so only that queue can wait for a slot.
private final class ControllerWorkers: Sendable {
    private let admission = DispatchQueue(label: "Wayline.controller.admission")
    private let slots: DispatchSemaphore

    init(_ limit: Int) { slots = DispatchSemaphore(value: limit) }

    func submit(_ work: @escaping @Sendable () -> Void) {
        admission.async { [slots] in
            slots.wait()
            DispatchQueue(label: "Wayline.controller.request").async {
                defer { slots.signal() }
                work()
            }
        }
    }
}

// A queued operation and cancellation compete for one continuation. Once
// started, only the curl worker can finish it or access the response data.
private final class Transfer: @unchecked Sendable {
    var data = Data()
    private let lock = NSLock()
    private var stopped = false
    private var queued: (@Sendable () -> Void)?
    private let drain: Bool
    private var upload: Int32 = -1

    init(drain: Bool) { self.drain = drain }
    deinit { if upload >= 0 { close(upload) } }

    var cancelled: Bool { lock.withLock { stopped } }

    func enqueue(on queue: ControllerWorkers, _ work: @escaping @Sendable () -> Void) {
        let cancelled = lock.withLock {
            if !stopped { queued = work }
            return stopped
        }
        if cancelled { work() }
        else { queue.submit { self.take()?() } }
    }

    private func take() -> (@Sendable () -> Void)? {
        lock.withLock {
            defer { queued = nil }
            return queued
        }
    }

    // After upload, a half-close cancels Go's request context while curl
    // still waits for the handler to release its tunnel, path and slot.
    func abort(_ socket: Int32) -> Bool {
        lock.withLock {
            if drain && socket >= 0 {
                upload = fcntl(socket, F_DUPFD_CLOEXEC, 0)
                if stopped && upload >= 0 { shutdown(upload, SHUT_WR) }
            }
            return stopped && upload < 0
        }
    }

    func cancel() {
        lock.withLock {
            stopped = true
            if upload >= 0 { shutdown(upload, SHUT_WR) }
        }
        take()?()
    }
}
