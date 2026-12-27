import Foundation

/// One immutable effective address set per service. Missing IDs stay on the user rule.
public struct RoutingServices: Sendable, Codable {
    public let revision: UUID?
    package let entries: [String: [RoutingAddress]]

    package init() {
        revision = nil
        entries = [:]
    }

    package init(entries: [String: [RoutingAddress]]) throws {
        guard entries.allSatisfy({ Self.validID($0.key) && !$0.value.isEmpty }) else { throw SourceIssue.stale }
        revision = entries.isEmpty ? nil : UUID()
        self.entries = entries
    }

    private init(revision: UUID, entries: [String: [RoutingAddress]]) {
        self.revision = revision
        self.entries = entries
    }

    package func snapshot(for ids: Set<String>) -> Self? {
        guard let revision else { return nil }
        let selected = entries.filter { ids.contains($0.key) }
        return selected.isEmpty ? nil : Self(revision: revision, entries: selected)
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard try fields.decode(Int.self, forKey: .version) == 1 else { throw SourceIssue.stale }
        revision = try fields.decodeIfPresent(UUID.self, forKey: .revision)
        entries = try fields.decode([String: [RoutingAddress]].self, forKey: .entries)
        guard (revision == nil) == entries.isEmpty,
              entries.allSatisfy({ Self.validID($0.key) && !$0.value.isEmpty }) else { throw SourceIssue.stale }
    }

    private enum CodingKeys: String, CodingKey { case version, revision, entries }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(1, forKey: .version)
        try fields.encodeIfPresent(revision, forKey: .revision)
        try fields.encode(entries, forKey: .entries)
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    public func resolving(_ row: PersonalRule) -> PersonalRule {
        var rule = row
        guard let ids = row.serviceIDs, !ids.isEmpty else { return rule }
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        rule.serviceIDs = unique
        let values = unique.compactMap { entries[$0] }
        rule.serviceAddresses = values.count == unique.count ? values.flatMap { $0.map(\.text) } : nil
        return rule
    }

    func binding(_ rows: [PersonalRule]) -> [PersonalRule] {
        rows.map { row in
            guard row.isGroup else { return resolving(row) }
            var rule = row
            rule.members = binding(row.members)
            return rule
        }
    }

    public func contains(_ id: String) -> Bool { entries[id] != nil }
}

extension PersonalLibrary {
    package var referencedServiceIDs: Set<String> { Set(rules.resolvedRules.flatMap { $0.serviceIDs ?? [] }) }

    public func missingServices(in catalog: RoutingServices) -> [String] {
        rules.resolvedRules.compactMap { rule in
            let missing = (rule.serviceIDs ?? []).filter { !catalog.contains($0) }
            return missing.isEmpty ? nil : rule.name + " · " + missing.joined(separator: ", ")
        }
    }
}
