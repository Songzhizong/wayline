import Foundation
import WaylineDomain

/// Keys are scoped to one immutable original document. They never address merged editor rows.
public struct SubscriptionResources: Sendable {
    public struct Key: Hashable, Sendable {
        public let kind: ResourceKind
        public let index: Int
        public init(_ kind: ResourceKind, _ index: Int) {
            self.kind = kind
            self.index = index
        }
    }

    public struct Filter: Equatable, Sendable {
        public var query = ""
        public var types = Set<String>()
        public var behaviors = Set<String>()
        public var referenced: Bool?
        public var referringRules: Set<Int>?
        public init() {}
    }

    public static let pageSize = 100
    public let document: SourceDocument
    public private(set) var fallback: Key?
    private var incoming = [Key: [Key]]()
    private var outgoing = [Key: [Key]]()
    private var otherUses = [Key: [String]]()
    private var tokens = [String: Key]()
    private var outbounds = [Data: Key]()
    private var pools = [Data: Key]()

    public init(_ original: SourceDocument) async throws {
        guard original.isOriginalSnapshot else { throw SourceIssue.stale }
        document = original
        for kind in ResourceKind.allCases where kind != .rules {
            for row in original[kind] {
                try Task.checkCancellation()
                let target = Key(kind, row.id)
                let name = Data(row.key(kind).utf8)
                if kind == .proxyProviders { pools[name] = target }
                if !kind.isProvider { outbounds[name] = target }
                let token = ConfigurationCatalog.identity(original, row, kind)
                tokens[kind == .groups ? "group:" + token : token] = target
                // Repeated predicates in one rule have one navigable owner. A dynamic
                // include-all is not an explicit use of each individual provider.
                var seen = Set<Key>()
                for use in original.references[kind]?[row.id] ?? [] where !use.inactive {
                    guard let owner = use.owner, let index = use.index, original[owner].indices.contains(index) else {
                        otherUses[target, default: []].append(use.location)
                        continue
                    }
                    let key = Key(owner, index)
                    guard seen.insert(key).inserted else { continue }
                    incoming[target, default: []].append(key)
                    outgoing[key, default: []].append(target)
                }
            }
        }
        if let tail = original[.rules].first(where: { $0.type == "MATCH" || $0.type == "FINAL" }) {
            fallback = outgoing[Key(.rules, tail.id)]?.first { $0.kind == .groups }
        }
    }

    public subscript(_ key: Key) -> SourceRow { document[key.kind][key.index] }
    public func references(_ key: Key) -> [Key] { incoming[key] ?? [] }
    public func targets(_ key: Key) -> [Key] { outgoing[key] ?? [] }
    public func otherReferences(_ key: Key) -> [String] { otherUses[key] ?? [] }
    public func count(_ key: Key) -> Int { references(key).count + otherReferences(key).count }
    public func resource(token: String) -> Key? { tokens[token] }
    /// Rule ordinals only identify rows in the version that produced this event.
    public func current(_ item: SubscriptionChange.Item, kind: ResourceKind, version: UUID?) -> Key? {
        if kind == .rules {
            guard version == document.version, let position = item.after, position > 0,
                  position <= document[.rules].count else { return nil }
            return Key(.rules, position - 1)
        }
        guard let key = resource(token: (kind == .groups ? "group:" : "") + item.id),
              key.kind == kind else { return nil }
        return key
    }

    public func outbound(_ name: String) -> Key? { outbounds[Data(name.utf8)] }
    public func pool(_ name: String) -> Key? { pools[Data(name.utf8)] }
    public func adjustment(_ row: SourceRow, in catalog: ConfigurationCatalog?) -> MemberSettings? {
        guard let catalog, catalog.id == document.id, catalog.version == document.version else { return nil }
        return catalog.savedLinks.groups[exact: row.key(.groups)]
    }

    public func rows(_ kind: ResourceKind, filter: Filter, byReferences descending: Bool? = nil) async throws -> [Int] {
        let words = filter.query.split(whereSeparator: \.isWhitespace).map(String.init)
        var indices = [Int]()
        for row in document[kind] {
            if row.id.isMultiple(of: 256) { try Task.checkCancellation() }
            if kind == .rules, let scope = filter.referringRules, !scope.contains(row.id) { continue }
            if !filter.types.isEmpty && !filter.types.contains(row.displayType(kind)) { continue }
            if !filter.behaviors.isEmpty && !filter.behaviors.contains(row.values["behavior"] ?? "") { continue }
            if let referenced = filter.referenced, referenced != (count(Key(kind, row.id)) > 0) { continue }
            if !words.isEmpty {
                var text = [row.title, row.displayType(kind), row.detail]
                if kind == .groups {
                    for field in ["proxies", "use"] {
                        text += GroupSettings.list(row.values[field]).filter { !document.hidesName($0) }
                    }
                    text.append(GroupSettings.labels[row.type] ?? "")
                }
                if kind == .rules { text.append(String(row.id + 1)) }
                if kind == .nodes { text += [document.displayServer(row), row.displayPort] }
                guard words.allSatisfy({ word in text.contains { $0.localizedCaseInsensitiveContains(word) } }) else { continue }
            }
            indices.append(row.id)
        }
        if let descending, kind != .rules {
            indices.sort {
                let a = count(Key(kind, $0)), b = count(Key(kind, $1))
                return a == b ? $0 < $1 : descending ? a > b : a < b
            }
        }
        return indices
    }
}

/// One immutable source per visible workspace. A tab or sheet can stop waiting
/// without cancelling another consumer of the same version.
@MainActor public final class SubscriptionContent {
    private var current: (id: UUID, version: UUID, task: Task<SubscriptionResources, Error>)?

    public init() {}

    public func clear() {
        current?.task.cancel()
        current = nil
    }

    public func load(_ item: Subscription, in store: SubscriptionStore) async throws -> SubscriptionResources {
        try Task.checkCancellation()
        guard let version = item.cacheID else { throw Subscription.Failure.storage }
        let task: Task<SubscriptionResources, Error>
        if let current, current.id == item.id, current.version == version {
            task = current.task
        } else {
            clear()
            task = Task {
                let document = try await store.originalDocument(for: item)
                return try await SubscriptionResources(document)
            }
            current = (item.id, version, task)
        }
        let result = await task.result
        if case .failure = result, current?.task == task { current = nil }
        try Task.checkCancellation()
        guard !store.loadFailed, store.items.contains(where: { $0.id == item.id && $0.cacheID == version }) else {
            throw SourceIssue.stale
        }
        return try result.get()
    }
}
