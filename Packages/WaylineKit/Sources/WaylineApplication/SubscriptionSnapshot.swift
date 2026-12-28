import Foundation
import WaylineDomain

/// A single complete batch, never a union of separately expiring delay-cache entries.
public struct SubscriptionSnapshot: Codable, Equatable, Sendable {
    public enum Outcome: Codable, Equatable, Sendable {
        case latency(Int), timeout, failure

        public var available: Bool {
            if case .latency = self { return true }
            return false
        }
    }

    public let source, version: UUID
    package let overrideDigest: Data?
    public let date: Date
    public let results: [String: Outcome]
    public var anomalies: Set<String> { Set(results.compactMap { $0.value.available ? nil : $0.key }) }

    public init?(catalog: ConfigurationCatalog, batch: [String: Outcome], date: Date) {
        let nodes = catalog.subscriptionNodes
        guard !nodes.isEmpty, nodes.count == catalog.summary.nodes, batch.count >= nodes.count else { return nil }
        var completed = [String: Outcome]()
        for node in nodes {
            guard let outcome = batch[node.id] else { return nil }
            completed[node.id] = outcome
        }
        guard completed.count == nodes.count else { return nil }
        source = catalog.id
        version = catalog.version
        overrideDigest = catalog.overrideDigest
        self.date = date
        results = completed
    }

    public func matches(_ catalog: ConfigurationCatalog) -> Bool {
        source == catalog.id && version == catalog.version && overrideDigest == catalog.overrideDigest
    }
}
