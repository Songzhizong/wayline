import Foundation

/// IDs survive edits, configuration changes and reordering. Only owned definitions contain YAML.
public struct PersonalLibrary: Codable, Sendable {
    public struct Entry: Codable, Identifiable, Sendable {
        public let id: UUID
        public var yaml: String
        public var preferences: ServerPreferences?
        public var memberSources: [UUID]?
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

        private struct Reference: Codable {
            let source: UUID
            let original: String
        }

        // Personal hops keep the original UUID representation on disk.
        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let id = try? value.decode(UUID.self) { self = .personal(id) }
            else {
                let ref = try value.decode(Reference.self)
                self = .node(ref.source, ref.original)
            }
        }

        public func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .personal(let id): try value.encode(id)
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
        /// nil inherits the global target. Kept out of the compiled proxy YAML.
        public var testAddress: String?
        public var hops: [Hop] { [relay, exit] }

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
    // Missing in existing version-one vaults.
    private var personalRules: [PersonalRule]?
    public var rules: [PersonalRule] { personalRules ?? [] }

    public func replacingRules(_ rows: [PersonalRule]) throws -> Self {
        var next = self
        next.personalRules = rows
        try next.validateRuleReferences()
        for row in rows {
            if let issue = row.issue { throw SourceIssue.invalid(issue) }
        }
        next.revision = UUID()
        return next
    }

    // Check local identity before constructing dictionaries or SwiftUI ForEach rows.
    // Upstream nodes can disappear, so those references must remain repairable.
    package func validateRuleReferences() throws {
        let ids = Set(outlets + groups.map(\.id))
        var seen = Set<UUID>()
        for row in rules {
            guard seen.insert(row.id).inserted, let exit = row.exit else { throw SourceIssue.stale }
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
        case resource(SourceChange, sources: [UUID] = [], preferences: ServerPreferences? = nil)
        case link(Link)
        case rebind(Link)
        case chain(Chain)
        case remove(UUID)
    }
}
