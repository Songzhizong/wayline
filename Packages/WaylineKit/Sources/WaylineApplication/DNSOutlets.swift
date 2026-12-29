import Foundation
import WaylineDomain

/// A route ID identifies the source and resource, even for identical display names.
public struct DNSOutlet: Identifiable, Sendable, Equatable {
    public enum Kind: Sendable { case builtIn, group, node, chain }
    public let kind: Kind
    public let id, name, sourceID, source: String
    public let region: ServerRegion
    public init(id: String, name: String, sourceID: String, source: String, region: ServerRegion, kind: Kind = .node) {
        self.kind = kind
        self.id = id
        self.name = name
        self.sourceID = sourceID
        self.source = source
        self.region = region
    }

    public var sourceTitle: String {
        if kind == .group && sourceID == "personal" { return String(localized: "个人策略组") }
        return source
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

    public static func loaded(id: String, name: String, catalogs: [ConfigurationCatalog],
                              regions: [String:ServerRegion], chains: Set<String>) -> Self {
        let group = id.hasPrefix("group:")
        let resource = group ? String(id.dropFirst("group:".count)) : id
        let source = catalogs.first { resource.hasPrefix($0.key + ":") }
        let personal = !group || resource.hasPrefix("personal:")
        let label = source?.label ?? (personal ? String(localized: "我的代理") : String(localized: "策略组"))
        return Self(id: id, name: name, sourceID: source?.key ?? (personal ? "personal" : "groups"),
                    source: label, region: group ? .unknown : regions[id] ?? .identify(name: name),
                    kind: group ? .group : chains.contains(id) ? .chain : .node)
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
            rows.append(Self.loaded(id: id, name: name, catalogs: catalogs, regions: regions, chains: chains))
        }
        return rows.sorted { a, b in
            if a.sourceID != b.sourceID {
                if a.sourceID == "personal" || b.sourceID == "personal" { return a.sourceID == "personal" }
                return a.source == b.source ? a.sourceID < b.sourceID : a.source.localizedStandardCompare(b.source) == .orderedAscending
            }
            return a.name == b.name ? a.id < b.id : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

public struct DNSOutletFilter: Sendable, Equatable {
    public var kind: DNSOutlet.Kind?
    public var sources = Set<String>()
    public var regions = Set<String>()
    public var favoritesOnly = false
    public var search = ""
    public init() {}

    public func matches(_ rows: [DNSOutlet], favorites: Set<String>) -> [DNSOutlet] {
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter {
            (kind == nil || kind == $0.kind) &&
            (sources.isEmpty || sources.contains($0.sourceID)) &&
            (regions.isEmpty || ($0.kind != .builtIn && regions.contains($0.regionID))) &&
            (!favoritesOnly || favorites.contains($0.id)) &&
            (text.isEmpty || $0.name.localizedCaseInsensitiveContains(text) || $0.source.localizedCaseInsensitiveContains(text) ||
             $0.sourceTitle.localizedCaseInsensitiveContains(text))
        }
    }

    public mutating func reconcile(_ rows: [DNSOutlet]) {
        sources.formIntersection(rows.map(\.sourceID))
        regions.formIntersection(rows.filter { $0.kind != .builtIn }.map(\.regionID))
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
