import WaylineDomain

public protocol FavoriteRepository: Sendable {
    func load() async throws -> Set<String>
    func save(_ ids: Set<String>) async throws
}

public protocol ProxyEngine: Sendable {
    func latencyMilliseconds(for node: ProxyNode) async throws -> Int?
}

public struct NodeService: Sendable {
    public let nodes: [ProxyNode]
    private let repository: any FavoriteRepository
    private let engine: any ProxyEngine

    public init(nodes: [ProxyNode], repository: any FavoriteRepository, engine: any ProxyEngine) {
        self.nodes = nodes
        self.repository = repository
        self.engine = engine
    }

    public func favorites() async throws -> Set<String> {
        try await repository.load()
    }

    public func toggling(_ node: ProxyNode, in favorites: Set<String>) async throws -> Set<String> {
        try await toggling(node.id, in: favorites)
    }

    // A favorite can outlive its subscription node.
    public func toggling(_ id: String, in favorites: Set<String>) async throws -> Set<String> {
        let updated = favorites.symmetricDifference([id])
        try await repository.save(updated)
        return updated
    }

    public func latency(for node: ProxyNode) async throws -> Int? {
        try await engine.latencyMilliseconds(for: node)
    }
}

/// Native delay and one-shot hop diagnostics are independent samples.
public struct ChainMeasurement: Sendable {
    public enum Kind: Sendable { case latency, hops }
    public let relayMS, exitMS, responseMS: Int?
    public let timedOut: Bool
    /// Full HEAD response times keyed by the configured relay identity.
    public let responses: [String: Int]

    public init(relayMS: Int?, exitMS: Int?, responseMS: Int?, timedOut: Bool = false, responses: [String: Int] = [:]) {
        self.responses = responses
        self.relayMS = relayMS
        self.exitMS = exitMS
        self.responseMS = responseMS
        self.timedOut = timedOut
    }
}

/// A single batch can own a temporary, listener-free core. Always close it
/// after the last request has drained, including cancellation.
public struct NodeMeasurement: Sendable {
    public let latency: @Sendable (ProxyNode) async throws -> Int?
    public let connection: @Sendable (ServerEndpoint) async throws -> ServerProbe
    public let custom: (@Sendable (ProxyNode, String) async throws -> Int?)?
    public let chain: (@Sendable (ProxyNode, String, ChainMeasurement.Kind) async throws -> ChainMeasurement)?
    /// Explicit fixed paths in a standalone measurement core.
    public typealias ServiceCheck = @Sendable (String, ServiceTarget) async throws -> ServiceResult
    public let service: ServiceCheck?
    public let close: @Sendable () async -> Void

    public init(latency: @escaping @Sendable (ProxyNode) async throws -> Int?,
                connection: @escaping @Sendable (ServerEndpoint) async throws -> ServerProbe = { _ in ServerProbe(.notRun) },
                custom: (@Sendable (ProxyNode, String) async throws -> Int?)? = nil,
                chain: (@Sendable (ProxyNode, String, ChainMeasurement.Kind) async throws -> ChainMeasurement)? = nil,
                service: ServiceCheck? = nil,
                close: @escaping @Sendable () async -> Void = {}) {
        self.latency = latency
        self.connection = connection
        self.custom = custom
        self.chain = chain
        self.service = service
        self.close = close
    }
}
