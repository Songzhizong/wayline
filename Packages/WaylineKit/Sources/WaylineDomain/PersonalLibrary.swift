import Foundation

/// IDs survive edits, configuration changes and reordering. Only owned definitions contain YAML.
public struct PersonalLibrary: Codable, Sendable {
    /// Only the source identity and original name are stored. The qualified name
    /// keeps ordering and default-selected unambiguous in the group's YAML.
    public struct GroupNode: Codable, Hashable, Sendable {
        public let source: UUID
        public let original: String
        public var key: String { source.uuidString + ":" + original }

        public init(source: UUID, original: String) {
            self.source = source
            self.original = original
        }
    }

    public var groupNodes: [GroupNode] { groups.flatMap { $0.memberNodes ?? [] } }

    public struct Entry: Codable, Identifiable, Sendable {
        public let id: UUID
        public var yaml: String
        public var preferences: ServerPreferences?
        public var memberSources: [UUID]?
        /// Absent on legacy groups. Explicit YAML URLs take priority.
        public var followGlobalTest: Bool?
        public var memberNodes: [GroupNode]?
        public init(id: UUID = UUID(), yaml: String) { self.id = id; self.yaml = yaml }
    }

    public struct Link: Codable, Identifiable, Sendable {
        public let id: UUID
        public let source: UUID
        public let original: String
        public var preferences: ServerPreferences?
        public let name: String
        public init(id: UUID = UUID(), source: UUID, original: String, name: String) {
            self.id = id
            self.source = source
            self.original = original
            self.name = name
        }
    }

    public enum Hop: Codable, Hashable, Sendable {
        case personal(UUID)
        case node(UUID, String)
        case group(String)

        public var groupID: String? {
            if case .group(let id) = self { return id }
            return nil
        }

        public var sourceID: UUID? {
            switch self {
            case .node(let id, _): id
            case .group(let key): UUID(uuidString: String(key.prefix { $0 != ":" }))
            case .personal: nil
            }
        }

        private struct GroupReference: Codable { let group: String }

        private struct Reference: Codable {
            let source: UUID
            let original: String
        }

        // Personal hops keep the original UUID representation on disk.
        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let id = try? value.decode(UUID.self) { self = .personal(id) }
            else if let ref = try? value.decode(GroupReference.self) { self = .group(ref.group) }
            else {
                let ref = try value.decode(Reference.self)
                self = .node(ref.source, ref.original)
            }
        }

