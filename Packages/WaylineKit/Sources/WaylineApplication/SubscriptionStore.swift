import Foundation
import Observation
import WaylineDomain

public struct SubscriptionSettings: Sendable {
    public let previous: URL
    public var name: String
    public var automatic: Bool
    public var hours: Int
    public var usagePercent: Int?
    public var daysBeforeExpiry: Int?

    public init(_ source: Subscription, previous: URL) {
        self.previous = previous
        name = source.name
        automatic = source.automatic
        hours = source.hours
        usagePercent = source.reminders?.usagePercent
        daysBeforeExpiry = source.reminders?.daysBeforeExpiry
    }

    fileprivate func apply(to item: inout Subscription, address: URL) throws {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = address.host else { throw Subscription.Failure.credentials }
        let value = title.isEmpty ? host : title
        for url in [previous, address] where value != url.host && !safeSourceName(value, address: url) {
            throw SourceIssue.invalid(String(localized: "来源名称不能包含订阅地址或凭据。", table: "Subscriptions"))
        }
        if value != item.name || title.isEmpty { item.awaitingTitle = title.isEmpty ? true : nil }
        item.name = value
        item.automatic = automatic
        item.hours = hours
        item.setReminderThresholds(usagePercent: usagePercent, daysBeforeExpiry: daysBeforeExpiry)
    }
}

private extension Subscription {
    mutating func setReminderThresholds(usagePercent: Int?, daysBeforeExpiry: Int?) {
        var value = Reminders(usagePercent: usagePercent, daysBeforeExpiry: daysBeforeExpiry)
        value.keepReceipts(from: reminders)
        reminders = usagePercent == nil && daysBeforeExpiry == nil ? nil : value
    }
}

@MainActor @Observable
public final class SubscriptionStore {
    public typealias Fetch = @Sendable (Subscription) async -> Subscription.Update.Result
    public private(set) var items: [Subscription]
    public private(set) var selectedID: UUID?
    public private(set) var busy: Set<UUID> = []

    /// One user-initiated round, independent of the history and scheduled refreshes.
    public struct UpdateBatch: Sendable {
        public fileprivate(set) var ids: [UUID]
        public fileprivate(set) var results = [UUID: Subscription.Update.Result]()
        public var complete: Bool { results.count == ids.count }
        public var failures: [UUID] { ids.filter { results[$0]?.problem != nil } }
        public var unchanged: Int { results.values.filter { $0 == .unchanged }.count }
        public var updated: Int { results.count - unchanged - failures.count }
    }
    public private(set) var updateBatch: UpdateBatch?
    public private(set) var importing = false
    @ObservationIgnored public var logEvent: ((ApplicationEvent, UUID?, UUID?, LogReason?) -> Void)?
    @ObservationIgnored public var impactContext: (() -> SubscriptionImpactContext)?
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
    public private(set) var lastChecks = [UUID: SubscriptionSnapshot]()
    @ObservationIgnored public var notify: ((Subscription, Subscription.Reminder) async -> Bool)?
    @ObservationIgnored private var notifying = Set<UUID>()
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
        updateBatch = nil
        lastChecks.removeAll()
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
            for i in bounded.indices where bounded[i].history.count > 20 { bounded[i].limitHistory() }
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

