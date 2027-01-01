import os
import Foundation
import Testing
import WaylineApplication
import WaylineDomain
import WaylinePersistence

@MainActor struct ApplicationLogTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private var directory: URL { root.appending(path: "Logs") }
    private var files: MaintenanceFiles { MaintenanceFiles(root: root) }
    private var prefs: AdvancedSettings {
        var p = AdvancedSettings()
        p.saveToDisk = true
        return p
    }
    private var date: Date { Date(timeIntervalSince1970: 1_735_689_600) }

    @Test func mihomoLocalHistoryAndSafeCopy() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = LogJournal(repository: files)
        let disk = try #require(journal.disk)
        var options = try JSONDecoder().decode(AdvancedSettings.self, from: JSONEncoder().encode(prefs))
        #expect(!options.saveKernelLogs)
        options.appLevel = .silent
        options.kernelLevel = .warning
        journal.recordMihomo("memory only", level: .warning, preferences: options)
        options.saveKernelLogs = true
        journal.recordMihomo("below threshold", level: .info, preferences: options)
        let message = "[TCP] dial example.org:443 via wl_g_0123456789abcdef0123456789abcdef[示例节点 01]: i/o timeout"
        journal.recordMihomo(message, level: .warning, preferences: options)
        journal.recordMihomo(message, level: .warning, preferences: options)
        journal.recordMihomo("connection refused", level: .warning, preferences: options)
        #expect(LogFilter().rows(journal.events).count == 3)
        #expect(journal.events.count == 4)
        let secrets = ["password=fixture", "Bearer fixture", "api_token: fixture", "private-key: fixture",
                       "-----BEGIN PRIVATE KEY-----\nfixture", "https://user:fixture@example.org"]
        for text in secrets { journal.recordMihomo(text, level: .error, preferences: options) }
        #expect(journal.events.suffix(secrets.count).allSatisfy { !$0.line(redacted: false).contains("fixture") })
        let history = try await disk.history()
        #expect(!history.skipped)
        #expect(history.events.count == 3 + secrets.count)
        #expect(history.events.allSatisfy { $0.source == .core && $0.isMihomo })
        #expect(LogFilter().rows(history.events).first?.all.count == 2)
        for event in [journal.events[1], try #require(history.events.first)] {
            #expect(event.line(redacted: false).contains(message))
            #expect(!event.line(redacted: true).contains("example.org"))
            #expect(!event.line(redacted: true).contains("示例节点"))
        }
        let url = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("fixture") && !text.contains("memory only"))
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func orderedHistoryAndIsolation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = LogJournal(repository: files)
        let disk = try #require(journal.disk)
        let resource = UUID()
        journal.record(.launched, preferences: .init())
        journal.append("模拟事件", .system, source: .helper, preferences: prefs)
        journal.append("内核", .connection, source: .core, preferences: prefs)
        journal.record(.refreshStarted, preferences: prefs)
        disk.flush()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        journal.record(.sourceAdded, link: .configuration(resource), preferences: prefs)
        journal.record(.updateFailed, link: .configuration(resource), preferences: prefs)
        journal.clear()
        disk.flush()
        let reopened = LogJournal(repository: files)
        let records = try await #require(reopened.disk).history().events
        #expect(records.map(\.message) == ["已添加订阅", "手动更新订阅失败"])
        #expect(records.last?.level == .error)
        #expect(records.allSatisfy { $0.source == .app && $0.detail == nil && $0.link == nil })
        let url = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains(resource.uuidString))
        #expect(text.contains("sourceAdded") && text.contains("\"v\":2"))
        #expect(!text.contains("订阅"))
        #expect(reopened.events.isEmpty)
        journal.record(.preferencesSaved, preferences: prefs)
        try await disk.clear()
        #expect(try await disk.history().events.isEmpty)
        #expect(journal.events.map(\.message) == ["已保存日志与隐私偏好", "已清除磁盘日志"])
    }

    @Test func legacyRecoveryAndBoundaries() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "wayline-2025-01-01.log")
        let line = "2025-01-01T00:00:00Z info launched\n"
        let invalid = "2025-01-01T00:00:00Z info unexpected\n2025-01-01T00:00:01Z error launched\n"
        try Data((String(repeating: line, count: 3000) + invalid).utf8).write(to: file)
        try files.record(.diagnosticsChecked, preferences: prefs, now: date.addingTimeInterval(30))
        let full = try files.history()
        #expect(full.events.count == 3001)
        #expect(full.skipped && !full.truncated)
        #expect(full.events.last?.message == "已完成本地诊断")
        let limited = try files.history(before: date, limit: 5)
        #expect(limited.truncated && limited.events.count == 5)
        #expect(limited.events.allSatisfy { $0.message == "Wayline 已启动" })
    }

    @Test func rotationAndRetention() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var p = prefs
        p.maxSizeMB = 1
        p.retentionDays = 2
        try files.record(.launched, preferences: p, now: date)
        let file = directory.appending(path: "wayline-2025-01-01.log")
        try Data(repeating: 10, count: 262_144).write(to: file)
        try files.record(.rulesSaved, preferences: p, now: date)
        #expect(try files.history().events.last?.message == "已保存分流规则")
        p.autoCleanup = false
        try Data(repeating: 10, count: 1_048_576).write(to: file)
        #expect(throws: CocoaError.self) { try files.record(.terminated, preferences: p, now: date) }
        #expect(FileManager.default.fileExists(atPath: file.path))
        p.autoCleanup = true
        try files.record(.terminated, preferences: p, now: date)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try files.history().events.count == 2)
        try files.maintainLogs(preferences: p, now: date.addingTimeInterval(2 * 86400))
        #expect(try files.history().events.isEmpty)
    }

    @Test func refuseSymlinks() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = root.appending(path: "unrelated")
        try Data("unchanged".utf8).write(to: target)
        let link = directory.appending(path: "wayline-2025-01-01.log")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: (any Error).self) { try files.record(.launched, preferences: prefs, now: date) }
        try files.clearLogs()
        #expect(try String(contentsOf: target, encoding: .utf8) == "unchanged")
        #expect(fm.fileExists(atPath: link.path))
    }

    @Test func committedSettingsOnly() {
        let store = SettingsStore(repository: nil)
        var actions = [ApplicationEvent]()
        store.logEvent = { actions.append($0) }
        #expect(store.update { $0.advanced.saveToDisk = true })
        _ = store.update { $0.advanced.saveToDisk = true }
        #expect(actions == [.preferencesSaved])
        #expect(store.update { $0.general.silentLaunch.toggle() })
        #expect(actions.last == .generalSaved)
    }

    @Test func subscriptionEventsDescribeCommittedResults() async throws {
        let item = Subscription(name: "Example", host: "example.org")
        let store = SubscriptionStore(items: [item]) { _ in .timeout }
        var actions = [ApplicationEvent]()
        var operations = [UUID?]()
        var reasons = [LogReason?]()
        store.logEvent = { action, _, op, reason in
            actions.append(action)
            operations.append(op)
            reasons.append(reason)
        }
        store.refresh(item.id, automatic: true)
        for _ in 0..<100 where !store.busy.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(actions == [.scheduledRefreshStarted, .scheduledUpdateFailed])
        #expect(operations.first != nil && operations.first == operations.last)
        #expect(reasons == [nil, .timeout])
        store.edit(item.id) { $0.name = "Example" }
        #expect(actions.count == 2)
        store.edit(item.id) { $0.name = "Example 2" }
        #expect(actions.last == .sourceEdit)
        store.remove(item.id)
        #expect(actions.last == .sourceRemoved)
    }

    @Test func diskThresholdAndDisabledCleanup() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var p = prefs
        p.appLevel = .warning
        try files.record(.preferencesSaved, preferences: p, now: date)
        try files.record(.rulesPaused, preferences: p, now: date)
        try files.record(.settingsConflict, preferences: p, now: date)
        p.appLevel = .silent
        try files.record(.updateFailed, preferences: p, now: date)
        p.saveToDisk = false
        try files.maintainLogs(preferences: p, now: date.addingTimeInterval(864_000))
        #expect(try files.history().events.map(\.level) == [.warning, .error])
    }
}

