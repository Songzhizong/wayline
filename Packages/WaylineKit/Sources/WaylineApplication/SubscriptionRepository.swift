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

public enum SubscriptionReplacement: Sendable, Equatable {
    case address(URL), file(URL), restore
}

/// Keep the checked bytes private until the user commits this exact candidate.
public struct SubscriptionPreview: Sendable {
    public let source: Subscription
    public let action: SubscriptionReplacement
    public let blocked: String?
    public let dependencies: [SubscriptionImpact.Step]
    public var change: SubscriptionChange? { event.change }
    public let event: Subscription.Update
    public let mergeWarning: String?
    public struct DroppedLink: Sendable {
        public enum Kind: Sendable { case group, target, ruleSet }
        public let kind: Kind
        public let name: String
        package init(_ kind: Kind, _ name: String) {
            self.kind = kind
            self.name = SourcePrivacy.sensitive(name) || name.utf8.count > 256 ? "••••" : name
        }
    }
    public var lostAssociations: [DroppedLink] { download.lostAssociations }
    public var droppedLinks: Int { lostAssociations.count }
    let download: SubscriptionDownload
    let previousAddress: URL?
    let editedSource: Subscription?
}

/// A checked, independent copy. Confirmation does not reopen the original path.
public struct SubscriptionImport: Sendable {
    public let item: Subscription
    public let summary: ConfigurationCatalog.Summary
    public let byteCount: Int
    let download: SubscriptionDownload

    public static func nameIssue(_ name: String) -> String? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return String(localized: "请输入订阅名称。", table: "Subscriptions") }
        return safeSourceName(title) ? nil : String(localized: "来源名称不能包含订阅地址或控制字符。", table: "Subscriptions")
    }
}

public struct SubscriptionDownload: Sendable {
    package var localSummary: (ConfigurationCatalog.Summary, Int)?
    var dependencies = [SubscriptionImpact.Step]()
    package var analysisFailed = false
    package var lostAssociations = [SubscriptionPreview.DroppedLink]()
    package var mergeFailure: String?
    package var change: SubscriptionChange?
    package var comparison: (before: ConfigurationCatalog, after: ConfigurationCatalog)?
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
    func lastCheck(_ catalog: ConfigurationCatalog) async throws -> SubscriptionSnapshot?
    func saveCheck(_ snapshot: SubscriptionSnapshot) async throws
    func originalDocument(_ item: Subscription) async throws -> SourceDocument
    func document(_ item: Subscription) async throws -> SourceDocument
    func document(_ item: Subscription, cacheForEditing: Bool) async throws -> SourceDocument
    func catalog(_ item: Subscription, label: String, revision: Int) async throws -> ConfigurationCatalog
    func discardEditingCache()
    func previewRename(_ resource: LegacyResource, to name: String, document: SourceDocument) async throws -> [LegacyResource]
    func saveOverrides(_ change: SourceChange, document: SourceDocument) async throws -> SourceDocument
    func prepareEdit(_ change: SourceChange, document: SourceDocument, for item: Subscription) async throws -> SubscriptionDownload
    func load() throws -> [Subscription]
    func save(_ items: [Subscription], replacing expected: [Subscription], checking: SourceRevision?) throws
    func address(_ id: UUID) throws -> URL
    func candidate(_ action: SubscriptionReplacement, for item: Subscription) async throws -> SubscriptionDownload
    func replaceAddress(_ url: URL, previous: URL, item: Subscription, replacing expected: [Subscription],
                        checking: SourceRevision?) throws
    func register(_ id: UUID, url: URL) throws
    func discard(_ id: UUID) throws
    func createLocal(_ item: Subscription, copying: SourceDocument?) async throws -> SubscriptionDownload
    func registerLocal(_ id: UUID) throws
    func prepareImport(_ url: URL, for item: Subscription) async throws -> SubscriptionDownload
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

/// A title suggested by a server must not echo any part of a private path.
public func safeSourceName(_ name: String, address: URL? = nil, automatic: Bool = false) -> Bool {
    let decoded = name.removingPercentEncoding ?? name
    guard !SourcePrivacy.sensitive(name), !SourcePrivacy.sensitive(decoded) else { return false }
    guard let address, let parts = URLComponents(url: address, resolvingAgainstBaseURL: false) else { return true }
    let query = (parts.queryItems ?? []).map { $0.value ?? $0.name }
    let path = address.pathComponents
    let protected = path.indices.filter { index in
        automatic || (index > 0 && ["token", "password", "auth", "key"].contains(path[index - 1].lowercased()))
    }.map { path[$0] }
    let values = protected + query + [parts.fragment ?? ""]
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