        public func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .personal(let id): try value.encode(id)
            case .group(let id): try value.encode(GroupReference(group: id))
            case .node(let source, let name): try value.encode(Reference(source: source, original: name))
            }
        }
    }

    public func resolvedHop(_ hop: Hop) -> Hop {
        guard case .personal(let id) = hop, let link = links.first(where: { $0.id == id }) else { return hop }
        return .node(link.source, link.original)
    }

    public struct Chain: Codable, Identifiable, Sendable {
        public let id: UUID
        public var name: String
        public var relay: Hop
        public var exit: Hop
        public enum Mode: String, Codable, CaseIterable, Sendable {
            case fixed, fallback, automatic = "url-test"
        }
        // Keep the original single-hop encoding for fixed chains.
        private var strategy: Mode?
        private var additionalRelays: [Hop]?
        public var mode: Mode { strategy ?? .fixed }
        public var relays: [Hop] { [relay] + (additionalRelays ?? []) }
        public mutating func configure(_ mode: Mode, additional: [Hop]) {
            strategy = mode == .fixed ? nil : mode
            additionalRelays = additional.isEmpty ? nil : additional
        }

        /// nil inherits the global target for both manual and native checks.
        public var testAddress: String?
        public var hops: [Hop] { relays + [exit] }

        public init(id: UUID = UUID(), name: String, relay: UUID, exit: UUID) {
            self.init(id: id, name: name, relay: .personal(relay), exit: .personal(exit))
        }

        public init(id: UUID = UUID(), name: String, relay: Hop, exit: Hop) {
            self.id = id
            self.name = name
            self.relay = relay
            self.exit = exit
        }
    }

    public var version = 1
    public var revision = UUID()
    public private(set) var ruleSet = PersonalRuleSet()
    public var rules: [PersonalRule] { ruleSet.rules }

    /// The built-in row exists before the first write without changing the on-disk
    /// revision or making a new library appear to contain user data.
    public var editableRules: [PersonalRule] {
        // PersonalRuleSet puts a valid built-in blocklist first, including on decode.
        if rules.first?.supportsQuickBlock == true { return rules }
        return [.defaultBlocklist] + rules
    }

    public private(set) var services = RoutingServices()
    package var archiveStoreID: UUID?
    public package(set) var isInitialRuleSet = false

    // Only portable v4 archives embed the same document as the v3 disk store.
    private enum Keys: String, CodingKey {
        case version, revision, servers, links, chains, groups, personalRules, ruleRevision, routingRules
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        version = try fields.decode(Int.self, forKey: .version)
        revision = try fields.decode(UUID.self, forKey: .revision)
        servers = try fields.decode([Entry].self, forKey: .servers)
        links = try fields.decode([Link].self, forKey: .links)
        chains = try fields.decode([Chain].self, forKey: .chains)
        groups = try fields.decode([Entry].self, forKey: .groups)
        if fields.contains(.routingRules) {
            guard !fields.contains(.personalRules), !fields.contains(.ruleRevision) else { throw SourceIssue.stale }
            let document = try fields.decode(RoutingRuleDocument.self, forKey: .routingRules)
            ruleSet = document.set
            archiveStoreID = document.storeID
            return
        }
        ruleSet = try PersonalRuleSet(revision: fields.decodeIfPresent(UUID.self, forKey: .ruleRevision) ?? revision,
                                      rules: fields.decodeIfPresent([PersonalRule].self, forKey: .personalRules) ?? [])
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(version, forKey: .version)
        try fields.encode(revision, forKey: .revision)
        try fields.encode(servers, forKey: .servers)
        try fields.encode(links, forKey: .links)
        try fields.encode(chains, forKey: .chains)
        try fields.encode(groups, forKey: .groups)
        if let archiveStoreID {
            try fields.encode(RoutingRuleDocument(ruleSet, id: archiveStoreID), forKey: .routingRules)
            return
        }
        if ruleSet.revision != revision { try fields.encode(ruleSet.revision, forKey: .ruleRevision) }
        try fields.encode(rules, forKey: .personalRules)
    }

    package func attaching(_ set: PersonalRuleSet) throws -> Self {
        guard set.version == 1 else { throw SourceIssue.stale }
        var next = self
        next.ruleSet = set
        try next.validateRuleReferences()
        return next
    }

    public func binding(_ catalog: RoutingServices) -> Self {
        var next = self
        next.services = catalog
        if !ruleSet.rules.isEmpty {
            next.ruleSet = PersonalRuleSet(revision: ruleSet.revision, rules: rules.map(catalog.resolving))
        }
        return next
    }

    public func replacingRules(_ rows: [PersonalRule]) throws -> Self {
        var next = try attaching(ruleSet.replacing(rows.map(services.resolving)))
        next.isInitialRuleSet = false
        return next
    }

    // Check local identity before constructing dictionaries or SwiftUI ForEach rows.
    // Upstream nodes can disappear, so those references must remain repairable.
    package func validateRuleReferences() throws {
        let ids = Set(outlets + groups.map(\.id))
        var seen = Set<UUID>()
        for row in rules {
            guard !row.hasCustomExit, seen.insert(row.id).inserted, let exit = row.exit, row.issue == nil else { throw SourceIssue.stale }
            if row.isGroup {
                for member in row.members {
                    guard seen.insert(member.id).inserted else { throw SourceIssue.stale }
                    if case .personal(let id) = member.exit, !ids.contains(id) { throw SourceIssue.stale }
                }
            }
            if case .personal(let id) = exit, !ids.contains(id) { throw SourceIssue.stale }
        }
    }

    public var servers: [Entry] = []
    public var links: [Link] = []
    public var chains: [Chain] = []
    public var groups: [Entry] = []
    public init() {}

    public var endpoints: [UUID] { servers.map(\.id) + links.map(\.id) }
    public var outlets: [UUID] { endpoints + chains.map(\.id) }
    public static func key(_ id: UUID) -> String { "personal:" + id.uuidString }

    public enum Change: Sendable {
        case resource(SourceChange, sources: [UUID] = [], preferences: ServerPreferences? = nil, nodes: [GroupNode] = [], followGlobalTest: Bool? = nil)
        case link(Link)
        case rebind(Link)
        case chain(Chain)
        case remove(UUID)
    }
}
