import Foundation
import WaylineDomain
import WaylineRuntimeAPI

/// Each worker owns one sequential DNS child. A separate measurement core may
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

    // Only the selected independent adapter crosses the private controller socket. The
    // live tunnel supplies the interface finder and the installed DNS policy.
    public static func compiledProxies(_ input: RuntimeConfiguration, ids: Set<String>) throws -> [String:String] {
        let adapters = try MeasurementAdapters(MihomoCompiler.compile(input))
        var result = [String:String]()
        for id in ids { result[id] = adapters.independent(id) }
        return result
    }

    public typealias Probe = @Sendable (String, DNSRequest) async throws -> DNSResponse

    public func run(_ ids: [String], server: DNSServer, config: DNSSettings, network: DNSNetwork,
                    probe: Probe? = nil, receive: @escaping @MainActor @Sendable (String, DNSRecord?) -> Bool) async {
        let workers = (0..<min(5, ids.count)).map { _ in
            probe == nil ? DNSProcess(probeDirectory: directory, protectedCore: protectedCore) : nil
        }
        await withTaskGroup(of: (Int, String, DNSRecord?).self) { group in
            var queue = ids.makeIterator()
            func schedule(_ slot: Int) {
                guard !Task.isCancelled, let id = queue.next() else { return }
                let worker = workers[slot]
                group.addTask {
                    var target = server
                    target.route = id
                    var request = DNSRequest("measure", config: config, network: network,
                                             routes: DNSRoutes(names: routes.names[id].map { [id: $0] } ?? [:], version: routes.version))
                    request.domain = "example.com"
                    request.tests = [target]
                    do {
                        let result: DNSResponse
                        if let probe { result = try await probe(id, request) }
                        else if let worker { result = try await worker.send(request) }
                        else { return (slot, id, nil) }
                        let row = result.records?.first
                        return (slot, id, row?.route == id ? row : nil)
                    } catch {
                        await worker?.stop()
                        return (slot, id, nil)
                    }
                }
            }
            for slot in workers.indices { schedule(slot) }
            while let (slot, id, row) = await group.next() {
                guard !Task.isCancelled else { continue }
                // The owner checks both the live graph and network snapshot
                // before publishing a result or starting another query.
                guard await receive(id, row) else {
                    group.cancelAll()
                    break
                }
                schedule(slot)
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for worker in workers { group.addTask { await worker?.stop() } }
        }
    }
}
