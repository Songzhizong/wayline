import Foundation
import WaylineDomain
import WaylineRuntimeAPI

/// Each standalone run owns one multiplexed DNS child. A separate measurement core may
/// provide its own private dial socket without publishing any live route names.
public struct DNSMeasurement: Sendable {
    let routes: DNSRoutes
    let directory: String?
    private let protectedCore: ProtectedCore?
    public let close: @Sendable () async -> Void

    init(routes: [String:String], directory: String?, version: String?,
         protectedCore: ProtectedCore?, close: @escaping @Sendable () async -> Void) {
        self.routes = DNSRoutes(names: routes, version: version)
        self.directory = directory
        self.protectedCore = protectedCore
        self.close = close
    }

    public init(liveRoutes: DNSRoutes, protectedCore: ProtectedCore? = nil) {
        self.init(routes: liveRoutes.names, directory: nil, version: liveRoutes.version, protectedCore: protectedCore, close: {})
    }

    // Only the selected outlet and its dependencies crosses the private controller socket. The
    // live tunnel supplies the interface finder and the installed DNS policy.
    public static func compiledProxies(_ input: RuntimeConfiguration, ids: Set<String>) throws -> [String:String] {
        let adapters = try MeasurementAdapters(MihomoCompiler.compile(input), includeGroups: true)
        var result = [String:String]()
        for id in ids { result[id] = try adapters.dnsPath(id) }
        return result
    }

    private static func concurrencyLimit(_ value: Int) -> Int {
        let range = KernelSettings.SpeedTest.concurrencyRange
        return min(range.upperBound, max(range.lowerBound, value))
    }

    @MainActor
    public static func runServers(_ servers: [DNSServer], concurrency: Int,
                                  probe: @MainActor @Sendable ([DNSServer]) async throws -> [DNSRecord],
                                  receive: (DNSServer, DNSRecord) -> Void) async throws {
        let limit = concurrencyLimit(concurrency)
        // Both standalone and TUN probes accept at most 32 servers per request.
        let requestLimit = 32
        for start in stride(from: 0, to: servers.count, by: limit) {
            try Task.checkCancellation()
            let batch = servers.dropFirst(start).prefix(limit)
            let rows: [DNSRecord]
            if batch.count > requestLimit {
                async let first = probe(Array(batch.prefix(requestLimit)))
                async let second = probe(Array(batch.dropFirst(requestLimit)))
                rows = try await first + second
            } else {
                rows = try await probe(Array(batch))
            }
            try Task.checkCancellation()
            for (server, row) in zip(batch, rows) { receive(server, row) }
        }
    }

    public typealias Probe = @Sendable (String, DNSRequest) async throws -> DNSResponse

    public func run(_ ids: [String], server: DNSServer, config: DNSSettings, network: DNSNetwork,
                    concurrency: Int, probe: Probe? = nil, receive: @escaping @MainActor @Sendable (String, DNSRecord?) -> Bool) async {
        let limit = Self.concurrencyLimit(concurrency)
        guard let probe else {
            let worker = DNSProcess(probeDirectory: directory, protectedCore: protectedCore)
            await worker.measure(ids, server: server, config: config, network: network,
                                 routes: routes, limit: limit, receive: receive)
            return
        }
        await withTaskGroup(of: (String, DNSRecord?).self) { group in
            var queue = ids.makeIterator()
            func schedule() {
                guard !Task.isCancelled, let id = queue.next() else { return }
                group.addTask {
                    var target = server
                    target.route = id
                    var request = DNSRequest("measure", config: config, network: network,
                                             routes: DNSRoutes(names: routes.names[id].map { [id: $0] } ?? [:], version: routes.version))
                    request.domain = "example.com"
                    request.tests = [target]
                    let row = try? await probe(id, request).records?.first
                    return (id, row?.route == id ? row : nil)
                }
            }
            for _ in 0..<min(limit, ids.count) { schedule() }
            while let (id, row) = await group.next() {
                guard !Task.isCancelled, await receive(id, row) else {
                    group.cancelAll()
                    break
                }
                schedule()
            }
        }
    }
}
