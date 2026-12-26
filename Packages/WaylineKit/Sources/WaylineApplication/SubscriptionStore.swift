import Foundation
import Observation
import WaylineDomain

@MainActor @Observable
public final class SubscriptionStore {
    public typealias Fetch = @Sendable (Subscription) async -> Subscription.Update.Result
    public private(set) var items: [Subscription]
    public private(set) var selectedID: UUID?
    public private(set) var busy: Set<UUID> = []
    public private(set) var importing = false
    @ObservationIgnored public var logEvent: ((ApplicationEvent, UUID?, UUID?, LogReason?) -> Void)?
    @ObservationIgnored private var readFailures = [UUID: Set<ApplicationEvent>]()
    @ObservationIgnored private var refreshing = [UUID: UUID]()

    private func emit(_ event: ApplicationEvent, _ id: UUID?, _ operation: UUID?, _ reason: LogReason? = nil) {
        logEvent?(event, id, operation, reason)
    }

    private func report(_ event: ApplicationEvent, for id: UUID, failure: LogReason?) {
        if let failure {
            if readFailures[id, default: []].insert(event).inserted { emit(event, id, nil, failure) }
        } else if readFailures[id]?.remove(event) != nil {
            if readFailures[id]?.isEmpty == true { readFailures[id] = nil }
            let resolved: ApplicationEvent = switch event {
            case .catalogFailed: .catalogRecovered
            case .overridesBlocked: .overridesRecovered
            default: .documentRecovered
            }
            emit(resolved, id, nil)
        }
    }

