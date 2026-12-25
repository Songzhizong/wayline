internal import CWaylineHTTP
import Foundation
import WaylineDomain

enum ControllerError: Error, Sendable {
    case unavailable, invalidResponse, invalidRequest, rejected(Int)
}

/// The socket and peer belong to one child. Requests never follow redirects or
/// inherit the system proxy. Only the response body of a successful call is decoded.
struct MihomoController: Sendable {
    let socketPath: String
    let pid: Int32

    struct Config: Decodable, Sendable {
        struct Tun: Decodable, Sendable { let enable: Bool; let session: String? }
        let port, mixedPort, socksPort, generation: Int
        let allowLan, udp: Bool
        let mode, bindAddress: String
        let tun: Tun
        let dnsVersion: String?
        enum CodingKeys: String, CodingKey {
            case port, mixedPort = "mixed-port", socksPort = "socks-port", mode, tun
            case allowLan = "allow-lan", bindAddress = "bind-address"
            case generation = "wayline-generation", udp = "wayline-udp"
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
    }

    struct Metadata: Decodable, Sendable {
        let network, type, sourceIP, destinationIP, sourcePort, destinationPort: String
        let inboundPort, inboundName, host, process, processPath, sniffHost: String
        var specialRules: String?
    }

    struct Connection: Decodable, Sendable {
        let id: UUID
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

    struct Event: Decodable, Sendable {
        let id: UInt64
        let code: String
        let message: String?
        init(id: UInt64, code: String, message: String? = nil) {
            self.id = id
            self.code = code
            self.message = message
        }
    }

    func events() async throws -> [Event] {
        struct Response: Decodable { let events: [Event] }
        return try await get("/wayline/events", Response.self).events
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

    func proxies() async throws -> [String: Proxy] {
        struct Proxies: Decodable { let proxies: [String: Proxy] }
        return try await get("/proxies", Proxies.self).proxies
    }

    func select(group: String, member: String) async throws {
        _ = try await request("/proxies/" + resource(group), method: "PUT",
                              body: JSONEncoder().encode(["name": member]))
    }

    func delay(name: String, url: URL, generation: Int, timeout: Int = 5000) async throws -> Int {
        struct Delay: Decodable { let delay: Int }
        guard (1...60000).contains(timeout), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host != nil, url.user == nil, url.password == nil,
              let target = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw ControllerError.invalidRequest }
        let path = try "/proxies/" + resource(name) + "/delay?generation=\(generation)&timeout=\(timeout)&url=" + target
        return try await get(path, Delay.self, timeout: timeout + 1000).delay
    }

    struct Check: Encodable {
        let address, method, proxy: String
        let timeout, generation: Int
        let follow: Bool
        var exitLookup = false
    }
    struct Report: Decodable {
        let body: Data?
        let code, milliseconds: Int
        let relayMS, exitMS: Int?
        let samples: [ServiceSample]?
        let exit, rule, payload, failure: String
        let chain: [String]?
        enum CodingKeys: String, CodingKey {
            case samples = "Samples"
            case body = "Body", relayMS = "RelayMS", exitMS = "ExitMS"
            case code = "Code", milliseconds = "Milliseconds", exit = "Exit", rule = "Rule"
            case payload = "Payload", failure = "Failure", chain = "Chain"
        }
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

    func connections() async throws -> Snapshot { try await get("/connections", Snapshot.self) }

    func close(id: UUID) async throws {
        _ = try await request("/connections/" + id.uuidString.lowercased(), method: "DELETE")
    }

    func reload(yaml: Data, force: Bool = false) async throws {
        guard !yaml.isEmpty, yaml.count <= 16 << 20, let text = String(data: yaml, encoding: .utf8)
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
    // Match the separate request limits in WaylineCore/run.go.
    private static let delayQueue = workers(64)
    private static let serviceQueue = workers(6)
    private static let queue = workers(6)
    private static func workers(_ limit: Int) -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = limit
        return queue
    }

    private func request(_ path: String, method: String = "GET", body: Data = Data(),
                         timeout: Int = 3000) async throws -> Data {
        try Task.checkCancellation()
        let transfer = Transfer()
        let result: (Int, Data) = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let queue: OperationQueue
                if path.contains("/delay?") { queue = Self.delayQueue }
                else if method == "POST" { queue = Self.serviceQueue }
                else { queue = Self.queue }
                queue.addOperation {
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
                        }, { context in
                            guard let context else { return 1 }
                            return Unmanaged<Transfer>.fromOpaque(context).takeUnretainedValue().cancelled ? 1 : 0
                        })
                    }
                    continuation.resume(returning: (status, transfer.data))
                }
            }
        } onCancel: { transfer.cancel() }
        try Task.checkCancellation()
        guard result.0 > 0 else { throw ControllerError.unavailable }
        guard result.0 == (method == "GET" || method == "POST" ? 200 : 204) else { throw ControllerError.rejected(result.0) }
        return result.1
    }
}

// One worker exclusively owns the response buffer. Cancellation is the only
// shared mutation, synchronized with the libcurl progress callback.
private final class Transfer: @unchecked Sendable {
    var data = Data()
    private let lock = NSLock()
    private var stopped = false
    var cancelled: Bool { lock.withLock { stopped } }
    func cancel() { lock.withLock { stopped = true } }
}