private struct UnreadableSession: SettingsRepository {
    func loadSettings() throws -> AppSettings { AppSettings() }
    func loadState() throws -> SessionState { throw CocoaError(.fileReadCorruptFile) }
    func saveState(_ state: SessionState) throws { throw CocoaError(.fileWriteUnknown) }
    func saveSettings(_ settings: AppSettings, login: ProxyLogin?) throws {}
    func login(_ id: UUID) throws -> ProxyLogin { throw CredentialFailure.unavailable }
}

extension ApplicationLogTests {
    @Test func correctedStartupBlockOnlyReportsOnce() {
        let store = SettingsStore()
        let power = PowerSession {}
        store.attach(power)
        #expect(store.update {
            $0.systemProxy.automatic = false
            $0.systemProxy.serviceIDs = ["missing"]
        })
        var actions = [ApplicationEvent]()
        store.logEvent = { actions.append($0) }
        store.startCapture(.system)
        #expect(store.startBlock?.issues.isEmpty == false)
        _ = store.update { $0.general.silentLaunch.toggle() }
        _ = store.update { $0.systemProxy.automatic = true }
        _ = store.update { $0.general.silentLaunch.toggle() }
        #expect(store.startBlock?.issues.isEmpty == true)
        #expect(actions.filter { $0 == .startupBlocked || $0 == .startupReady } == [.startupBlocked, .startupReady])
    }

    @Test func temporaryStateIsNotReportedAsSaved() {
        let store = SettingsStore(repository: UnreadableSession())
        var actions = [ApplicationEvent]()
        store.logEvent = { actions.append($0) }
        store.stateChanged = { _,_ in actions.append(.modeChanged) }
        #expect(!store.updateState { $0.mockMode = "全局" })
        #expect(actions == [.stateTemporary])
    }

    @Test func truncatedTailDoesNotConsumeNextLine() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "wayline-2025-01-01.log")
        for tail in ["2025-01-01T00:00:01.1", "2025-01-01T00:00:01Z info ", "{\"v\":2,", "2025-01-01T00:00:01Zjunk info launched"] {
            try Data(tail.utf8).write(to: url)
            try files.record(.rulesSaved, preferences: prefs, now: date)
            let result = try files.history()
            #expect(result.skipped)
            #expect(result.events.map(\.date) == [date])
        }
    }

    @Test func sameTimestampPaginationAndLegacySeparation() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "wayline-2025-01-01.log")
        let line = "2025-01-01T00:00:00Z info launched\n"
        try Data(("2025-01-01T00:00:00Z info rulesSaved\n" + String(repeating: line, count: 10_000)).utf8).write(to: url)
        let page = try files.history()
        #expect(page.events.count == 10_000)
        #expect(LogFilter().rows(Array(page.events.prefix(2))).count == 2)
        let cursor = try #require(page.cursor)
        try files.record(.terminated, preferences: prefs, now: date)
        let more = try files.history(cursor: cursor)
        #expect(more.events.map(\.message) == ["已保存分流规则"])
        #expect(more.cursor == nil)
        #expect(throws: CancellationError.self) { try files.history(cancelled: { true }) }
    }

    @Test func persistentIdentityAndReasons() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = LogJournal(repository: files)
        let operation = UUID(), first = UUID(), second = UUID()
        let disk = try #require(journal.disk)
        for resource in [first, second] {
            journal.record(.updateFailed, link: .configuration(resource), operation: operation,
                           reason: .http(403), preferences: prefs)
        }
        journal.record(.updateFailed, link: .configuration(second), reason: .http(403), preferences: prefs)
        let result = try await disk.history()
        #expect(result.events.count == 3)
        #expect(LogFilter().rows(result.events).count == 3)
        #expect(result.events.allSatisfy { $0.session == journal.session && $0.message.contains("HTTP 403") })
        var filter = LogFilter()
        filter.operation = operation
        #expect(filter.rows(result.events).count == 2)
        filter.operation = nil
        filter.resource = try #require(result.events.last?.resource)
        #expect(filter.resource != second)
        #expect(filter.rows(result.events).count == 2)
        #expect(!result.events[0].line(redacted: true).contains(operation.uuidString))
    }

    @Test func granularRules() {
        var a = PersonalRule(), b = PersonalRule()
        a.exit = .direct
        b.exit = .reject
        var changed = a
        changed.addresses = ["example.org"]
        changed.enabled = false
        changed.exit = .reject
        let delta = ApplicationEvent.ruleChanges(from: [a,b], to: [b,changed])
        #expect(delta.map(\.0) == [.ruleDisabled, .ruleExit, .ruleConditions, .rulesReordered])
        #expect(ApplicationEvent.ruleChanges(from: [a], to: [b]).map(\.0) == [.ruleDeleted, .ruleAdded])
        #expect(ApplicationEvent.ruleChanges(from: [a], to: [a]).isEmpty)
    }

    @Test func boundedWriterLockAndRecovery() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        try #require(fd >= 0 && flock(fd, LOCK_EX) == 0)
        let journal = LogJournal(repository: files)
        let disk = try #require(journal.disk)
        journal.record(.rulesSaved, preferences: prefs)
        #expect(!disk.flush(timeout: 0.01))
        #expect(disk.flush())
        #expect(flock(fd, LOCK_UN) == 0)
        journal.record(.credentialsRestored, preferences: prefs)
        let result = try await disk.history()
        #expect(result.events.map(\.message) == ["局域网认证凭据验证已恢复"])
        #expect(journal.events.contains { $0.message == ApplicationEvent.logRecovered.message.description })
    }
}