    private func reportReadError(_ error: Error, event: ApplicationEvent, item: Subscription) {
        guard !Task.isCancelled, !(error is CancellationError), (error as? SourceIssue) != .stale,
              item.cacheID != nil, items.contains(where: { $0.id == item.id && $0.cacheID == item.cacheID })
        else { return }
        let reason: LogReason = error is DecodingError ? .invalid : .classify(error)
        report(event, for: item.id, failure: reason)
    }
    public var errorMessage: String?
    public private(set) var loadFailed = false
    // Hand the already validated result to the next detail refresh, once.
    @ObservationIgnored private var savedDocument: SourceDocument?
    public private(set) var revisions: [UUID: Int] = [:]
    public private(set) var editing: UUID?
    private let repository: (any SubscriptionRepository)?
    private let fetch: @Sendable (Subscription) async -> SubscriptionDownload
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]

    public init(items: [Subscription], fetch: @escaping Fetch) {
        self.items = items
        selectedID = items.first?.id
        repository = nil
        self.fetch = { SubscriptionDownload(await fetch($0)) }
    }

    public init(repository: any SubscriptionRepository) {
        self.repository = repository
        fetch = { await repository.fetch($0) }
        items = []
        reload()
    }

    public func reload() {
        guard let repository else { return }
        savedDocument = nil
        do {
            items = try repository.load()
            let live = Set(items.map(\.id))
            readFailures = readFailures.filter { live.contains($0.key) }
            selectedID = items.first?.id
            loadFailed = false
            emit(.sourcesReloaded, nil, nil)
            errorMessage = nil
        } catch {
            loadFailed = true
            emit(.sourcesReadFailed, nil, nil)
            errorMessage = String(localized: "无法读取配置来源，已暂停写入以保护原有数据。", table: "Subscriptions")
        }
    }

    public func displayLabel(for item: Subscription) -> String {
        let matches = items.filter { $0.name == item.name }
        guard matches.count > 1, let index = matches.firstIndex(where: { $0.id == item.id }) else { return item.name }
        return "\(item.name) (\(index + 1))"
    }

    public var selected: Subscription? { items.first { $0.id == selectedID } }

    public func select(_ id: UUID) {
        if items.contains(where: { $0.id == id }) { selectedID = id }
    }

    @discardableResult
    private func commit(_ next: [Subscription], checking: SourceRevision? = nil) -> Bool {
        guard !loadFailed else { return false }
        do {
            var bounded = next
            for i in bounded.indices where bounded[i].history.count > 100 { bounded[i].limitHistory() }
            try repository?.save(bounded, replacing: items, checking: checking)
            items = bounded
            return true
        } catch SourceIssue.stale {
            loadFailed = true
            errorMessage = String(localized: "配置来源已在其他窗口或实例中更改。已暂停写入，请重新载入。", table: "Subscriptions")
            return false
        } catch {
            errorMessage = (error as? SourceIssue)?.message ?? Subscription.Failure.storage.message
            return false
        }
    }

    private var previewAddresses: [UUID: URL] = [:]

    public func address(for item: Subscription) throws -> URL? {
        guard !item.isLocal else { return nil }
        if let repository { return try repository.address(item.id) }
        return previewAddresses[item.id] ?? URL(string: "https://example.org/sub/" + item.id.uuidString)
    }

    public func changeAddress(_ text: String, previous: URL, id: UUID) -> Bool {
        guard let item = items.first(where: { $0.id == id }), let url = subscriptionURL(text) else { return false }
        return updateSubscription(item, url: url, previous: previous, name: item.name, automatic: item.automatic, hours: item.hours)
    }

    public func updateSubscription(_ original: Subscription, url: URL, previous: URL, name: String,
                                   automatic: Bool, hours: Int) -> Bool {
        let id = original.id
        guard !loadFailed, !busy.contains(id), editing != id,
              let index = items.firstIndex(where: { $0.id == id && !$0.isLocal }),
              let host = subscriptionURL(url.absoluteString)?.host else { return false }
        var item = items[index]
        guard item.addressRevision == original.addressRevision, item.name == original.name,
              item.hours == original.hours, item.automatic == original.automatic else {
            errorMessage = SourceIssue.stale.message
            return false
        }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        item.name = title.isEmpty ? host : title
        if item.name != original.name || title.isEmpty { item.awaitingTitle = title.isEmpty ? true : nil }
        item.automatic = automatic
        item.hours = hours
        guard item.name == host || safeSourceName(item.name, address: url) else {
            errorMessage = String(localized: "来源名称不能包含订阅地址或凭据。", table: "Subscriptions")
            return false
        }
        if url.absoluteString == previous.absoluteString {
            guard (try? address(for: item))?.absoluteString == previous.absoluteString else {
                errorMessage = SourceIssue.stale.message
                return false
            }
            guard item != items[index] else { return true }
            var next = items
            next[index] = item
            guard commit(next) else { return false }
            emit(.sourceEdit, id, nil)
            return true
        }
        item.host = host
        item.addressRevision = UUID()
        do {
            if let repository { try repository.replaceAddress(url, previous: previous, item: item, replacing: items) }
            else { previewAddresses[id] = url }
            items[index] = item
            emit(.sourceEdit, id, nil)
            refresh(id)
            return true
        } catch {
            errorMessage = (error as? SourceIssue)?.message ?? Subscription.Failure.storage.message
            return false
        }
    }

    public func addSource(_ url: URL, name: String = "", automatic: Bool = true, hours: Int = 12) -> Bool {
        guard let host = subscriptionURL(url.absoluteString)?.host else { return false }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var item = Subscription(name: title.isEmpty ? host : title, host: host, automatic: automatic, hours: hours)
        if title.isEmpty { item.awaitingTitle = true }
        return add(item, url: url)
    }

    @discardableResult
    public func add(_ item: Subscription, url: URL? = nil) -> Bool {
        guard !loadFailed, !item.isLocal, !items.contains(where: { $0.id == item.id }) else { return false }
        var added = false
        var reason: LogReason = .invalid
        defer { if !added { emit(.sourceAddFailed, nil, nil, reason) } }
        if let repository {
            guard let url, subscriptionURL(url.absoluteString)?.host == item.host else { return false }
            guard item.name == item.host || safeSourceName(item.name, address: url) else {
                errorMessage = String(localized: "来源名称不能包含订阅地址或凭据。", table: "Subscriptions")
                return false
            }
            do { try repository.register(item.id, url: url) }
            catch {
                reason = .credentials
                errorMessage = Subscription.Failure.credentials.message
                return false
            }
        }
        guard commit(items + [item]) else {
            reason = loadFailed ? .stale : .storage
            try? repository?.discard(item.id)
            return false
        }
        if repository == nil { previewAddresses[item.id] = url }
        selectedID = item.id
        added = true
        emit(.sourceAdded, item.id, nil)
        refresh(item.id)
        return true
    }

    /// Consumer-owned references must be released before their source disappears.
    public var canLoadDocuments: Bool { repository != nil }
    public var nodeBlocker: ((UUID, Set<String>) -> String?)?

    private func removalIssue(_ result: SubscriptionDownload, owner: UUID) -> String? {
        for token in result.removedResources {
            if let reason = resourceBlocker?(token) { return reason }
        }
        return result.removedNodeNames.isEmpty ? nil : nodeBlocker?(owner, result.removedNodeNames)
    }

    public var resourceBlocker: ((String) -> String?)?
    public var configurationBlocker: ((UUID) -> String?)?
    public var removalBlocker: ((UUID) -> String?)?

    public func remove(_ id: UUID) {
        if let reason = configurationBlocker?(id) ?? removalBlocker?(id) {
            emit(.sourceBlocked, id, nil)
            errorMessage = reason
            return
        }
        guard editing != id, let index = items.firstIndex(where: { $0.id == id }),
              !(items[index].isLocal && busy.contains(id)) else { return }
        guard commit(items.filter { $0.id != id }) else { emit(.sourceWriteFailed, id, nil); return }
        readFailures[id] = nil
        if let operation = refreshing.removeValue(forKey: id) { emit(.updateCancelled, id, operation) }
        emit(.sourceRemoved, id, nil)
        if savedDocument?.id == id { savedDocument = nil }
        tasks.removeValue(forKey: id)?.cancel()
        busy.remove(id)
        if selectedID == id {
            selectedID = items.isEmpty ? nil : items[min(index, items.count - 1)].id
        }
        do { try repository?.discard(id) }
        catch {
            emit(.sourceCleanupFailed, nil, nil)
            errorMessage = String(localized: "配置来源已移除，但未能完整清理本地文件。", table: "Subscriptions")
        }
    }

    public func edit(_ id: UUID, change: (inout Subscription) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var next = items
        change(&next[index])
        if next[index].name != items[index].name {
            guard safeSourceName(next[index].name) else {
                errorMessage = String(localized: "来源名称不能包含订阅地址或控制字符。", table: "Subscriptions")
                return
            }
            next[index].awaitingTitle = nil
        }
        guard next != items else { return }
        let saved = commit(next)
        emit(saved ? .sourceEdit : .sourceWriteFailed, id, nil)
    }

    public func createLocal(name: String, copying document: SourceDocument? = nil) async {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !importing, !loadFailed, let repository, !title.isEmpty, safeSourceName(title),
              !title.contains("/"), document?.mergeBlocked != true else {
            errorMessage = String(localized: "请检查配置名称和内容。", table: "Subscriptions")
            return
        }
        importing = true
        defer { importing = false }
        var item = Subscription(name: title, host: "", artwork: .file, automatic: false)
        item.createdLocally = true
        var created = false
        var failure: LogReason = .storage
        defer {
            let action: ApplicationEvent = document == nil ? .localCreated : .localCopied
            emit(created ? action : .localImportFailed, created ? item.id : nil, nil, created ? nil : failure)
        }
        do {
            let result = try await repository.createLocal(item, copying: document)
            guard finish(item.id, result, automatic: false, inserting: item) else {
                try? repository.discard(item.id)
                return
            }
            created = true
            selectedID = item.id
        } catch {
            failure = .classify(error)
            errorMessage = String(localized: "无法新建本地配置，请检查内容和存储权限。", table: "Subscriptions")
        }
    }

    public func importFiles(_ urls: [URL], replacing id: UUID? = nil) async {
        guard !loadFailed, !importing, let repository else { return }
        let target = items.first { $0.id == id && $0.isLocal }
        if let id {
            guard editing != id, urls.count == 1, target != nil, busy.insert(id).inserted else { return }
        }
        importing = true
        defer {
            importing = false
            if let id { busy.remove(id) }
        }
        var failures = [String]()
        let operation = UUID()
        for url in urls {
            let item = target ?? Subscription(localFile: url)
            var imported = false
            var failure: LogReason = .storage
            defer {
                let action: ApplicationEvent = target == nil ? .localImported : .localReplaced
                emit(imported ? action : .localImportFailed, imported ? item.id : id, operation, imported ? nil : failure)
            }
            let response: SubscriptionDownload
            do {
                response = try await repository.importFile(url, for: item)
            } catch {
                failure = .classify(error)
                let reason = error as? Subscription.Failure ?? .storage
                failures.append(reason.message)
                if let id { finish(id, .init(.failed(reason)), automatic: false) }
                continue
            }
            if let reason = removalIssue(response, owner: item.id) {
                failure = .conflict
                failures.append(reason)
                continue
            }
            let newItem = target == nil ? item : nil
            guard target == nil || items.contains(where: { $0.id == item.id && $0.cacheID == item.cacheID }) else {
                failure = .stale
                failures.append(SourceIssue.stale.message)
                continue
            }
            if finish(item.id, response, automatic: false, inserting: newItem, filename: url.lastPathComponent) {
                imported = true
                selectedID = item.id
            } else {
                if newItem != nil { try? repository.discard(item.id) }
                failures.append(Subscription.Failure.storage.message)
            }
        }
        if let first = failures.first {
            errorMessage = urls.count == 1 ? first : String(localized: "共选中 \(urls.count) 个文件，\(failures.count) 个导入失败。\n", table: "Subscriptions") + first
        }
    }

    public func refresh(_ id: UUID, automatic: Bool = false) {
        guard !loadFailed, editing != id, let item = items.first(where: { $0.id == id }), !item.isLocal, busy.insert(id).inserted else { return }
        let operation = UUID()
        refreshing[id] = operation
        emit(automatic ? .scheduledRefreshStarted : .refreshStarted, id, operation)
        tasks[id] = Task { [fetch, weak self] in
            let response = await fetch(item)
            guard let self, self.refreshing[id] == operation else { return }
            defer {
                self.busy.remove(id)
                self.tasks[id] = nil
                self.refreshing[id] = nil
            }
            guard !Task.isCancelled else { self.emit(.updateCancelled, id, operation); return }
            guard self.items.contains(where: { $0.id == id && $0.cacheID == item.cacheID }) else {
                self.emit(.updateSuperseded, id, operation, .stale)
                return
            }
            var reason: LogReason?
            let success = self.finish(id, response, automatic: automatic) { reason = $0 }
            if success {
                self.emit(response.result == .unchanged ? .unchanged : .updated, id, operation)
            } else if reason == .stale {
                self.emit(.updateSuperseded, id, operation, .stale)
            } else {
                self.emit(automatic ? .scheduledUpdateFailed : .updateFailed, id, operation, reason ?? .storage)
                if item.cacheID != nil && !self.loadFailed &&
                    self.items.contains(where: { $0.id == id && $0.cacheID == item.cacheID }) {
                    self.emit(.cacheRetained, id, operation)
                }
            }
        }
    }

    @discardableResult
    private func finish(_ id: UUID, _ response: SubscriptionDownload, automatic: Bool,
                        inserting newItem: Subscription? = nil, filename: String? = nil,
                        failed: (LogReason) -> Void = { _ in }) -> Bool {
        var next = items
        if let newItem { next.append(newItem) }
        guard let index = next.firstIndex(where: { $0.id == id }) else { return false }
        var current = next[index]
        let old = current.cacheID
        let previousSize = current.sizeKB
        var result = response.result
        // Publish the new cache version only after both writes succeed.
        if let bytes = response.content, let repository {
            let version = UUID()
            do {
                try repository.writeCache(bytes, for: id, version: version)
                current.cacheID = version
            } catch { result = .failed(.storage) }
        }
        if newItem != nil && current.cacheID == nil { return false }
        if result.problem == nil, repository != nil {
            current.editedSizeKB = nil
            if let filename { current.localFilename = filename }
            if current.awaitingTitle == true {
                current.name = response.title ?? current.host
                current.awaitingTitle = nil
            }
            current.usage = response.usage
            current.expiry = nil
            current.expiresAt = response.expiry
            current.targetKindChanged = response.targetKindChanged ? true : nil
        }
        if newItem?.createdLocally != true {
            current.history.insert(.init(.now, automatic: automatic, result: result,
                                         previousSize: previousSize), at: 0)
        } else if case .downloaded(let size) = result {
            current.cachedSizeKB = size
        }
        if let size = current.history.first?.sizeKB { current.cachedSizeKB = size }
        next[index] = current
        let saved = commit(next, checking: response.baseRevision)
        if old != current.cacheID, let obsolete = saved ? old : current.cacheID {
            try? repository?.removeCache(for: id, version: obsolete)
        }
        if !saved { failed(loadFailed ? .stale : .storage) }
        else if case .timeout = result { failed(.timeout) }
        else if case .failed(let error) = result { failed(.classify(error)) }
        return saved && result.problem == nil
    }

    public func payloadNodes(_ yaml: String, validating: Bool = true) async throws -> [SourceRow] {
        guard let repository else { throw Subscription.Failure.storage }
        return try await repository.payloadNodes(yaml, validating: validating)
    }

    public func draft(_ kind: ResourceKind, yaml: String, fields: [String: String] = [:]) throws -> SourceRow {
        guard let repository else { throw Subscription.Failure.storage }
        return try repository.draft(kind, yaml: yaml, fields: fields)
    }

    public func catalog(for item: Subscription) async throws -> ConfigurationCatalog {
        guard let repository else { throw Subscription.Failure.storage }
        let revision = revisions[item.id, default: 0]
        let label = displayLabel(for: item)
        let catalog: ConfigurationCatalog
        do { catalog = try await repository.catalog(item, label: label, revision: revision) }
        catch { reportReadError(error, event: .catalogFailed, item: item); throw error }
        guard !loadFailed, revision == revisions[item.id, default: 0],
              let current = items.first(where: { $0.id == item.id }),
              current.cacheID == item.cacheID, displayLabel(for: current) == label else { throw SourceIssue.stale }
        report(.catalogFailed, for: item.id, failure: nil)
        if !item.isLocal {
            report(.overridesBlocked, for: item.id, failure: catalog.blocked && catalog.overrideDigest != nil ? .conflict : nil)
        }
        return catalog
    }

    public func discardEditingCache() {
        savedDocument = nil
        repository?.discardEditingCache()
    }

    public func runtimeDocument(for item: Subscription, plan: EffectiveConfiguration) async throws -> SourceDocument {
        let doc = try await document(for: item, cacheForEditing: false)
        guard let repository else { throw Subscription.Failure.storage }
        let staged = try await repository.runtimeDocument(doc, plan: plan)
        try Task.checkCancellation()
        guard revisions[item.id, default: 0] == doc.revision,
              items.contains(where: { $0.id == item.id && $0.cacheID == doc.version }) else { throw SourceIssue.stale }
        return staged
    }

    public func document(for item: Subscription, cacheForEditing: Bool = true) async throws -> SourceDocument {
        guard let repository else { throw Subscription.Failure.storage }
        let revision = revisions[item.id, default: 0]
        guard items.contains(where: { $0.id == item.id && $0.cacheID == item.cacheID }) else { throw SourceIssue.stale }
        if let saved = savedDocument {
            savedDocument = nil
            if saved.id == item.id, saved.version == item.cacheID, saved.revision == revision { return saved }
        }
        var result: SourceDocument
        do { result = try await repository.document(item, cacheForEditing: cacheForEditing) }
        catch { reportReadError(error, event: .documentFailed, item: item); throw error }
        guard revision == revisions[item.id, default: 0], items.contains(where: { $0.id == item.id && $0.cacheID == item.cacheID }) else { throw SourceIssue.stale }
        report(.documentFailed, for: item.id, failure: nil)
        if !result.local {
            let problem: LogReason? = result.damagedOverrides ? .invalid : result.mergeBlocked && result.overrideDigest != nil ? .conflict : nil
            report(.overridesBlocked, for: item.id, failure: problem)
        }
        if result.local {
            for kind in ResourceKind.allCases {
                for i in result[kind].indices { result.resources[kind]?[i].origin = .added }
            }
        }
        result.revision = revision
        return result
    }

    public func beginEditing(_ document: SourceDocument) -> Bool {
        guard document.revision == revisions[document.id, default: 0], !loadFailed, editing == nil, !busy.contains(document.id),
              items.contains(where: { $0.id == document.id && $0.cacheID == document.version }) else { return false }
        editing = document.id
        return true
    }

    public func endEditing(_ id: UUID) {
        if editing == id { editing = nil }
    }

    // A local edit is not a refresh. Keep the schedule, traffic data and download history intact.
    public func save(_ change: SourceChange, document: SourceDocument) async throws {
        do {
            if let event = try await saveChange(change, document: document) { emit(event, document.id, nil) }
        } catch {
            if !(error is CancellationError) { emit(.editFailed, document.id, nil, .classify(error)) }
            throw error
        }
    }

    private func saveChange(_ change: SourceChange, document: SourceDocument) async throws -> ApplicationEvent? {
        let id = document.id
        guard !loadFailed, let repository, editing == id, document.revision == revisions[id, default: 0],
              let source = items.first(where: { $0.id == id && $0.cacheID == document.version }),
              busy.insert(id).inserted else { throw SourceIssue.stale }
        defer { busy.remove(id) }
        if case .delete(let kind, let indices) = change, kind != .rules {
            for i in indices where document[kind].indices.contains(i) {
                if kind == .nodes, let reason = nodeBlocker?(id, [document[kind][i].key(kind)]) {
                    throw SourceIssue.invalid(reason)
                }
                let token = ConfigurationCatalog.identity(document, document[kind][i], kind)
                if let reason = resourceBlocker?(token) { throw SourceIssue.invalid(reason) }
            }
        }
        let direct: Bool
        if case .raw = change { direct = true } else { direct = document.local && source.isLocal }
        if !direct {
            var saved = try await repository.saveOverrides(change, document: document)
            revisions[id, default: 0] += 1
            saved.revision = revisions[id, default: 0]
            savedDocument = saved
            report(.overridesBlocked, for: id, failure: saved.mergeBlocked ? .conflict : nil)
            switch change {
            case .enable(let enabled): return enabled ? .overridesOn : .overridesOff
            case .clear: return .overridesCleared
            default: return .overridesSaved
            }
        }
        let result = try await repository.prepareEdit(change, document: document, for: source)
        guard editing == id, let index = items.firstIndex(where: {
            $0.id == id && $0.cacheID == document.version
        }) else { throw SourceIssue.stale }
        if result.result == .unchanged { return nil }
        if let reason = removalIssue(result, owner: id) { throw SourceIssue.invalid(reason) }
        guard let bytes = result.content, case .downloaded(let size) = result.result else {
            throw Subscription.Failure.storage
        }
        var next = items
        let version = UUID()
        try repository.writeCache(bytes, for: id, version: version)
        next[index].cacheID = version
        next[index].editedSizeKB = size
        next[index].targetKindChanged = nil
        guard commit(next, checking: SourceRevision(document)) else {
            try? repository.removeCache(for: id, version: version)
            throw Subscription.Failure.storage
        }
        try? repository.removeCache(for: id, version: document.version)
        return .localSaved
    }

    public func refreshDue(at now: Date) {
        for item in items where !item.isLocal && (item.nextUpdate.map({ $0 <= now }) ?? item.automatic) {
            guard tasks.count < 3 else { break }
            refresh(item.id, automatic: true)
        }
    }
}

extension SubscriptionStore {
    public struct HistoryEntry: Identifiable {
        public var id: UUID { event.id }
        public let name: String
        public let local: Bool
        public let event: Subscription.Update
    }

    public func updateHistory(source: UUID? = nil, limit: Int = .max) -> [HistoryEntry] {
        var entries = [HistoryEntry]()
        for item in items where source == nil || source == item.id {
            let name = displayLabel(for: item)
            entries += item.history.prefix(limit).map { HistoryEntry(name: name, local: item.isLocal, event: $0) }
        }
        entries.sort { $0.event.date > $1.event.date }
        return Array(entries.prefix(limit))
    }
}
