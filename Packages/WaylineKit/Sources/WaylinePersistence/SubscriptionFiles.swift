import CryptoKit
import Foundation
import Synchronization
import Yams
import WaylineApplication
import WaylineDomain

protocol SubscriptionSecrets: Sendable {
    func replace(_ data: Data, id: UUID) throws
    func insert(_ data: Data, id: UUID) throws
    func read(_ id: UUID) throws -> Data
    func delete(_ id: UUID) throws
}

extension SubscriptionSecrets {
    func replace(_ data: Data, id: UUID) throws { throw Subscription.Failure.storage }
}

struct SourceAddress: Codable {
    let url: URL?
}

public struct SubscriptionFiles: SubscriptionRepository {
    private struct Document: Codable {
        let version: Int
        let items: [Subscription]
    }

    private struct CatalogCache: Codable {
        let digest: Data
        let index: ConfigurationCatalog.Index
    }

    private let snapshot = RawSnapshot()
    private let providers = RuntimeProviders()

    public func runtimeDocument(_ doc: SourceDocument, plan: EffectiveConfiguration) async throws -> SourceDocument {
        try await providers.stage(doc, plan: plan, root: directory, origin: { try address(doc.id) })
    }
    private final class RawSnapshot: Sendable {
        let raw = Mutex<SourceDocument?>(nil)
        let merged = Mutex<MergedDocument?>(nil)
    }

    private struct MergedDocument: Sendable {
        let document: SourceDocument
        let local: Bool
        let sourceDigest: Data
        let overrideDigest: Data?
    }
    private let metadata: URL
    private let directory: URL
    private let secrets: any SubscriptionSecrets
    private let download: @Sendable (URL) async throws -> SubscriptionPayload

    public init(data: URL, subscriptions: URL) {
        self.init(data: data, subscriptions: subscriptions, secrets: SourceFiles(directory: subscriptions),
                  download: SubscriptionHTTP.download)
    }

    init(data: URL, subscriptions: URL, secrets: any SubscriptionSecrets,
         download: @escaping @Sendable (URL) async throws -> SubscriptionPayload) {
        metadata = data.appending(path: "subscriptions.json")
        directory = subscriptions
        self.secrets = secrets
        self.download = download
    }