extension ApplicationLogTests {
    @Test func concurrentWritersAndBatchRotation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = files, second = files, now = date
        var small = prefs
        small.maxSizeMB = 1
        let configuration = small
        let ids = [UUID(), UUID()]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (number, writer) in [first, second].enumerated() {
                group.addTask {
                    for _ in 0..<12 {
                        let batch = (0..<64).map { _ in
                            AppLogRecord(.rulesSaved, date: now, session: ids[number], operation: UUID())
                        }
                        _ = try writer.appendLogs(batch, preferences: configuration, now: now)
                    }
                }
            }
            try await group.waitForAll()
        }
        let rows = try first.history()
        #expect(!rows.skipped)
        #expect(rows.events.count == 1536)
        #expect(Set(rows.events.compactMap(\.operation)).count == 1536)
        #expect(Set(rows.events.compactMap(\.session)) == Set(ids))
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        #expect(urls.count > 1)
        for url in urls {
            let bytes = try Data(contentsOf: url)
            #expect(bytes.count <= 256 * 1024)
        }
        try second.clearLogs()
        try first.record(.launched, preferences: configuration, now: now)
        #expect(try first.history().events.count == 1)
    }

    @Test func failedSubscriptionReportsReasonAndCache() async throws {
        var item = Subscription(name: "Example", host: "example.org")
        item.cacheID = UUID()
        let store = SubscriptionStore(items: [item]) { _ in .failed(.http(403)) }
        var events = [ApplicationEvent]()
        var ids = Set<UUID>()
        var reasons = [LogReason]()
        store.logEvent = { event, _, operation, reason in
            events.append(event)
            if let operation { ids.insert(operation) }
            if let reason { reasons.append(reason) }
        }
        store.refresh(item.id)
        for _ in 0..<100 where !store.busy.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(events == [.refreshStarted, .updateFailed, .cacheRetained])
        #expect(reasons == [.http(403)])
        #expect(ids.count == 1)
    }

    @Test func navigationOnlyForLiveResources() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = LogJournal(repository: files)
        let id = UUID()
        let operation = UUID()
        journal.withOperation(operation) {
            journal.record(.restoreStarted, preferences: prefs)
            journal.record(.rollbackIncomplete, preferences: prefs)
        }
        journal.record(.profileChanged, link: .configuration(id), preferences: prefs)
        journal.disk?.flush()
        let events = try files.history().events
        #expect(events.prefix(2).allSatisfy { $0.operation == operation })
        #expect(events.contains { $0.level == .fatal })
        #expect(events.last?.link == nil)
        #expect(journal.events.last?.link == .configuration(id))
        #expect(throws: CocoaError.self) { try files.checkExport(directory.appending(path: "history.txt")) }
    }
}

