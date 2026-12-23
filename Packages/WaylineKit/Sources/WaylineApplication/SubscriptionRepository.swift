import Foundation
import WaylineDomain

/// The source revision checked while preparing an edit or refresh. No source content crosses the commit boundary.
public struct SourceRevision: Sendable {
    package let id, version: UUID
    package let overrideDigest: Data?

    package init(id: UUID, version: UUID, overrideDigest: Data?) {
        self.id = id
        self.version = version
        self.overrideDigest = overrideDigest
    }

    package init(_ document: SourceDocument) {
        self.init(id: document.id, version: document.version, overrideDigest: document.overrideDigest)
    }
}

public struct SubscriptionDownload: Sendable {
    package var removedResources = Set<String>()
    package var removedNodeNames = Set<String>()
    package var baseRevision: SourceRevision?
    public let result: Subscription.Update.Result
    public var usage: Subscription.Usage?
    public var expiry: Date?
    public var targetKindChanged = false
    public let title: String?
    public var content: Data?

    public init(_ result: Subscription.Update.Result, usage: Subscription.Usage? = nil,
                expiry: Date? = nil, title: String? = nil, content: Data? = nil) {
        self.result = result
        self.title = title
        self.usage = usage
        self.expiry = expiry
        self.content = content
    }
}

public protocol SubscriptionRepository: Sendable {
    func runtimeDocument(_ doc: SourceDocument, plan: EffectiveConfiguration) async throws -> SourceDocument
    func payloadNodes(_ yaml: String, validating: Bool) async throws -> [SourceRow]
    func draft(_ kind: ResourceKind, yaml: String, fields: [String: String]) throws -> SourceRow
    func document(_ item: Subscription) async throws -> SourceDocument
    func document(_ item: Subscription, cacheForEditing: Bool) async throws -> SourceDocument
    func catalog(_ item: Subscription, label: String, revision: Int) async throws -> ConfigurationCatalog
    func discardEditingCache()
    func saveOverrides(_ change: SourceChange, document: SourceDocument) async throws -> SourceDocument
    func prepareEdit(_ change: SourceChange, document: SourceDocument, for item: Subscription) async throws -> SubscriptionDownload
    func load() throws -> [Subscription]
    func save(_ items: [Subscription], replacing expected: [Subscription], checking: SourceRevision?) throws
    func address(_ id: UUID) throws -> URL
    func replaceAddress(_ url: URL, previous: URL, item: Subscription, replacing expected: [Subscription]) throws
    func register(_ id: UUID, url: URL) throws
    func discard(_ id: UUID) throws
    func createLocal(_ item: Subscription, copying: SourceDocument?) async throws -> SubscriptionDownload
    func importFile(_ url: URL, for item: Subscription) async throws -> SubscriptionDownload
    func fetch(_ item: Subscription) async -> SubscriptionDownload
    func writeCache(_ data: Data, for id: UUID, version: UUID) throws
    func removeCache(for id: UUID, version: UUID) throws
}

public func subscriptionURL(_ input: String) -> URL? {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let address = URLComponents(string: trimmed, encodingInvalidCharacters: false),
          ["http", "https"].contains(address.scheme?.lowercased()),
          let host = address.host, !host.isEmpty, address.user == nil, address.password == nil,
          (1...65535).contains(address.port ?? 443) else { return nil }
    return address.url
}

/// Names are persisted separately from the source. Reject URL fragments echoed by a server.
public func safeSourceName(_ name: String, address: URL? = nil) -> Bool {
    let decoded = name.removingPercentEncoding ?? name
    guard !SourcePrivacy.sensitive(name), !SourcePrivacy.sensitive(decoded) else { return false }
    guard let address, let parts = URLComponents(url: address, resolvingAgainstBaseURL: false) else { return true }
    let query = (parts.queryItems ?? []).map { $0.value ?? $0.name }
    let values = address.pathComponents + query + [parts.fragment ?? ""]
    return !values.contains { !$0.isEmpty && $0 != "/" &&
        ($0 == decoded || ($0.count >= 6 && decoded.localizedCaseInsensitiveContains($0))) }
}

extension SubscriptionRepository {
    public func runtimeDocument(_ doc: SourceDocument, plan: EffectiveConfiguration) async throws -> SourceDocument { doc }

    public func catalog(_ item: Subscription, label: String, revision: Int) async throws -> ConfigurationCatalog {
        var doc = try await document(item, cacheForEditing: false)
        doc.revision = revision
        return ConfigurationCatalog(doc, label: label)
    }

    public func document(_ item: Subscription, cacheForEditing: Bool) async throws -> SourceDocument {
        try await document(item)
    }

    public func discardEditingCache() {}

    public func createLocal(_ item: Subscription, copying: SourceDocument?) async throws -> SubscriptionDownload {
        throw Subscription.Failure.storage
    }
}