    public func updateSettings(_ original: Subscription, settings: SubscriptionSettings) throws {
        let id = original.id
        guard !loadFailed, !busy.contains(id), editing != id,
              let index = items.firstIndex(where: { $0.id == id && !$0.isLocal }) else { throw SourceIssue.stale }
        let item = items[index]
        guard item.addressRevision == original.addressRevision, item.name == original.name,
              item.hours == original.hours, item.automatic == original.automatic,
              item.reminders?.usagePercent == original.reminders?.usagePercent,
              item.reminders?.daysBeforeExpiry == original.reminders?.daysBeforeExpiry,
              try address(for: item) == settings.previous else { throw SourceIssue.stale }
        var next = items
        try settings.apply(to: &next[index], address: settings.previous)
        guard next != items else { return }
        guard commit(next) else { throw Subscription.Failure.storage }
        emit(.sourceEdit, id, nil)
        checkReminders(for: next[index], at: .now)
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

    public func removalReason(for id: UUID) -> String? {
        guard !loadFailed, let item = items.first(where: { $0.id == id }),
              editing != id, !(item.isLocal && busy.contains(id)) else { return SourceIssue.stale.message }
        return configurationBlocker?(id) ?? removalBlocker?(id)
    }

    public func removalReferences(for id: UUID) -> [SubscriptionImpact.Step] {
        impactContext?().removalReferences(to: id) ?? []
    }

    public func remove(_ id: UUID, retaining confirmed: [SubscriptionImpact.Step] = []) {
        if let reason = removalReason(for: id) {
            emit(.sourceBlocked, id, nil)
            errorMessage = reason
            return
        }
        guard removalReferences(for: id) == confirmed else {
            errorMessage = String(localized: "请先核对受影响的引用。", table: "Subscriptions")
            return
        }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard commit(items.filter { $0.id != id }) else { emit(.sourceWriteFailed, id, nil); return }
        readFailures[id] = nil
        lastChecks[id] = nil
        updateBatch?.ids.removeAll { $0 == id }
        updateBatch?.results[id] = nil
        if updateBatch?.ids.isEmpty == true { updateBatch = nil }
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

    public func previewImport(_ url: URL) async throws -> SubscriptionImport {
        guard !loadFailed, let repository else { throw Subscription.Failure.storage }
        let item = Subscription(localFile: url)
        let result = try await repository.prepareImport(url, for: item)
        try Task.checkCancellation()
        guard let (summary, bytes) = result.localSummary else { throw Subscription.Failure.invalid }
        return SubscriptionImport(item: item, summary: summary, byteCount: bytes, download: result)
    }

    public func confirmImport(_ preview: SubscriptionImport, name: String, operation: UUID = UUID()) throws {
        var item = preview.item
        guard !loadFailed, let repository, !items.contains(where: { $0.id == item.id }) else { throw SourceIssue.stale }
        if let issue = SubscriptionImport.nameIssue(name) { throw SourceIssue.invalid(issue) }
        item.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try repository.registerLocal(item.id)
            guard finish(item.id, preview.download, automatic: false, inserting: item) else {
                try repository.discard(item.id)
                throw Subscription.Failure.storage
            }
            selectedID = item.id
            emit(.localImported, item.id, operation)
        } catch {
            emit(.localImportFailed, nil, operation, .classify(error))
            throw Subscription.Failure.storage
        }
    }

    public func importFiles(_ urls: [URL]) async {
        guard !loadFailed, !importing, repository != nil else { return }
        importing = true
        defer { importing = false }
        var failures = [String]()
        let operation = UUID()
        for url in urls {
            do {
                let preview: SubscriptionImport
                do { preview = try await previewImport(url) }
                catch {
                    emit(.localImportFailed, nil, operation, .classify(error))
                    throw error
                }
                try confirmImport(preview, name: preview.item.name, operation: operation)
            } catch {
                failures.append((error as? SourceIssue)?.message ?? (error as? Subscription.Failure ?? .storage).message)
            }
        }
        if let first = failures.first {
            errorMessage = urls.count == 1 ? first : String(localized: "共选中 \(urls.count) 个文件，\(failures.count) 个导入失败。\n", table: "Subscriptions") + first
        }
    }

    public func preview(_ action: SubscriptionReplacement, for item: Subscription,
                        settings: SubscriptionSettings? = nil) async throws -> SubscriptionPreview {
        guard let repository, !loadFailed, editing != item.id, !busy.contains(item.id),
              items.contains(item) else { throw SourceIssue.stale }
        let previous = try address(for: item)
        var edited: Subscription?
        if case .address(let url) = action {
            guard let host = subscriptionURL(url.absoluteString)?.host, previous != nil, previous != url else {
                throw SourceIssue.invalid(String(localized: "请输入不同的新订阅地址。", table: "Subscriptions"))
            }
            if let settings {
                guard settings.previous == previous else { throw SourceIssue.stale }
                var candidate = item
                try settings.apply(to: &candidate, address: url)
                edited = candidate
            } else if item.name != host && !safeSourceName(item.name, address: url) {
                throw SourceIssue.invalid(String(localized: "来源名称不能包含订阅地址或凭据。", table: "Subscriptions"))
            }
        }
        let raw = try await repository.candidate(action, for: item)
        return try await reviewed(raw, item: item, action: action, previous: previous, edited: edited)
    }

    public func recheck(_ preview: SubscriptionPreview) async throws -> SubscriptionPreview {
        try await reviewed(preview.download, item: preview.source, action: preview.action,
                           previous: preview.previousAddress, edited: preview.editedSource)
    }

    private func reviewed(_ raw: SubscriptionDownload, item: Subscription, action: SubscriptionReplacement,
                          previous: URL?, edited: Subscription?) async throws -> SubscriptionPreview {
        let result = try await evaluate(raw, for: item)
        var event = Subscription.Update(.now, automatic: false, result: raw.result, previousSize: item.sizeKB)
        event.change = result.change
        event.restored = action == .restore ? true : nil
        if case .address = action { event.replacedAddress = true }
        return SubscriptionPreview(source: item, action: action, blocked: blocker(result, item, action),
                                   dependencies: result.dependencies, event: event, mergeWarning: result.mergeFailure, download: raw,
                                   previousAddress: previous, editedSource: edited)
    }

    private func evaluate(_ raw: SubscriptionDownload, for item: Subscription) async throws -> SubscriptionDownload {
        if let problem = raw.result.problem { throw SourceIssue.invalid(problem) }
        let response = await analyzed(raw)
        try Task.checkCancellation()
        guard !loadFailed, items.contains(item), editing != item.id,
              raw.baseRevision?.version == item.cacheID else { throw SourceIssue.stale }
        return response
    }

    private func blocker(_ response: SubscriptionDownload, _ item: Subscription,
                         _ action: SubscriptionReplacement) -> String? {
        if let issue = removalIssue(response, owner: item.id) { return issue }
        if action == .restore, let failure = response.mergeFailure { return failure }
        if action == .restore && (response.content == nil || response.change == nil || response.analysisFailed) {
            return String(localized: "无法核验上一版本与当前配置的关联。", table: "Subscriptions")
        }
        return nil
    }

    /// Re-evaluate the reviewed bytes against live dependencies. Never fetch again on confirmation.
    public func confirm(_ preview: SubscriptionPreview, pauseAutomatic: Bool = true) async throws {
        let item = preview.source, id = item.id
        guard preview.blocked == nil, !loadFailed, editing != id, items.contains(item),
              busy.insert(id).inserted else { throw SourceIssue.stale }
        defer { busy.remove(id) }
        let response = try await evaluate(preview.download, for: item)
        if let reason = blocker(response, item, preview.action) { throw SourceIssue.invalid(reason) }
        guard response.change == preview.change, response.mergeFailure == preview.mergeWarning,
              try address(for: item) == preview.previousAddress else {
            throw SourceIssue.stale
        }
        errorMessage = nil
        guard finish(id, response, automatic: false, preview: preview, pauseAutomatic: pauseAutomatic) else {
            emit(.sourceWriteFailed, id, nil)
            throw SourceIssue.invalid(errorMessage ?? Subscription.Failure.storage.message)
        }
        emit(item.isLocal ? .localReplaced : .updated, id, nil)
    }

    private func analyzed(_ response: SubscriptionDownload) async -> SubscriptionDownload {
        guard response.comparison != nil else { return response }
        return await (impactContext?() ?? SubscriptionImpactContext()).analyze(response)
    }

    public func refreshAll() {
        let ids = items.filter { !$0.isLocal }.map(\.id)
        guard !loadFailed, !ids.isEmpty, !ids.contains(where: { busy.contains($0) || editing == $0 }) else { return }
        updateBatch = UpdateBatch(ids: ids)
        for id in ids { refresh(id) }
    }

    public func dismissUpdateBatch() { updateBatch = nil }

    public func refresh(_ id: UUID, automatic: Bool = false) {
        guard !loadFailed, editing != id, let item = items.first(where: { $0.id == id }), !item.isLocal, busy.insert(id).inserted else { return }
        let inBatch = !automatic && updateBatch?.ids.contains(id) == true &&
            (updateBatch?.results[id] == nil || updateBatch?.results[id]?.problem != nil)
        if inBatch { updateBatch?.results[id] = nil }
        let operation = UUID()
        refreshing[id] = operation
        emit(automatic ? .scheduledRefreshStarted : .refreshStarted, id, operation)
        tasks[id] = Task { [fetch, weak self] in
            let downloaded = await fetch(item)
            let response = await self?.analyzed(downloaded) ?? downloaded
            guard let self, self.refreshing[id] == operation else { return }
            // Count a download only after its cache and metadata have been published.
            var outcome = Subscription.Update.Result.failed(.storage)
            defer {
                if inBatch { self.updateBatch?.results[id] = outcome }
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
            let success = self.finish(id, response, automatic: automatic) { failure, result in
                reason = failure
                outcome = result
            }
            if success {
                outcome = response.result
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
                        preview: SubscriptionPreview? = nil, pauseAutomatic: Bool = false,
                        failed: (LogReason, Subscription.Update.Result) -> Void = { _, _ in }) -> Bool {
        var next = items
        if let newItem { next.append(newItem) }
        guard let index = next.firstIndex(where: { $0.id == id }) else { return false }
        var current = next[index]
        let original = current
        let old = current.cacheID
        let restoring = preview?.action == .restore
        var replacement: URL?
        if case .address(let url) = preview?.action {
            replacement = url
            if let edited = preview?.editedSource { current = edited }
        }
        let now = Date.now
        let previousSize = current.sizeKB
        var result = response.result
        // Publish the new cache version only after both writes succeed.
        if let bytes = response.content, let repository {
            let version = UUID()
            do {
                try repository.writeCache(bytes, for: id, version: version)
                current.cacheID = version
            } catch {
                if preview != nil { return false }
                result = .failed(.storage)
            }
        }
        if newItem != nil && current.cacheID == nil { return false }
        if result.problem == nil, repository != nil {
            current.editedSizeKB = nil
            if let filename { current.localFilename = filename }
            if case .file(let url) = preview?.action { current.localFilename = url.lastPathComponent }
            if restoring {
                current.localFilename = current.previousVersion?.filename
                if !current.isLocal && pauseAutomatic { current.automatic = false }
            }
            if let replacement {
                current.host = replacement.host ?? current.host
                current.addressRevision = UUID()
                current.previousVersion = nil
                current.awaitingTitle = nil
            } else if let old, old != current.cacheID, restoring || response.change?.changed == true {
                current.previousVersion = .init(original, version: old)
            }
            if old != current.cacheID || replacement != nil { current.versionDate = now }
            if current.awaitingTitle == true && !restoring {
                current.name = response.title ?? current.host
                current.awaitingTitle = nil
            }
            if !restoring {
                current.usage = response.usage
                current.expiry = nil
                current.expiresAt = response.expiry
            }
            current.reminders?.resetIfNeeded(usage: current.usage, addressChanged: replacement != nil)
            current.targetKindChanged = response.targetKindChanged ? true : nil
        }
        if newItem?.createdLocally != true {
            var event = Subscription.Update(now, automatic: automatic, result: result, previousSize: previousSize)
            event.restored = restoring ? true : nil
            event.replacedAddress = replacement == nil ? nil : true
            if result.problem == nil {
                event.version = current.cacheID
                if let change = response.change {
                    event.hasChanges = change.changed
                    if change.changed || change.unverified { event.change = change }
                } else if old == nil || result == .unchanged { event.hasChanges = false }
            }
            current.history.insert(event, at: 0)
        } else if case .downloaded(let size) = result {
            current.cachedSizeKB = size
        }
        if let size = current.history.first?.sizeKB { current.cachedSizeKB = size }
        next[index] = current
        let saved: Bool
        if let replacement, let previous = preview?.previousAddress, let repository {
            do {
                next[index].limitHistory()
                try repository.replaceAddress(replacement, previous: previous, item: next[index], replacing: items,
                                              checking: response.baseRevision)
                items = next
                saved = true
            } catch {
                errorMessage = (error as? SourceIssue)?.message ?? Subscription.Failure.storage.message
                saved = false
            }
        } else {
            saved = commit(next, checking: response.baseRevision)
        }
        let prior = Set([old, original.previousVersion?.id].compactMap { $0 })
        let retained = Set([current.cacheID, current.previousVersion?.id].compactMap { $0 })
        for obsolete in saved ? prior.subtracting(retained) : retained.subtracting(prior) {
            try? repository?.removeCache(for: id, version: obsolete)
        }
        if saved && old != current.cacheID { lastChecks[id] = nil }
        if saved && result.problem == nil { checkReminders(for: current, at: now) }
        if !saved { failed(loadFailed ? .stale : .storage, .failed(.storage)) }
        else if case .timeout = result { failed(.timeout, result) }
        else if case .failed(let error) = result { failed(.classify(error), result) }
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
        var staged = try await repository.runtimeDocument(doc, plan: plan)
        staged.providerRefresh = item.history.first { !$0.automatic && $0.restored != true && $0.result.problem == nil }?.date
        try Task.checkCancellation()
        guard revisions[item.id, default: 0] == doc.revision,
              items.contains(where: { $0.id == item.id && $0.cacheID == doc.version }) else { throw SourceIssue.stale }
        return staged
    }

    public func originalDocument(for item: Subscription) async throws -> SourceDocument {
        guard let repository else { throw Subscription.Failure.storage }
        let result = try await repository.originalDocument(item)
        try Task.checkCancellation()
        guard !loadFailed, items.contains(where: { $0.id == item.id && $0.cacheID == result.version }) else {
            throw SourceIssue.stale
        }
        return result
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

    public func previewRename(_ resource: LegacyResource, to name: String,
                              document: SourceDocument) async throws -> [LegacyResource] {
        guard let repository, !document.isOriginalSnapshot, !document.local, !loadFailed,
              revisions[document.id, default: 0] == document.revision,
              items.contains(where: { $0.id == document.id && $0.cacheID == document.version })
        else { throw SourceIssue.stale }
        return try await repository.previewRename(resource, to: name, document: document)
    }

    public func beginEditing(_ document: SourceDocument) -> Bool {
        guard !document.isOriginalSnapshot, document.revision == revisions[document.id, default: 0], !loadFailed, editing == nil, !busy.contains(document.id),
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
        guard !document.isOriginalSnapshot, !loadFailed, let repository, editing == id, document.revision == revisions[id, default: 0],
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
        next[index].versionDate = .now
        next[index].editedSizeKB = size
        next[index].targetKindChanged = nil
        guard commit(next, checking: SourceRevision(document)) else {
            try? repository.removeCache(for: id, version: version)
            throw Subscription.Failure.storage
        }
        try? repository.removeCache(for: id, version: document.version)
        return .localSaved
    }

    public func loadLastCheck(for catalog: ConfigurationCatalog) async throws {
        if lastChecks[catalog.id]?.matches(catalog) == true { return }
        let check = try await repository?.lastCheck(catalog)
        guard !Task.isCancelled, isCurrent(catalog), lastChecks[catalog.id]?.matches(catalog) != true else { return }
        lastChecks[catalog.id] = check
    }

    private func isCurrent(_ catalog: ConfigurationCatalog) -> Bool {
        !loadFailed && revisions[catalog.id, default: 0] == catalog.revision &&
            items.contains { $0.id == catalog.id && $0.cacheID == catalog.version }
    }

    public func recordCheck(_ batch: [String: SubscriptionSnapshot.Outcome], date: Date,
                            catalogs: [ConfigurationCatalog]) async throws {
        for catalog in catalogs where isCurrent(catalog) {
            guard let snapshot = SubscriptionSnapshot(catalog: catalog, batch: batch, date: date) else { continue }
            do { try await repository?.saveCheck(snapshot) }
            catch SourceIssue.stale { continue }
            if isCurrent(catalog) { lastChecks[catalog.id] = snapshot }
        }
    }

    public func setReminders(for original: Subscription, automatic: Bool, hours: Int,
                             usagePercent: Int?, daysBeforeExpiry: Int?) throws {
        guard !loadFailed, !original.isLocal, let i = items.firstIndex(where: { $0.id == original.id }),
              items[i].addressRevision == original.addressRevision, items[i].hours == original.hours,
              items[i].automatic == original.automatic,
              items[i].reminders?.usagePercent == original.reminders?.usagePercent,
              items[i].reminders?.daysBeforeExpiry == original.reminders?.daysBeforeExpiry else { throw SourceIssue.stale }
        var next = items
        next[i].setReminderThresholds(usagePercent: usagePercent, daysBeforeExpiry: daysBeforeExpiry)
        next[i].automatic = automatic
        next[i].hours = hours
        if next != items {
            guard commit(next) else { throw Subscription.Failure.storage }
            emit(.sourceEdit, original.id, nil)
        }
        checkReminders(for: next[i], at: .now)
    }

    private func checkReminders(for item: Subscription, at now: Date) {
        guard !loadFailed, let notify, !item.isLocal else { return }
        let due = item.dueReminders(at: now)
        guard !due.isEmpty, notifying.insert(item.id).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            defer { notifying.remove(item.id) }
            for reminder in due {
                guard let latest = items.first(where: { $0.id == item.id }),
                      latest.addressRevision == item.addressRevision,
                      latest.dueReminders(at: now).contains(reminder),
                      await notify(latest, reminder),
                      let i = items.firstIndex(where: { $0.id == item.id }),
                      items[i].addressRevision == item.addressRevision,
                      items[i].dueReminders(at: now).contains(reminder) else { continue }
                var next = items
                next[i].reminders?.acknowledge(reminder)
                commit(next)
            }
        }
    }

    public func refreshDue(at now: Date) {
        for item in items { checkReminders(for: item, at: now) }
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