private final class BlockedLogStore: AppLogRepository {
    let gate = DispatchSemaphore(value: 0)
    let records = OSAllocatedUnfairLock(initialState: [AppLogRecord]())
    func appendLogs(_ batch: [AppLogRecord], preferences: AdvancedSettings, now: Date) throws -> Bool {
        if records.withLock({ $0.isEmpty }) { _ = gate.wait(timeout: .now() + 10) }
        records.withLock { $0.append(contentsOf: batch) }
        return false
    }
    func history(before: Date?, limit: Int, cursor: LogCursor?, cancelled: @Sendable () -> Bool) throws -> AppLogHistory {
        AppLogHistory(newestFirst: [], cursor: nil, skipped: false, consumed: 0)
    }
    func clearLogs() throws {}
}

extension ApplicationLogTests {
    @Test func incrementalRowsMatchFullFilterAcrossRollover() {
        let journal = LogJournal(capacity: 11)
        var page = LogPage()
        let op = UUID()
        var filter = LogFilter()
        filter.category = .route
        for i in 0..<80 {
            let previous = journal.revision
            journal.record(i % 9 == 0 ? .launched : i % 7 == 0 ? .rulesFailed : .rulesSaved,
                           operation: op, preferences: .init())
            let delta = journal.events(after: previous)
            #expect(delta.count == 1)
            page.trim(before: journal.oldestID ?? 0)
            page.append(filter.rows(delta), collapse: true)
            let expected = filter.rows(journal.events)
            #expect(page.rows.map(\.id) == expected.map(\.id))
            #expect(page.rows.flatMap(\.all).map(\.id) == expected.flatMap(\.all).map(\.id))
            #expect(page.total == expected.flatMap(\.all).count)
            #expect(page.errors == expected.flatMap(\.all).filter { $0.level == .error }.count)
        }
        journal.clear()
        #expect(journal.events.isEmpty)
        journal.record(.launched, preferences: .init())
        #expect(journal.events.map(\.id) == [82])
    }

