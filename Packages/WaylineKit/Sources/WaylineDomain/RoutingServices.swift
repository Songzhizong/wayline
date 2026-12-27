import Foundation
import CryptoKit

public struct RoutingService: Codable, Identifiable, Sendable, Equatable {
    public enum Category: String, Codable, CaseIterable, Sendable {
        case ai, media, social, developer, games, productivity
    }
    public let id, name, zh, en, icon, color: String
    public let aliases: [String]
    public let category: Category

    public func matches(_ query: String) -> Bool {
        ([name, id] + aliases).contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

extension RoutingAddress {
    public func matches(_ query: String) -> Bool {
        let target = query.hasSuffix(".") ? String(query.dropLast()) : query
        if target.isEmpty { return true }
        if target.contains(".") || target.contains(":") {
            return RuleCoverage.includes(target, in: [text])
        }
        return value.localizedCaseInsensitiveContains(target)
    }

    public var section: Int {
        switch type {
        case .domain: 0
        case .domainSuffix: 1
        case .subdomains: 2
        case .ip: 3
        case .cidr: value.contains(":") ? 5 : 4
        }
    }

    public static func clipboard(_ rows: [Self]) -> String {
        var seen = Set<String>()
        return rows.sorted { $0.section < $1.section }
            .flatMap { $0.type == .domainSuffix ? [$0.value, "*." + $0.value] : [$0.text] }
            .filter { seen.insert($0).inserted }.joined(separator: "\n")
    }
}

/// Metadata is optional for pre-catalog v3 snapshots. The official revision is
/// independent of the effective revision when restoring individual services.
public struct RoutingServices: Sendable, Codable {
    public let revision: UUID?
    public let entries: [String: [RoutingAddress]]
    public private(set) var catalog: [RoutingService] = []
    public private(set) var published: Int?
    public private(set) var official: UUID?
    public private(set) var restored: [String: UUID] = [:]
    public private(set) var retired: Set<String> = []

    public func service(_ id: String) -> RoutingService? { catalog.first { $0.id == id } }
    public func name(_ id: String) -> String { service(id)?.name ?? id }

    package init() {
        revision = nil
        entries = [:]
    }

    package init(entries: [String: [RoutingAddress]]) throws {
        guard entries.allSatisfy({ Self.validID($0.key) && !$0.value.isEmpty }) else { throw SourceIssue.stale }
        revision = entries.isEmpty ? nil : UUID()
        self.entries = entries
    }

    private init(revision: UUID?, entries: [String: [RoutingAddress]]) {
        self.revision = revision
        self.entries = entries
    }

    package func snapshot(for ids: Set<String>) -> Self? {
        guard let revision else { return nil }
        let selected = entries.filter { ids.contains($0.key) }
        guard !selected.isEmpty else { return nil }
        var copy = Self(revision: revision, entries: selected)
        copy.catalog = catalog.filter { ids.contains($0.id) }
        return copy
    }

    package func restoring(_ backup: Self, ids: Set<String>, preferBackup: Bool) throws -> Self {
        let selected = backup.entries.filter { ids.contains($0.key) && (preferBackup || !contains($0.key)) }
        guard !selected.isEmpty else { return self }
        let combined = entries.merging(selected) { _, new in new }
        var result = Self(revision: combined == entries ? revision : UUID(), entries: combined)
        result.official = official
        result.published = published
        result.catalog = catalog + backup.catalog.filter { !contains($0.id) && selected[$0.id] != nil }
        result.retired = retired.union(selected.keys.filter { !contains($0) })
        result.restored = restored
        for id in selected.keys { result.restored[id] = backup.revision }
        return result
    }

    /// Older v3 clients persisted a subset with no official package metadata.
    /// Overlay it once so an upgrade still has a complete offline catalog.
    package func upgrading(with bundled: Self) -> Self {
        let combined = bundled.entries.merging(entries) { _, local in local }
        // The same legacy subset and bundle must give a stable revision across reads.
        var effective = revision
        if combined != entries, let revision, let base = bundled.revision {
            let hash = SHA256.hash(data: Data((revision.uuidString + base.uuidString).utf8))
            effective = hash.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        }
        var result = Self(revision: effective, entries: combined)
        result.official = bundled.revision
        result.published = bundled.published
        result.catalog = bundled.catalog + catalog.filter { !bundled.contains($0.id) }
        result.retired = Set(entries.keys.filter { !bundled.contains($0) })
        result.restored = Dictionary(uniqueKeysWithValues: entries.keys.compactMap { id in
            revision.map { (id, $0) }
        })
        return result
    }

    package func adopting(_ release: Self) -> Self {
        let removed = entries.filter { !release.contains($0.key) }
        let combined = release.entries.merging(removed) { old, _ in old }
        var result = Self(revision: combined == entries ? revision : UUID(), entries: combined)
        result.catalog = release.catalog + catalog.filter { removed[$0.id] != nil }
        result.retired = Set(removed.keys)
        result.restored = restored.filter { removed[$0.key] != nil }
        result.official = release.revision
        result.published = release.published
        return result
    }

    private struct SnapshotEntry: Decodable {
        let rows: [RoutingAddress]?
        init(from decoder: Decoder) throws {
            rows = try? [RoutingAddress](from: decoder)
        }
    }

    private static func checksum(_ id: String, _ addresses: [RoutingAddress]) -> Data {
        Data(SHA256.hash(data: Data(([id] + addresses.map(\.text)).joined(separator: "\n").utf8)))
    }

    package struct Snapshot: Codable, Sendable {
        package let services: RoutingServices
        package init(_ services: RoutingServices) { self.services = services }
        public init(from decoder: Decoder) {
            services = (try? RoutingServices.readSnapshot(decoder)) ?? RoutingServices()
        }
        public func encode(to encoder: Encoder) throws { try services.encode(to: encoder) }
    }

    private struct SnapshotCheck: Decodable {
        let digest: String?
        init(from decoder: Decoder) { digest = try? String(from: decoder) }
    }

    // A malformed service cannot make a whole user backup unrestorable. Never
    // accept a partial address list, or treat a snapshot as an official release.
    private static func readSnapshot(_ decoder: Decoder) throws -> Self {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard (try? fields.decode(Int.self, forKey: .version)) == 1,
              let revision = try? fields.decode(UUID.self, forKey: .revision),
              let values = try? fields.decode([String: SnapshotEntry].self, forKey: .entries) else { return Self() }
        let checks = try? fields.decode([String: SnapshotCheck].self, forKey: .checks)
        var valid = [String: [RoutingAddress]]()
        for (id, entry) in values {
            guard validID(id), let rows = entry.rows, !rows.isEmpty, Set(rows).count == rows.count,
                  !fields.contains(.checks) || checks?[id]?.digest == checksum(id, rows).base64EncodedString() else { continue }
            valid[id] = rows
        }
        var result = Self(revision: valid.isEmpty ? nil : revision, entries: valid)
        let metadata = (try? fields.decode([RoutingService].self, forKey: .catalog)) ?? []
        var seen = Set<String>()
        result.catalog = metadata.filter {
            valid[$0.id] != nil && validID($0.icon) && !$0.name.isEmpty && !$0.zh.isEmpty && !$0.en.isEmpty && seen.insert($0.id).inserted
        }
        return result
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard try fields.decode(Int.self, forKey: .version) == 1 else { throw SourceIssue.stale }
        revision = try fields.decodeIfPresent(UUID.self, forKey: .revision)
        entries = try fields.decode([String: [RoutingAddress]].self, forKey: .entries)
        catalog = try fields.decodeIfPresent([RoutingService].self, forKey: .catalog) ?? []
        published = try fields.decodeIfPresent(Int.self, forKey: .published)
        official = try fields.decodeIfPresent(UUID.self, forKey: .official) ?? (published == nil ? nil : revision)
        restored = try fields.decodeIfPresent([String: UUID].self, forKey: .restored) ?? [:]
        retired = try fields.decodeIfPresent(Set<String>.self, forKey: .retired) ?? []
        if fields.contains(.checks) {
            let checks = try fields.decode([String: Data].self, forKey: .checks)
            guard checks.count == entries.count,
                  entries.allSatisfy({ checks[$0.key] == Self.checksum($0.key, $0.value) }) else { throw SourceIssue.stale }
        }
        guard (revision == nil) == entries.isEmpty,
              entries.allSatisfy({ Self.validID($0.key) && !$0.value.isEmpty && Set($0.value).count == $0.value.count }),
              Set(catalog.map(\.id)).count == catalog.count,
              catalog.allSatisfy({ entries[$0.id] != nil && Self.validID($0.icon) &&
                  !$0.name.isEmpty && !$0.zh.isEmpty && !$0.en.isEmpty }),
              retired.isSubset(of: entries.keys), Set(restored.keys).isSubset(of: entries.keys),
              published == nil || Set(catalog.map(\.id)).union(retired) == Set(entries.keys)
        else { throw SourceIssue.stale }
    }

    private enum CodingKeys: String, CodingKey {
        case version, revision, entries, catalog, published, official, restored, retired, checks
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(1, forKey: .version)
        try fields.encodeIfPresent(revision, forKey: .revision)
        try fields.encode(entries, forKey: .entries)
        let checks = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, Self.checksum($0.key, $0.value)) })
        try fields.encode(checks, forKey: .checks)
        if !catalog.isEmpty { try fields.encode(catalog, forKey: .catalog) }
        try fields.encodeIfPresent(published, forKey: .published)
        try fields.encodeIfPresent(official, forKey: .official)
        if !retired.isEmpty { try fields.encode(retired, forKey: .retired) }
        if !restored.isEmpty { try fields.encode(restored, forKey: .restored) }
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    public func resolving(_ row: PersonalRule) -> PersonalRule {
        var rule = row
        if row.isGroup {
            rule.members = row.members.map(resolving)
            return rule
        }
        guard let ids = row.serviceIDs, !ids.isEmpty else { return rule }
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        rule.serviceIDs = unique
        let values = unique.compactMap { entries[$0] }
        rule.serviceAddresses = values.count == unique.count ? values.flatMap { $0.map(\.text) } : nil
        return rule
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

extension PersonalRule {
    public var pureServiceIDs: Set<String> {
        Set(members.compactMap { member in
            guard member.serviceIDs?.count == 1, member.addresses.isEmpty,
                  member.excludedAddresses?.isEmpty != false, member.applications.isEmpty,
                  member.ports.isEmpty, member.transport == .any else { return nil }
            return member.serviceIDs?.first
        })
    }

    public mutating func appendServices(_ ids: [String], from catalog: RoutingServices) throws {
        guard isGroup else { throw SourceIssue.stale }
        var seen = pureServiceIDs
        let additions = try ids.filter { seen.insert($0).inserted }.map { id in
            guard catalog.contains(id), !catalog.retired.contains(id) else { throw SourceIssue.stale }
            var member = Self()
            member.name = catalog.name(id)
            member.serviceIDs = [id]
            return catalog.resolving(member)
        }
        members += additions
    }
}