    public func load() throws -> [Subscription] {
        let data: Data
        do { data = try Data(contentsOf: metadata) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.version == 1, Set(document.items.map(\.id)).count == document.items.count else {
            throw Subscription.Failure.storage
        }
        var items = document.items
        for i in items.indices { items[i].limitHistory() }
        return items
    }

    private func write(_ data: Data, to file: URL) throws {
        try PrivateFiles.write(data, to: file)
    }

    // Darwin takes the lock atomically with open. Keep YAML processing outside the critical section.
    func withWriter<T>(_ body: () throws -> T) throws -> T {
        let folder = metadata.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(folder.appending(path: ".subscriptions.lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Subscription.Failure.storage }
        defer { PrivateFiles.unlockAndClose(fd) }
        return try body()
    }

    public func save(_ items: [Subscription], replacing expected: [Subscription], checking: SourceRevision?) throws {
        let oldNames = Dictionary(expected.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        for item in items where !item.isLocal && oldNames[item.id] != nil && oldNames[item.id] != item.name {
            let secret = try JSONDecoder().decode(SourceAddress.self, from: secrets.read(item.id))
            guard safeSourceName(item.name, address: secret.url) else {
                throw SourceIssue.invalid(String(localized: "来源名称不能包含订阅地址或凭据。", table: "Subscriptions"))
            }
        }
        try withWriter {
            guard try load() == expected else { throw SourceIssue.stale }
            if let checking { try verify(checking, items: expected) }
            for old in expected where old.editedSizeKB != nil {
                if let new = items.first(where: { $0.id == old.id }) {
                    try preserveEditedBaseline(old, replacingWith: new)
                }
            }
            try save(items)
        }
    }

    private func verify(_ document: SourceRevision, items: [Subscription]) throws {
        guard items.contains(where: { $0.id == document.id && $0.cacheID == document.version }),
              try overrideBytes(document.id).map({ Data(SHA256.hash(data: $0)) }) == document.overrideDigest
        else { throw SourceIssue.stale }
    }

    func save(_ items: [Subscription]) throws {
        try write(JSONEncoder().encode(Document(version: 1, items: items)), to: metadata)
    }

    public func address(_ id: UUID) throws -> URL {
        guard let url = try JSONDecoder().decode(SourceAddress.self, from: secrets.read(id)).url else {
            throw Subscription.Failure.credentials
        }
        return url
    }

    public func replaceAddress(_ url: URL, previous: URL, item: Subscription, replacing expected: [Subscription],
                               checking: SourceRevision?) throws {
        try withWriter {
            guard try load() == expected, try address(item.id) == previous,
                  let index = expected.firstIndex(where: { $0.id == item.id && !$0.isLocal }) else { throw SourceIssue.stale }
            if let checking { try verify(checking, items: expected) }
            try preserveEditedBaseline(expected[index], replacingWith: item)
            var next = expected
            next[index] = item
            let old = try secrets.read(item.id)
            try secrets.replace(JSONEncoder().encode(SourceAddress(url: url)), id: item.id)
            do { try save(next) } catch {
                try secrets.replace(old, id: item.id)
                throw error
            }
        }
    }

    public func register(_ id: UUID, url: URL) throws {
        try secrets.insert(JSONEncoder().encode(SourceAddress(url: url)), id: id)
    }

    public func discard(_ id: UUID) throws {
        snapshot.raw.withLock { if $0?.id == id { $0 = nil } }
        snapshot.merged.withLock { if $0?.document.id == id { $0 = nil } }
        try secrets.delete(id)
        do { try FileManager.default.removeItem(at: directory.appending(path: id.uuidString)) }
        catch CocoaError.fileNoSuchFile {}
    }

    func cache(_ id: UUID, _ version: UUID, local: Bool) -> URL {
        directory.appending(path: id.uuidString).appending(path: local ? "\(version).json" : "\(version).yaml")
    }

    private func cacheURL(_ id: UUID, version: UUID) throws -> URL {
        let address = try JSONDecoder().decode(SourceAddress.self, from: secrets.read(id))
        return cache(id, version, local: address.url == nil)
    }

    private func checkURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString).appending(path: "last-check.json")
    }

    public func lastCheck(_ catalog: ConfigurationCatalog) async throws -> SubscriptionSnapshot? {
        let data: Data
        do { data = try Data(contentsOf: checkURL(catalog.id)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        let check = try JSONDecoder().decode(SubscriptionSnapshot.self, from: data)
        guard check.matches(catalog), check.results.count == catalog.summary.nodes,
              Set(catalog.subscriptionNodes.map(\.id)) == Set(check.results.keys) else { return nil }
        return check
    }

    public func saveCheck(_ snapshot: SubscriptionSnapshot) async throws {
        let bytes = try JSONEncoder().encode(snapshot)
        try withWriter {
            let revision = SourceRevision(id: snapshot.source, version: snapshot.version, overrideDigest: snapshot.overrideDigest)
            try verify(revision, items: load())
            try write(bytes, to: checkURL(snapshot.source))
        }
    }

    public func writeCache(_ data: Data, for id: UUID, version: UUID) throws {
        try write(data, to: cacheURL(id, version: version))
    }

    public func removeCache(for id: UUID, version: UUID) throws {
        try FileManager.default.removeItem(at: cacheURL(id, version: version))
    }

    public func fetch(_ item: Subscription) async -> SubscriptionDownload {
        let secret: SourceAddress
        do { secret = try JSONDecoder().decode(SourceAddress.self, from: secrets.read(item.id)) }
        catch { return .init(.failed(.credentials)) }
        do {
            guard !item.isLocal, let url = secret.url else { throw Subscription.Failure.credentials }
            let payload = try await download(url)
            try Task.checkCancellation()
            return try prepare(payload, for: item, secret: secret)
        } catch let failure as Subscription.Failure { return .init(.failed(failure)) }
        catch let error as URLError { return .init(error.code == .timedOut ? .timeout : .failed(.network)) }
        catch { return .init(.failed(.storage)) }
    }

    private func preserveEditedBaseline(_ item: Subscription, replacingWith next: Subscription) throws {
        guard item.editedSizeKB != nil, let version = item.cacheID, next.cacheID != version else { return }
        let backup = directory.appending(path: item.id.uuidString)
            .appending(path: item.isLocal ? "edited-baseline.json" : "edited-baseline.yaml")
        if !FileManager.default.fileExists(atPath: backup.path) {
            try write(Data(contentsOf: cache(item.id, version, local: item.isLocal)), to: backup)
        }
    }

    public func candidate(_ action: SubscriptionReplacement, for item: Subscription) async throws -> SubscriptionDownload {
        switch action {
        case .file(let url):
            guard item.isLocal, item.cacheID != nil else { throw SourceIssue.stale }
            return try await prepareImport(url, for: item)
        case .address(let url):
            guard !item.isLocal, subscriptionURL(url.absoluteString) != nil else { throw SourceIssue.stale }
            let payload: SubscriptionPayload
            do { payload = try await download(url) }
            catch let error as URLError {
                if error.code == .timedOut { throw SourceIssue.invalid(String(localized: "连接超时")) }
                throw Subscription.Failure.network
            }
            try Task.checkCancellation()
            return try prepare(payload, for: item, secret: SourceAddress(url: url))
        case .restore:
            guard let previous = item.previousVersion, let current = item.cacheID,
                  previous.id != current else { throw SourceIssue.stale }
            let data = try Data(contentsOf: cache(item.id, previous.id, local: item.isLocal))
            let target = try LocalContent.read(data, local: item.isLocal)
            guard target.yaml.count <= SubscriptionPayload.byteLimit else { throw Subscription.Failure.tooLarge }
            let secret = try JSONDecoder().decode(SourceAddress.self, from: secrets.read(item.id))
            guard (secret.url == nil) == item.isLocal else { throw SourceIssue.stale }
            return try prepare(SubscriptionPayload(data: target.yaml), for: item, secret: secret, restoring: target.links)
        }
    }

    public func registerLocal(_ id: UUID) throws {
        try secrets.insert(JSONEncoder().encode(SourceAddress(url: nil)), id: id)
    }

    public func prepareImport(_ url: URL, for item: Subscription) async throws -> SubscriptionDownload {
        guard item.isLocal, url.isFileURL, ["yaml", "yml"].contains(url.pathExtension.lowercased()) else {
            throw Subscription.Failure.fileRead
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data: Data
        do {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw Subscription.Failure.fileRead
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: SubscriptionPayload.byteLimit + 1) ?? Data()
        } catch { throw Subscription.Failure.fileRead }
        guard data.count <= SubscriptionPayload.byteLimit else { throw Subscription.Failure.tooLarge }

        let secret: SourceAddress
        if item.cacheID == nil {
            secret = SourceAddress(url: nil)
        } else {
            guard let existing = try? JSONDecoder().decode(SourceAddress.self, from: secrets.read(item.id)),
                  existing.url == nil else { throw Subscription.Failure.credentials }
            secret = existing
        }
        return try prepare(SubscriptionPayload(data: data), for: item, secret: secret)
    }

    public func createLocal(_ item: Subscription, copying document: SourceDocument?) async throws -> SubscriptionDownload {
        guard item.isLocal, item.cacheID == nil, document?.mergeBlocked != true else { throw SourceIssue.stale }
        let yaml = document?.mergedText ?? "proxies: []\nproxy-groups: []\nrules: []\n"
        let secret = SourceAddress(url: nil)
        var links: ConfigurationLinks?
        if let document, document.enabled {
            var ids = [String:UUID]()
            var replacements = [String:String]()
            for kind in ResourceKind.allCases where kind != .rules {
                for row in document[kind] {
                    let id = UUID()
                    ids[kind.rawValue + ":" + row.key(kind)] = id
                    replacements[ConfigurationCatalog.identity(document, row, kind)] = item.id.uuidString + ":" + id.uuidString
                }
            }
            links = document.links.copied(from: document.id, to: item.id, identities: replacements)
            links?.identities = ids
        }
        let copy = try prepare(SubscriptionPayload(data: Data(yaml.utf8)), for: item, secret: secret, links: links)
        try secrets.insert(JSONEncoder().encode(secret), id: item.id)
        return copy
    }

    public func payloadNodes(_ yaml: String, validating: Bool = true) async throws -> [SourceRow] {
        try ProxyProviderYAML.nodes(yaml, validating: validating)
    }

    public func draft(_ kind: ResourceKind, yaml: String, fields: [String: String]) throws -> SourceRow {
        try SourceYAML.draft(kind, yaml: yaml, fields: fields)
    }

    public func catalog(_ item: Subscription, label: String, revision: Int) async throws -> ConfigurationCatalog {
        guard let version = item.cacheID else { throw Subscription.Failure.storage }
        let source = try Data(contentsOf: cache(item.id, version, local: item.isLocal))
        let changes = try overrideBytes(item.id)
        let file = directory.appending(path: item.id.uuidString).appending(path: "catalog.json")

        // Bump the format when catalog semantics or validation rules change. Bind the
        // index to the exact source bytes, including missing vs empty overrides.
        var context = Data("Wayline.catalog.v11/\(item.id)/\(version)/\(item.isLocal)/".utf8)
        context.append(contentsOf: SHA256.hash(data: source))
        context.append(contentsOf: SHA256.hash(data: Data(label.utf8)))
        if let changes { context.append(contentsOf: SHA256.hash(data: changes)) }
        try Task.checkCancellation()
        let digest = Data(SHA256.hash(data: context))
        if let cached = try? JSONDecoder().decode(CatalogCache.self, from: Data(contentsOf: file)),
           cached.digest == digest {
            let index = cached.index
            return ConfigurationCatalog(index: index, id: item.id, version: version, label: label, revision: revision)
        }

        var doc = try decodeDocument(item, version: version, source: source,
                                     changes: changes, cacheForEditing: false)
        doc.revision = revision
        let result = ConfigurationCatalog(doc, label: label)
        try Task.checkCancellation()
        if !result.blocked, let bytes = try? JSONEncoder().encode(CatalogCache(digest: digest, index: result.index)) {
            try? PrivateFiles.write(bytes, to: file, createParent: false)
        }
        return result
    }

    public func discardEditingCache() {
        snapshot.raw.withLock { $0 = nil }
        snapshot.merged.withLock { $0 = nil }
    }

    public func originalDocument(_ item: Subscription) async throws -> SourceDocument {
        guard let version = item.cacheID else { throw Subscription.Failure.storage }
        let source = try Data(contentsOf: cache(item.id, version, local: item.isLocal))
        // Without an override file the remote catalog indexed the exact upstream
        // rows with empty bindings. Local copies may carry their own bindings.
        if !item.isLocal, let hit = snapshot.merged.withLock({ $0 }),
           !hit.local, hit.overrideDigest == nil, !hit.document.mergeFailed, hit.document.id == item.id,
           hit.document.version == version, hit.sourceDigest == Data(SHA256.hash(data: source)) {
            var document = hit.document
            document.parsedRules = []
            document.isOriginalSnapshot = true
            return document
        }
        let decoded = try LocalContent.read(source, local: item.isLocal)
        guard let text = String(data: decoded.yaml, encoding: .utf8) else { throw Subscription.Failure.invalid }
        // Re-index the source itself. Merged indices, exclusions and external bindings
        // cannot reconstruct upstream order, duplicate rules or original references.
        let raw = try SourceYAML.document(text, id: item.id, version: version)
        var document = try SourceOverrides().merge(raw)
        document.isOriginalSnapshot = true
        document.local = item.isLocal
        document.links.identities = decoded.links.identities
        return document
    }

    public static func exportYAML(_ text: String, to file: URL) throws {
        try PrivateFiles.write(Data(text.utf8), to: file, createParent: false)
    }

    public func document(_ item: Subscription) async throws -> SourceDocument {
        try await document(item, cacheForEditing: true)
    }

    public func document(_ item: Subscription, cacheForEditing: Bool) async throws -> SourceDocument {
        guard let version = item.cacheID else { throw Subscription.Failure.storage }
        return try decodeDocument(item, version: version,
                                  source: Data(contentsOf: cache(item.id, version, local: item.isLocal)),
                                  changes: overrideBytes(item.id), cacheForEditing: cacheForEditing)
    }

    private func decodeDocument(_ item: Subscription, version: UUID, source: Data,
                                changes: Data?, cacheForEditing: Bool) throws -> SourceDocument {
        guard !cacheForEditing else {
            return try parseDocument(item, version: version, source: source, changes: changes, cacheForEditing: true)
        }
        let digest = Data(SHA256.hash(data: source))
        let overrides = changes.map { Data(SHA256.hash(data: $0)) }
        if let hit = snapshot.merged.withLock({ $0 }), hit.document.id == item.id,
           hit.document.version == version, hit.local == item.isLocal,
           hit.sourceDigest == digest, hit.overrideDigest == overrides { return hit.document }
        let document = try parseDocument(item, version: version, source: source, changes: changes, cacheForEditing: false)
        try Task.checkCancellation()
        snapshot.merged.withLock {
            $0 = MergedDocument(document: document, local: item.isLocal, sourceDigest: digest, overrideDigest: overrides)
        }
        return document
    }

    private func parseDocument(_ item: Subscription, version: UUID, source: Data,
                               changes: Data?, cacheForEditing: Bool) throws -> SourceDocument {
        let decoded = try LocalContent.read(source, local: item.isLocal)
        let bytes = decoded.yaml
        guard let text = String(data: bytes, encoding: .utf8) else { throw Subscription.Failure.invalid }
        let root = try SourceYAML.parse(text)
        let overrides: SourceOverrides
        let digest: Data?
        do {
            (overrides, digest) = try decodeOverrides(changes)
        } catch let Damage.corrupt(hash) {
            var raw = try SourceYAML.document(text, id: item.id, version: version, parsed: root)
            raw.mergeFailed = true
            raw.damagedOverrides = true
            raw.overrideDigest = hash
            raw.notices = [String(localized: "覆写损坏或版本不受支持。原始配置只读，可重试或备份并重置覆写。", table: "Subscriptions")]
            return raw
        }
        // Catalog reads still run all diagnostics. Only the override editor reuses the raw snapshot.
        let cache = cacheForEditing && !item.isLocal
        let merging = overrides.enabled && !overrides.isEmpty
        let raw = try SourceYAML.document(text, id: item.id, version: version, parsed: root,
                                          bindings: decoded.links, indexReferences: !merging,
                                          retainRules: !cacheForEditing || cache || merging)
        if cache { snapshot.raw.withLock { $0 = raw } }
        var result: SourceDocument
        do {
            result = try overrides.merge(raw, parsed: root, retainRules: !cacheForEditing)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Preserve access to the original and the disable/clear actions after an upstream change.
            let indexed = try SourceYAML.document(text, id: item.id, version: version, parsed: root)
            if let preview = try? overrides.merge(indexed, parsed: root, previewOnly: true) {
                result = preview
                result.notices.append(String(localized: "无法安全合并，暂时显示原始配置。请关闭覆写或检查原始 YAML。", table: "Subscriptions"))
            } else {
                try Task.checkCancellation()
                result = indexed
                result.damagedOverrides = true
                result.notices.append(String(localized: "覆写内容无法解析。原始配置只读，可重试或备份并重置覆写。", table: "Subscriptions"))
            }
            result.mergeFailed = true
        }
        if item.isLocal && overrides.isEmpty && overrides.links == nil {
            result.local = true
            if ResourceKind.allCases.allSatisfy({ result[$0].isEmpty }) {
                result.notices = [String(localized: "先添加节点，或设置默认节点来源后创建策略组。", table: "Subscriptions")]
            }
            result.links = decoded.links
            result.enabled = true
        }
        // Reuse the indexed rules for binding and compilation on the same
        // background snapshot. The editor only needs its separate raw cache.
        if cacheForEditing { result.parsedRules = [] }
        result.overrideDigest = digest
        return result
    }

    private func overridesURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString).appending(path: "overrides.json")
    }

    private enum Damage: Error { case corrupt(Data) }

    private func overrideBytes(_ id: UUID) throws -> Data? {
        do { return try Data(contentsOf: overridesURL(id)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func readOverrides(_ id: UUID) throws -> (SourceOverrides, Data?) {
        try decodeOverrides(overrideBytes(id))
    }

    private func decodeOverrides(_ bytes: Data?) throws -> (SourceOverrides, Data?) {
        guard let bytes else { return (SourceOverrides(), nil) }
        do {
            let overrides = try JSONDecoder().decode(SourceOverrides.self, from: bytes)
            guard overrides.version == 1 else { throw Subscription.Failure.storage }
            return (overrides, Data(SHA256.hash(data: bytes)))
        } catch { throw Damage.corrupt(Data(SHA256.hash(data: bytes))) }
    }

    @discardableResult
    public func saveOverrides(_ change: SourceChange, document: SourceDocument) async throws -> SourceDocument {
        guard !document.isOriginalSnapshot else { throw SourceIssue.stale }
        let id = document.id
        if document.damagedOverrides {
            guard case .clear = change else { throw SourceIssue.stale }
            let raw = try SourceYAML.document(document.text, id: id, version: document.version)
            let restored = try SourceOverrides().merge(raw)
            try withWriter {
                try verify(SourceRevision(document), items: load())
                let url = overridesURL(id)
                try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent()
                    .appending(path: "damaged-\(UUID()).json"))
            }
            return restored
        }
        let (_, next, merged) = try prepareOverrides(change, document: document)
        var candidate = merged
        let bytes = try JSONEncoder().encode(next)
        try withWriter {
            try verify(SourceRevision(document), items: load())
            try write(bytes, to: overridesURL(id))
        }
        candidate.overrideDigest = Data(SHA256.hash(data: bytes))
        return candidate
    }

    public func previewRename(_ resource: LegacyResource, to name: String,
                              document: SourceDocument) async throws -> [LegacyResource] {
        let kind = resource.kind
        guard !document.local, !document.isOriginalSnapshot, !document.damagedOverrides,
              let row = document.conflicts[kind]?.first(where: { $0.id == resource.row.id }),
              row.yaml.utf8.elementsEqual(resource.row.yaml.utf8) else { throw SourceIssue.stale }
        guard !name.utf8.elementsEqual(row.key(kind).utf8) else {
            throw SourceIssue.invalid(String(localized: "名称已被占用，请使用其他名称。", table: "Subscriptions"))
        }
        let (current, next, _) = try prepareOverrides(resource.rename(to: name), document: document)
        return current.changedReferences(in: next, excluding: resource, document: document)
    }

    private func prepareOverrides(_ change: SourceChange, document: SourceDocument) throws
        -> (SourceOverrides, SourceOverrides, SourceDocument) {
        let id = document.id
        guard let (current, digest) = try? readOverrides(id) else { throw SourceIssue.stale }
        guard digest == document.overrideDigest else { throw SourceIssue.stale }
        var next = current
        try next.apply(change, to: document)
        let root = try SourceYAML.parse(document.text)
        let raw: SourceDocument
        if next.enabled && !next.isEmpty, let cached = snapshot.raw.withLock({ $0 }),
           cached.id == id, cached.version == document.version, cached.text.utf8.elementsEqual(document.text.utf8) {
            raw = cached
        } else {
            raw = try SourceYAML.document(document.text, id: id, version: document.version, parsed: root,
                                          indexReferences: !next.enabled || next.isEmpty, retainRules: true)
            snapshot.raw.withLock { $0 = raw }
        }
        let candidate = try next.merge(raw, parsed: root)
        switch change {
        case .enable(false), .clear: break
        default:
            guard candidate.cycles.isSubset(of: document.cycles) else {
                throw SourceIssue.invalid(String(localized: "操作会引入策略组或拨号代理循环，请先调整引用。", table: "Subscriptions"))
            }
            if case .enable(true) = change { break }
            for fault in candidate.errors.subtracting(document.errors) {
                if case .proxyProvider(_, let issue) = fault { throw SourceIssue.invalid(issue) }
                if case .links = change, case .group(_, let issue) = fault { throw SourceIssue.invalid(issue) }
            }
            for kind in ResourceKind.allCases {
                let existing = Set((document.conflicts[kind] ?? []).map { $0.key(kind).sourceKey })
                if candidate.conflicts[kind]?.contains(where: { !existing.contains($0.key(kind).sourceKey) }) == true {
                    throw SourceIssue.invalid(String(localized: "名称已被占用。请先重命名或删除同名附加资源。", table: "Subscriptions"))
                }
            }
        }
        return (current, next, candidate)
    }

    public func prepareEdit(_ change: SourceChange, document: SourceDocument,
                            for item: Subscription) async throws -> SubscriptionDownload {
        guard !document.isOriginalSnapshot, !document.damagedOverrides, item.id == document.id, item.cacheID == document.version else { throw SourceIssue.stale }
        var links = document.links
        var change = change
        var groupOptions: MemberSettings?
        if case .localGroup(let index, let yaml, let options) = change {
            guard document.local else { throw SourceIssue.stale }
            groupOptions = options
            change = .fragment(.groups, index, yaml)
        }
        let text: String
        switch change {
        case .localRule(let index, let value, let choices) where document.local:
            let parsed = ParsedRule(value)
            links.ruleTargets[parsed.target] = choices.ruleTargets[parsed.target]
            for provider in parsed.providers { links.ruleSets[provider] = choices.ruleSets[provider] }
            text = try SourceYAML.applying(.fragment(.rules, index, value), to: document.text)
        case .links(let value) where document.local:
            links = value
            text = document.text
        case .rule(let index, let value, _) where document.local:
            text = try SourceYAML.applying(.fragment(.rules, index, value), to: document.text)
        case .raw:
            text = try SourceYAML.applying(change, to: document.text)
        default:
            guard document.local && item.isLocal else { throw SourceIssue.stale }
            text = try SourceYAML.applying(change, to: document.text)
        }
        let secret = try JSONDecoder().decode(SourceAddress.self, from: secrets.read(item.id))
        let (overrides, digest) = try readOverrides(item.id)
        guard digest == document.overrideDigest else { throw SourceIssue.stale }
        let root = try SourceYAML.parse(text)
        var raw = try SourceYAML.document(text, id: item.id, version: document.version, parsed: root, bindings: links, retainRules: true)
        if document.local {
            let targets = Set(raw.parsedRules.map(\.target))
            let providers = Set(raw.parsedRules.flatMap(\.providers))
            links.ruleTargets = links.ruleTargets.filter { targets.contains($0.key) }
            links.ruleSets = links.ruleSets.filter { providers.contains($0.key) }
            guard Set((raw[.nodes] + raw[.groups]).map(\.title)).isDisjoint(with: links.ruleTargets.keys),
                  Set(raw[.ruleProviders].map(\.title)).isDisjoint(with: links.ruleSets.keys) else {
                throw SourceIssue.invalid(String(localized: "名称与外部引用重复，请更换名称。", table: "Subscriptions"))
            }
        }
        if document.local {
            switch change {
            case .fields(let kind, let i?, _), .fragment(let kind, let i?, _):
                if kind != .rules, document[kind].indices.contains(i), raw[kind].indices.contains(i) {
                    let old = document[kind][i].key(kind), new = raw[kind][i].key(kind)
                    if old != new {
                        links.identities[kind.rawValue + ":" + new] = links.identities.removeValue(forKey: kind.rawValue + ":" + old)
                        if kind == .groups { links.groups[new] = links.groups.removeValue(forKey: old) }
                        if kind == .nodes || kind == .groups {
                            for name in Array(links.groups.keys) where links.groups[name]?.removed.remove(old) != nil {
                                links.groups[name]?.removed.insert(new)
                            }
                        }
                    }
                }
            default: break
            }
            if let groupOptions, case .fragment(.groups, let index, _) = change {
                let row = raw[.groups][index ?? (raw[.groups].count - 1)]
                var options = groupOptions
                options.type = row.type
                links.groups[row.key(.groups)] = options == MemberSettings(type: row.type) ? nil : options
            }
            // Editing one binding must not discard unrelated orphaned adjustments
            // from an older document. YAML edits still reconcile against the new groups.
            let groups = Set(raw[.groups].map { $0.key(.groups).sourceKey })
            links.groups = links.groups.filter { name, _ in
                if case .links = change, document.links.groups[exact: name] != nil { return true }
                return groups.contains(name.sourceKey)
            }
        }
        raw.links = links
        let original = try SourceOverrides().merge(raw)
        let before = try SourceOverrides().merge(SourceYAML.document(document.text, id: item.id, version: document.version, bindings: document.links))
        let candidate = overrides.isEmpty ? original : try overrides.merge(raw, parsed: root)
        if let fault = original.errors.subtracting(before.errors).first, case .group(_, let issue) = fault {
            throw SourceIssue.invalid(issue)
        }
        guard original.errors.isSubset(of: before.errors) else {
            throw SourceIssue.invalid(String(localized: "原始配置新增错误。请检查规则、名称及引用目标。", table: "Subscriptions"))
        }
        guard candidate.errors.isSubset(of: document.errors) else {
            throw SourceIssue.invalid(String(localized: "此修改会导致覆写冲突或引用失效。请先调整附加资源中的引用。", table: "Subscriptions"))
        }
        guard candidate.cycles.isSubset(of: document.cycles),
              original.cycles.isSubset(of: before.cycles) else {
            throw SourceIssue.invalid(String(localized: "原始配置或合并结果中新增了循环引用。", table: "Subscriptions"))
        }
        return try prepare(SubscriptionPayload(data: Data(text.utf8)), for: item, secret: secret, editing: true, links: document.local ? links : nil)
    }

    private func prepare(_ payload: SubscriptionPayload, for item: Subscription,
                         secret: SourceAddress, editing: Bool = false, links: ConfigurationLinks? = nil,
                         restoring saved: ConfigurationLinks? = nil) throws -> SubscriptionDownload {
        let root = try payload.validate(allowEmpty: item.isLocal)
        var metadata = links ?? ConfigurationLinks()
        var previousIDs = [String: UUID]()
        let title = payload.title.flatMap { safeSourceName($0, address: secret.url, automatic: true) ? $0 : nil }
        var kindChanged = false
        var lostAssociations = [SubscriptionPreview.DroppedLink]()
        var comparison: (SourceDocument, SourceDocument, Node)?
        var baseline: Data?
        var revision: SourceRevision?
        if !editing, let version = item.cacheID {
            let digest = try overrideBytes(item.id).map { Data(SHA256.hash(data: $0)) }
            revision = SourceRevision(id: item.id, version: version, overrideDigest: digest)
        }
        if let version = item.cacheID,
           let previous = try? Data(contentsOf: cache(item.id, version, local: item.isLocal)) {
            let previousContent = try LocalContent.read(previous, local: item.isLocal)
            let clear = previousContent.yaml
            if item.isLocal { previousIDs = previousContent.links.identities }
            if links == nil { metadata = previousContent.links }
            if clear == payload.data && metadata == previousContent.links {
                var unchanged = SubscriptionDownload(.unchanged, usage: payload.usage, expiry: payload.expiry, title: title)
                unchanged.baseRevision = revision
                return unchanged
            }
            // Evaluate upstream independently. A valid refresh may invalidate a user's additions.
            if !editing {
                let text = String(decoding: payload.data, as: UTF8.self)
                if item.isLocal {
                    // Local identities are stable across replacement. Reintroduce only missing
                    // bindings on restore. A surviving group's current settings always win.
                    let incoming = try SourceYAML.document(text, id: item.id, version: version, parsed: root,
                                                           indexReferences: false, retainRules: true)
                    let original = metadata
                    if let saved {
                        // A rename can leave a historic ID in use under a different key.
                        let active = Set(original.identities.values)
                        for (key, token) in saved.identities where original.identities[key] == nil && !active.contains(token) {
                            metadata.identities[key] = token
                        }
                        for (key, options) in saved.groups where original.identities[exact: "proxy-groups:" + key] == nil {
                            metadata.groups[key] = options
                        }
                        metadata.ruleTargets.merge(saved.ruleTargets) { live, _ in live }
                        metadata.ruleSets.merge(saved.ruleSets) { live, _ in live }
                    }
                    let groups = Dictionary(incoming[.groups].map { ($0.key(.groups).sourceKey, $0.type) },
                                            uniquingKeysWith: { first, _ in first })
                    metadata.groups = metadata.groups.filter { groups[$0.key.sourceKey] == $0.value.type }
                    let targets = Set(incoming.parsedRules.map { $0.target.sourceKey })
                    let providers = Set(incoming.parsedRules.flatMap(\.providers).map(\.sourceKey))
                    let names = Set((incoming[.nodes] + incoming[.groups]).map { $0.title.sourceKey })
                    let sets = Set(incoming[.ruleProviders].map { $0.title.sourceKey })
                    metadata.ruleTargets = metadata.ruleTargets.filter {
                        targets.contains($0.key.sourceKey) && !names.contains($0.key.sourceKey)
                    }
                    metadata.ruleSets = metadata.ruleSets.filter {
                        providers.contains($0.key.sourceKey) && !sets.contains($0.key.sourceKey)
                    }
                    for name in original.groups.keys.sorted() where metadata.groups[exact: name] == nil {
                        lostAssociations.append(.init(.group, name))
                    }
                    for name in original.ruleTargets.keys.sorted() where metadata.ruleTargets[exact: name] == nil {
                        lostAssociations.append(.init(.target, name))
                    }
                    for name in original.ruleSets.keys.sorted() where metadata.ruleSets[exact: name] == nil {
                        lostAssociations.append(.init(.ruleSet, name))
                    }
                }
                let raw = try SourceYAML.document(text, id: item.id, version: version, parsed: root, bindings: metadata)
                let fresh = try SourceOverrides().merge(raw)
                let old = String(decoding: clear, as: UTF8.self)
                if fresh.mergeBlocked {
                    let previousRaw = try SourceYAML.document(old, id: item.id, version: version, bindings: previousContent.links)
                    let prior = try SourceOverrides().merge(previousRaw)
                    if !prior.mergeBlocked { throw Subscription.Failure.invalid }
                    // An invalid original may already have been repaired by an exclusion.
                    let (overrides, digest) = try readOverrides(item.id)
                    guard digest == revision?.overrideDigest else { throw SourceIssue.stale }
                    if overrides.enabled && !overrides.isEmpty,
                       try !overrides.merge(previousRaw).mergeBlocked,
                       try overrides.merge(raw, parsed: root).mergeBlocked {
                        throw Subscription.Failure.invalid
                    }
                }
                if let original = try? SourceYAML.parse(old) {
                    if let prior = try? SourceYAML.document(old, id: item.id, version: version, parsed: original,
                                                           bindings: previousContent.links, indexReferences: false) {
                        comparison = (prior, raw, original)
                        baseline = previous
                    }
                    func crossed(_ from: ResourceKind, _ to: ResourceKind) -> Bool {
                        guard !fresh[to].isEmpty, let rows = original[from.rawValue]?.sequence else { return false }
                        let names = Set(fresh[to].map { $0.key(to).sourceKey })
                        return rows.contains { $0["name"]?.string.map { names.contains($0.sourceKey) } == true }
                    }
                    kindChanged = crossed(.nodes, .groups) || crossed(.groups, .nodes)
                }
            }
        }
        var bytes = payload.data
        var localSummary: ConfigurationCatalog.Summary?
        if item.isLocal {
            let doc = try SourceYAML.document(String(decoding: bytes, as: UTF8.self), id: item.id, version: UUID(), parsed: root)
            if item.cacheID == nil { localSummary = .init(doc) }
            var ids = [String:UUID]()
            for kind in ResourceKind.allCases where kind != .rules {
                for row in doc[kind] {
                    let key = kind.rawValue + ":" + row.key(kind)
                    ids[key] = metadata.identities[exact: key] ?? UUID()
                }
            }
            if saved != nil && Set(ids.values).count != ids.count { throw Subscription.Failure.invalid }
            metadata.identities = ids
            bytes = try LocalContent(yaml: bytes, links: metadata).encoded()
        }
        var result = SubscriptionDownload(.downloaded((payload.data.count + 1023) / 1024),
            usage: payload.usage, expiry: payload.expiry, title: title, content: bytes)
        let prefix = ResourceKind.nodes.rawValue + ":"
        if let localSummary { result.localSummary = (localSummary, payload.data.count) }
        result.removedResources = Set(Set(previousIDs.values).subtracting(metadata.identities.values).map {
            item.id.uuidString + ":" + $0.uuidString
        })
        result.removedNodeNames = Set(previousIDs.keys.compactMap { key in
            guard key.hasPrefix(prefix), metadata.identities[exact: key] == nil else { return nil }
            return String(key.dropFirst(prefix.count))
        })
        result.baseRevision = revision
        result.targetKindChanged = kindChanged
        result.lostAssociations = lostAssociations
        // A damaged old snapshot or override should never veto a valid replacement.
        if let (oldRaw, newRaw, original) = comparison, let baseline, let version = item.cacheID {
            var prior = oldRaw, fresh = newRaw
            prior.links.identities = previousIDs
            fresh.links.identities = metadata.identities
            result.change = try? SubscriptionDiff.compare(prior, fresh, oldRoot: original, newRoot: root)
            if result.change != nil {
                do {
                    let changes = try overrideBytes(item.id)
                    let before = try parseDocument(item, version: version, source: baseline, changes: changes, cacheForEditing: false)
                    let after = try parseDocument(item, version: version, source: bytes, changes: changes, cacheForEditing: false)
                    result.comparison = (ConfigurationCatalog(before, label: item.name), ConfigurationCatalog(after, label: item.name))
                    if after.damagedOverrides || after.mergeBlocked {
                        result.mergeFailure = after.notices.first ?? String(localized: "无法与当前个人配置安全合并", table: "Subscriptions")
                    }
                } catch { result.change?.unverified = true; result.analysisFailed = true }
            }
        }
        try Task.checkCancellation()
        return result
    }
}

// Keep the YAML string and resource identities in a single atomic JSON document.
struct LocalContent {
    let yaml: Data
    let links: ConfigurationLinks

    private struct Document: Codable {
        let yaml: String
        let links: ConfigurationLinks
    }

    func encoded() throws -> Data {
        guard let text = String(data: yaml, encoding: .utf8) else { throw Subscription.Failure.invalid }
        return try JSONEncoder().encode(Document(yaml: text, links: links))
    }

    static func read(_ bytes: Data, local: Bool) throws -> Self {
        guard local else { return Self(yaml: bytes, links: ConfigurationLinks()) }
        let document = try JSONDecoder().decode(Document.self, from: bytes)
        return Self(yaml: Data(document.yaml.utf8), links: document.links)
    }
}
