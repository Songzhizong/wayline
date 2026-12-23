import Foundation
import WaylineDomain

/// A route ID identifies the source and resource, even for identical display names.
public struct DNSOutlet: Identifiable, Sendable, Equatable {
    public let id, name, sourceID, source: String
    public let region: ServerRegion
    public init(id: String, name: String, sourceID: String, source: String, region: ServerRegion) {
        self.id = id
        self.name = name
        self.sourceID = sourceID
        self.source = source
        self.region = region
    }

    public var regionID: String {
        switch region {
        case .country(let code): code
        case .local: "local"
        case .unknown: "unknown"
        }
    }

    public static func independent(_ ids: Set<String>, in catalogs: [ConfigurationCatalog]) -> Set<String> {
        guard !ids.isEmpty else { return [] }
        return Set(ids.filter { id in
            catalogs.contains { !$0.blocked && $0.node(id: id) != nil }
        })
    }

    public static func candidates(in catalogs: [ConfigurationCatalog], loaded: [String:String],
                                  regions: [String:ServerRegion], chains: Set<String>) -> [Self] {
        var rows = [Self]()
        var seen = Set<String>()
        for source in catalogs where !source.blocked {
            for node in source.nodes where seen.insert(node.id).inserted {
                rows.append(Self(id: node.id, name: node.name, sourceID: source.key, source: source.label,
                                 region: regions[node.id] ?? .identify(name: node.name)))
            }
        }
        for (id, name) in loaded where seen.insert(id).inserted {
            let group = id.hasPrefix("group:")
            let source = catalogs.first { id.hasPrefix($0.key + ":") }
            let label: String
            let key: String
            if let source {
                label = source.label
                key = source.key
            } else if group {
                label = String(localized: "策略组")
                key = "groups"
            } else if chains.contains(id) {
                label = String(localized: "代理链")
                key = "chains"
            } else {
                label = String(localized: "我的代理")
                key = "personal"
            }
            rows.append(Self(id: id, name: name, sourceID: key, source: label,
                             region: group ? .unknown : regions[id] ?? .identify(name: name)))
        }
        return rows.sorted { a, b in
            if a.sourceID != b.sourceID {
                return a.source == b.source ? a.sourceID < b.sourceID : a.source.localizedStandardCompare(b.source) == .orderedAscending
            }
            return a.name == b.name ? a.id < b.id : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

public struct DNSOutletFilter: Sendable, Equatable {
    public var sources = Set<String>()
    public var regions = Set<String>()
    public var favoritesOnly = false
    public var search = ""
    public init() {}

    public func matches(_ rows: [DNSOutlet], favorites: Set<String>) -> [DNSOutlet] {
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter {
            (sources.isEmpty || sources.contains($0.sourceID)) &&
            (regions.isEmpty || regions.contains($0.regionID)) &&
            (!favoritesOnly || favorites.contains($0.id)) &&
            (text.isEmpty || $0.name.localizedCaseInsensitiveContains(text) || $0.source.localizedCaseInsensitiveContains(text))
        }
    }

    public mutating func reconcile(_ rows: [DNSOutlet]) {
        sources.formIntersection(rows.map(\.sourceID))
        regions.formIntersection(rows.map(\.regionID))
    }
}

/// Equal measurements retain their source order. A missing reply never
/// outranks a successful query, even with descending latency.
public enum DNSOutletOrder: Sendable {
    case original, fastestFirst, slowestFirst

    public mutating func beginMeasurement() {
        if self == .original { self = .fastestFirst }
    }

    public mutating func toggle() {
        self = self == .fastestFirst ? .slowestFirst : .fastestFirst
    }

    public func sorted(_ rows: [DNSOutlet], latency: (String) -> Int?) -> [DNSOutlet] {
        guard self != .original else { return rows }
        var measured = [(row: DNSOutlet, ms: Int)]()
        var remaining = [DNSOutlet]()
        for row in rows {
            if let ms = latency(row.id) { measured.append((row, ms)) }
            else { remaining.append(row) }
        }
        measured.sort { self == .fastestFirst ? $0.ms < $1.ms : $0.ms > $1.ms }
        return measured.map(\.row) + remaining
    }
}
