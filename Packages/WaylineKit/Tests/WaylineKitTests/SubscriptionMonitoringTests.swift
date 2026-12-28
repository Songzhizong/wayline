import Foundation
import Testing
import WaylineDomain
import WaylineApplication
@testable import WaylinePersistence

@Test @MainActor func subscriptionSnapshotIsCompleteAndBoundToSource() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let files = SubscriptionFiles(data: root, subscriptions: root)
    let file = root.appending(path: "Example.yaml")
    try Data("proxies: [{name: A, type: direct}, {name: B, type: direct}, {name: C, type: direct}]".utf8).write(to: file)
    let store = SubscriptionStore(repository: files)
    await store.importFiles([file])
    let item = try #require(store.selected)
    let catalog = try await store.catalog(for: item)
    let ids = catalog.subscriptionNodes.map(\.id)
    try #require(ids.count == 3)
    let now = Date.now
    try await store.recordCheck([ids[0]: .latency(1800)], date: now, catalogs: [catalog])
    #expect(store.lastChecks.isEmpty)
    try await store.recordCheck([ids[0]: .latency(1800), ids[1]: .failure, ids[2]: .timeout, "other": .failure],
                                date: now, catalogs: [catalog])
    let full = try #require(store.lastChecks[item.id])
    #expect(full.results.count == 3 && full.anomalies == [ids[1], ids[2]])
    try await store.recordCheck([ids[2]: .latency(1)], date: now.addingTimeInterval(5), catalogs: [catalog])
    let other = SubscriptionStore(repository: files)
    try await other.loadLastCheck(for: catalog)
    #expect(other.lastChecks[item.id] == full)
    let path = root.appending(path: item.id.uuidString).appending(path: "last-check.json")
    #expect(try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int == 0o600)
    #expect(try files.load() == [item])
    try Data("proxies: [{name: A, type: direct}, {name: B, type: direct}, {name: C, type: http}]".utf8).write(to: file)
    let replacement = try await store.preview(.file(file), for: item)
    try await store.confirm(replacement)
    let updated = try await store.catalog(for: #require(store.selected))
    try await store.loadLastCheck(for: updated)
    #expect(store.lastChecks[item.id] == nil)
    await #expect(throws: SourceIssue.stale) { try await files.saveCheck(full) }
    store.remove(item.id)
    #expect(!FileManager.default.fileExists(atPath: path.path))
}

@Test @MainActor func subscriptionRemindersTrackCyclesAndDoNotRepeat() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = SubscriptionFiles(data: root, subscriptions: root)
    let store = SubscriptionStore(repository: files)
    let address = try #require(subscriptionURL("https://example.org/example"))
    var item = Subscription(name: "Example", host: "example.org", automatic: false)
    let expiry = try #require(Calendar.current.date(byAdding: .day, value: 7, to: .now))
    item.usage = .init(90, of: 100)
    item.expiresAt = expiry
    try files.register(item.id, url: address)
    try files.save([item])
    store.reload()
    var deliveries = [Subscription.Reminder]()
    var allow = false
    store.notify = { _, reminder in deliveries.append(reminder); return allow }
    store.refreshDue(at: .now)
    #expect(deliveries.isEmpty)
    try store.setReminders(for: item, automatic: false, hours: 6, usagePercent: 90, daysBeforeExpiry: 7)
    store.refreshDue(at: .now)
    for _ in 0..<30 where deliveries.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
    #expect(deliveries == [.usage(90), .expiry(expiry, days: 7)])
    allow = true
    store.refreshDue(at: .now)
    store.refreshDue(at: .now)
    for _ in 0..<30 where deliveries.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
    #expect(deliveries.count == 4)
    let saved = try #require(try files.load().first)
    #expect(!saved.automatic && saved.hours == 6 && saved.history.isEmpty)
    #expect(saved.dueReminders(at: .now).isEmpty)
    var renewed = saved
    renewed.expiresAt = Calendar.current.date(byAdding: .day, value: 30, to: expiry)
    renewed.usage = .init(1, of: 100)
    renewed.reminders?.resetIfNeeded(usage: renewed.usage, addressChanged: false)
    #expect(renewed.dueReminders(at: .now).isEmpty)
    renewed.usage = .init(92, of: 100)
    #expect(renewed.dueReminders(at: .now) == [.usage(90)])
    renewed.usage = nil
    #expect(renewed.dueReminders(at: .now).isEmpty)
    #expect(renewed.dueReminders(at: expiry.addingTimeInterval(32 * 86400)).count == 1)
    renewed.expiresAt = nil
    #expect(renewed.dueReminders(at: .distantFuture).isEmpty)
    renewed.localFilename = "Example.yaml"
    renewed.usage = .init(98, of: 100)
    #expect(renewed.dueReminders(at: .now).isEmpty)
}
