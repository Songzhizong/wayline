import Foundation
import Testing
import Synchronization
import WaylineDomain
import WaylineApplication
@testable import WaylinePersistence

private final class BackupSecrets: SubscriptionSecrets {
    let values = Mutex([UUID: Data]())
    func read(_ id: UUID) throws -> Data {
        guard let value = values.withLock({ $0[id] }) else { throw Subscription.Failure.credentials }
        return value
    }
    func insert(_ data: Data, id: UUID) { values.withLock { $0[id] = data } }
    func delete(_ id: UUID) { values.withLock { $0[id] = nil } }
}

@Test func advancedFormats() throws {
    var value = AppSettings()
    let id = UUID()
    value.proxy.credentialID = id
    value.general.launchAtLogin = true
    value.advanced.appLevel = .debug
    let password = UUID().uuidString
    let login = try ProxyLogin(username: UUID().uuidString, password: password)
    let snapshot = SettingsArchive(settings: value, login: login)
    let plain = try snapshot.plainSettings()
    let text = String(decoding: plain, as: UTF8.self)
    #expect(!text.contains(password) && !text.contains(id.uuidString))
    #expect(try SettingsArchive.readSettings(plain).settings.advanced == value.advanced)
    #expect(try SettingsArchive.readSettings(Data(#"{"schemaVersion":1}"#.utf8)).settings.advanced == AdvancedSettings())
    #expect(throws: (any Error).self) {
        try SettingsArchive.readSettings(Data(#"{"schemaVersion":1,"advanced":{"retentionDays":0}}"#.utf8))
    }
    let sealed = try snapshot.encrypted(password: password)
    #expect(try SettingsArchive.decrypt(sealed, password: password).login == login)
    #expect(throws: (any Error).self) { try SettingsArchive.decrypt(sealed, password: UUID().uuidString) }
    #expect(throws: (any Error).self) { try SettingsArchive.decrypt(sealed.dropLast(), password: password) }
}

@Test @MainActor func advancedRestore() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let secrets = BackupSecrets()
    let files = MaintenanceFiles(root: root, secrets: secrets)
    let source = SubscriptionFiles(data: root.appending(path: "Data"), subscriptions: root.appending(path: "Subscriptions"),
                                   secrets: secrets, download: SubscriptionHTTP.download)
    var item = Subscription(name: "test", host: "example.org")
    try source.register(item.id, url: URL(string: "https://example.org")!)
    try source.save([item])
    let repo = SettingsFiles(directory: root)
    let store = SettingsStore(repository: repo)
    var value = AppSettings()
    value.advanced.recordConnections = true
    var state = SessionState()
    state.mockMode = "直连"
    let backup = try files.snapshot(value, state: state, login: nil, includeSources: true)
    let password = UUID().uuidString
    let archive = try SettingsArchive.decrypt(backup.encrypted(password: password), password: password)
    try source.discard(item.id)
    try source.save([])
    try Data("invalid".utf8).write(to: root.appending(path: "settings.json"))
    #expect(throws: (any Error).self) { try files.restore(archive, store: store) }
    #expect(try source.load().isEmpty)
    #expect(secrets.values.withLock { $0.isEmpty })
    #expect(store.state == SessionState())
    try FileManager.default.removeItem(at: root.appending(path: "settings.json"))
    #expect(try files.restore(archive, store: store) == 1)
    #expect(try repo.loadSettings().advanced == value.advanced)
    #expect(store.state == state)
    #expect(try source.load().first?.automatic == false)
    item.name = "changed"
    try source.save([item])
    #expect(try files.restore(archive, store: store) == 0)
    #expect(try source.load().first?.name == item.name)
}

@Test func maintenanceLogScope() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = MaintenanceFiles(root: root, secrets: BackupSecrets())
    var prefs = AdvancedSettings()
    try files.record(.launched, preferences: prefs)
    #expect(files.usage() == 0)
    prefs.saveToDisk = true
    try files.record(.launched, preferences: prefs)
    #expect(files.usage() > 0)
    let other = root.appending(path: "Logs/wayline-other.log")
    try Data("test".utf8).write(to: other)
    try files.clearLogs()
    #expect(files.usage() == 4)
    #expect(throws: (any Error).self) { try files.checkExport(root.appending(path: "settings.json")) }
}

@Test @MainActor func encryptedLocalSourceAndFavoritesTransfer() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appending(path: "destination")
    let sourceSecrets = BackupSecrets()
    let destinationSecrets = BackupSecrets()
    func storage(_ url: URL, _ keys: BackupSecrets) -> SubscriptionFiles {
        SubscriptionFiles(data: url.appending(path: "Data"), subscriptions: url.appending(path: "Subscriptions"),
                          secrets: keys, download: SubscriptionHTTP.download)
    }
    let source = storage(root, sourceSecrets)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let yaml = "rules:\n  - MATCH,DIRECT\n"
    let url = root.appending(path: "local.yaml")
    try Data(yaml.utf8).write(to: url)
    var item = Subscription(localFile: url)
    let result = try await source.prepareImport(url, for: item)
    try source.registerLocal(item.id)
    let data = try #require(result.content)
    let version = UUID()
    try source.writeCache(data, for: item.id, version: version)
    item.cacheID = version
    try source.save([item])
    let raw = try await source.document(item)
    let added = try await source.saveOverrides(.fragment(.proxyProviders, nil,
        "Isolated: {type: inline, payload: [{name: N, type: http, server: example.invalid, port: 80, password: sentinel}]}"),
        document: raw)
    let storedBytes = try Data(contentsOf: root.appending(path: "Subscriptions/\(item.id.uuidString)/overrides.json"))
    #expect(storedBytes.range(of: Data("sentinel".utf8)) != nil)
    #expect(added.text == yaml && !added.mergedPreview.contains("sentinel"))
    await #expect(throws: SourceIssue.self) { try await source.saveOverrides(.clear, document: raw) }
    try await JSONFavorites(directory: root.appending(path: "Data")).save(["one"])
    let backup = try MaintenanceFiles(root: root, secrets: sourceSecrets)
        .snapshot(AppSettings(), state: SessionState(), login: nil, includeSources: true)
    let password = UUID().uuidString
    let encrypted = try backup.encrypted(password: password)
    let decoded = try SettingsArchive.decrypt(encrypted, password: password)
    let destination = MaintenanceFiles(root: target, secrets: destinationSecrets)
    let store = SettingsStore(repository: SettingsFiles(directory: target))
    #expect(try destination.restore(decoded, store: store) == 1)
    let restored = storage(target, destinationSecrets)
    let copy = try #require(restored.load().first)
    let document = try await restored.document(copy)
    #expect(document.text == yaml)
    #expect(document.proxyProviderNames == ["Isolated"] && document.mergedText == added.mergedText)
    let favorites = try await JSONFavorites(directory: target.appending(path: "Data")).load()
    #expect(favorites == ["one"])
}