    @Test func boundedQueuePreservesUrgentEvents() async throws {
        let store = BlockedLogStore()
        let journal = LogJournal(repository: store)
        let disk = try #require(journal.disk)
        for _ in 0..<20_000 { journal.record(.rulesSaved, preferences: prefs) }
        journal.record(.rulesFailed, preferences: prefs)
        #expect(disk.dropped > 0)
        #expect(await !disk.finish(timeout: 0.01))
        store.gate.signal()
        #expect(await disk.finish())
        let saved = store.records.withLock { $0 }
        #expect(saved.count + disk.dropped == 20_001)
        guard case .application(.rulesFailed) = saved.last?.content else { Issue.record("Missing urgent event"); return }
        #expect(journal.events.filter { $0.message.contains("磁盘写入积压") }.count == 1)
    }

    @Test func silentRolloverAndReloadRespectPreferences() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = LogJournal(repository: files)
        let disk = try #require(journal.disk)
        var p = prefs
        p.retentionDays = 1
        journal.record(.launched, date: date, preferences: p)
        p.appLevel = .silent
        journal.record(.settingsReloaded, date: date, preferences: p)
        #expect(try await disk.history().events.count == 1)
        disk.checkRetention(now: date.addingTimeInterval(86400))
        #expect(try await disk.history().events.isEmpty)
        try files.record(.launched, preferences: prefs, now: date)
        p.saveToDisk = false
        journal.record(.settingsReloaded, date: date, preferences: p)
        disk.checkRetention(now: date.addingTimeInterval(86400))
        #expect(try await disk.history().events.count == 1)
    }

    @Test func fullDirectoryDoesNotCreateEmptySegments() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var p = prefs
        p.maxSizeMB = 1
        p.autoCleanup = false
        let repo = files
        try repo.record(.launched, preferences: p, now: date)
        try Data(repeating: 10, count: 1_048_576).write(to: directory.appending(path: "wayline-2025-01-01.log"))
        #expect(throws: CocoaError.self) {
            try repo.record(.terminated, preferences: p, now: date.addingTimeInterval(86400))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
    }
}

private struct RetryingState: SettingsRepository {
    let failing = OSAllocatedUnfairLock(initialState: true)
    func loadSettings() throws -> AppSettings { AppSettings() }
    func loadState() throws -> SessionState { SessionState() }
    func saveState(_ state: SessionState) throws {
        if failing.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) }
    }
    func saveSettings(_ settings: AppSettings, login: ProxyLogin?) throws {}
    func login(_ id: UUID) throws -> ProxyLogin { throw CredentialFailure.unavailable }
}

extension ApplicationLogTests {
    @Test func identicalStateRetryReportsCommittedDeltaOnce() {
        let repository = RetryingState()
        let store = SettingsStore(repository: repository)
        var actions = [ApplicationEvent]()
        store.logEvent = { actions.append($0) }
        store.stateChanged = { old, new in
            if old.mockMode != new.mockMode { actions.append(.modeChanged) }
        }
        #expect(!store.updateState { $0.mockMode = "全局" })
        #expect(!store.updateState { $0.mockMode = "全局" })
        repository.failing.withLock { $0 = false }
        #expect(store.updateState { $0.mockMode = "全局" })
        #expect(store.updateState { $0.mockMode = "全局" })
        #expect(actions == [.stateSaveFailed, .stateRecovered, .modeChanged])
    }
}
