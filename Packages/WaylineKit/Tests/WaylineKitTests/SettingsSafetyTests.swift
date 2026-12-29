import Foundation
import Testing
import WaylineApplication
import WaylineDomain
import WaylinePersistence

private struct ScratchSettings {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    var url: URL { root.appending(path: "settings.json") }
    var backup: URL { url.appendingPathExtension("bak") }
    var files: SettingsFiles { SettingsFiles(directory: root) }
    var maintenance: MaintenanceFiles { MaintenanceFiles(root: root) }
    let damaged = Data([0xff, 0x80, 0x00])

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try damaged.write(to: url)
        try Data(#"{"schemaVersion":1,"proxy":{"mixedPort":{"port":8888}}}"#.utf8).write(to: backup)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func recoverPreviousAndSaveAgain() throws {
    let disk = try ScratchSettings()
    defer { disk.remove() }
    let backup = try Data(contentsOf: disk.backup)
    let store = SettingsStore(repository: disk.files)
    let power = PowerSession {}
    store.attach(power)
    store.togglePower()
    #expect(power.phase == .stopped)
    #expect(store.canRecover)
    _ = try disk.maintenance.restore(disk.maintenance.previousSettings(), store: store)
    #expect(store.loadError == nil)
    #expect(try Data(contentsOf: #require(store.archivedFile)) == disk.damaged)
    #expect(try Data(contentsOf: disk.backup) == backup)
    #expect(try disk.files.loadSettings().proxy.mixedPort.port == 8888)
    store.update { $0.proxy.mixedPort.port = 8889 }
    #expect(try disk.files.loadSettings().proxy.mixedPort.port == 8889)
}

@Test @MainActor func resetEvenWhenDefaultsEqualFallback() throws {
    let disk = try ScratchSettings()
    defer { disk.remove() }
    try disk.damaged.write(to: disk.backup)
    let store = SettingsStore(repository: disk.files)
    #expect(throws: (any Error).self) { try disk.maintenance.previousSettings() }
    #expect(store.replaceSettings(AppSettings()))
    #expect(try disk.files.loadSettings() == AppSettings())
    #expect(try Data(contentsOf: disk.backup) == disk.damaged)
}

@Test @MainActor func recoveryRefusesStaleOrFutureFile() throws {
    let disk = try ScratchSettings()
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let newer = Data(#"{"schemaVersion":2}"#.utf8)
    try newer.write(to: disk.url)
    #expect(!store.replaceSettings(AppSettings()))
    store.reloadSettings()
    #expect(!store.canRecover)
    #expect(!store.replaceSettings(AppSettings()))
    #expect(try Data(contentsOf: disk.url) == newer)
    try Data(#"{"schemaVersion":1}"#.utf8).write(to: disk.url)
    store.reloadSettings()
    #expect(store.loadError == nil)
}

@Test @MainActor func encryptedRecoveryRollsBackOnArchiveFailure() throws {
    let disk = try ScratchSettings()
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    var state = SessionState()
    state.mockMode = "直连"
    let password = UUID().uuidString
    let data = try SettingsArchive(settings: AppSettings(), state: state).encrypted(password: password)
    let archive = try SettingsArchive.decrypt(data, password: password)
    let folder = disk.root.appending(path: "Recovery")
    try Data().write(to: folder)
    #expect(throws: (any Error).self) { try disk.maintenance.restore(archive, store: store) }
    #expect(store.state == SessionState())
    #expect(try disk.files.loadState() == SessionState())
    #expect(try Data(contentsOf: disk.url) == disk.damaged)
    #expect(store.canRecover)
    try FileManager.default.removeItem(at: folder)
    _ = try disk.maintenance.restore(archive, store: store)
    #expect(store.state == state)
    #expect(!store.canRecover)
}

@Test @MainActor func combinedDraftValidationAndCommit() throws {
    let disk = try ScratchSettings()
    defer { disk.remove() }
    try FileManager.default.removeItem(at: disk.url)
    let store = SettingsStore(repository: disk.files)
    store.update {
        $0.proxy.mixedPort.enabled = false
        $0.proxy.httpPort.enabled = true
        $0.systemProxy.socks = false
    }
    let before = try Data(contentsOf: disk.url)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    drafts.proxy.socks.enabled = true
    drafts.capture.system.draft.socks = true
    drafts.kernel.draft.speedTest.url = "invalid"
    #expect(drafts.capture.issue != nil)
    #expect(drafts.changed == [.proxy, .capture, .testing])
    do {
        try drafts.saveAll()
        Issue.record("Expected validation failure")
    } catch {
        #expect(error.page == .testing && error.kernelSection == .testing)
    }
    #expect(drafts.changed.count == 3)
    #expect(try Data(contentsOf: disk.url) == before)
    drafts.kernel.draft.speedTest.url = "https://example.org/test"
    try drafts.saveAll()
    #expect(drafts.changed.isEmpty)
    #expect(try Data(contentsOf: disk.backup) == before)
    #expect(try disk.files.loadSettings() == store.settings)
    #expect(store.settings.proxy.socksPort.enabled && store.settings.systemProxy.socks)
}

@Test @MainActor func draftFailureRetainsEdits() throws {
    let disk = try ScratchSettings()
    defer { disk.remove() }
    try FileManager.default.removeItem(at: disk.url)
    let store = SettingsStore(repository: disk.files)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    drafts.proxy.mixed.text = "0"
    drafts.capture.tun.mtu = "bad"
    do { try drafts.saveAll() } catch { #expect(error.page == .proxy) }
    drafts.proxy.mixed.text = "7890"
    #expect(drafts.changed == [.capture])
    do { try drafts.saveAll() } catch { #expect(error.page == .capture) }
    drafts.capture.tun.mtu = "1500"
    drafts.proxy.mixed.text = "8888"
    try disk.damaged.write(to: disk.url)
    #expect(throws: SettingsDrafts.Failure.self) { try drafts.saveAll() }
    #expect(drafts.proxy.mixed.text == "8888")
    #expect(store.settings.proxy.mixedPort.port == 7890)
    drafts.discard()
    #expect(drafts.changed.isEmpty)
}

@Test @MainActor func plainImportRecoveryIgnoresForeignCredential() throws {
    let disk = try ScratchSettings()
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    var candidate = AppSettings()
    candidate.proxy.credentialID = UUID()
    candidate.proxy.mixedPort.port = 9000
    let archive = try SettingsArchive.readSettings(JSONEncoder().encode(candidate))
    _ = try disk.maintenance.restore(archive, store: store)
    #expect(store.settings.proxy.credentialID == nil)
    #expect(try disk.files.loadSettings().proxy.mixedPort.port == 9000)
}

@Test @MainActor func failedRecoveryRestoresExistingStateBytes() throws {
    let disk = try ScratchSettings()
    defer { disk.remove() }
    let url = disk.root.appending(path: "state.json")
    let original = Data(#"{"schemaVersion":1,"mockMode":"全局"}"#.utf8)
    try original.write(to: url)
    let store = SettingsStore(repository: disk.files)
    let archive = SettingsArchive(settings: AppSettings(), state: SessionState())
    try Data("externally changed".utf8).write(to: disk.url)
    #expect(throws: (any Error).self) { try disk.maintenance.restore(archive, store: store) }
    #expect(try Data(contentsOf: url) == original)
    #expect(store.state.mockMode == "全局")
    #expect(try String(contentsOf: disk.url, encoding: .utf8) == "externally changed")
    #expect(try FileManager.default.contentsOfDirectory(atPath: disk.root.appending(path: "Recovery").path).isEmpty)
}
