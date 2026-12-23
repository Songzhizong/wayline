import Foundation
import Testing
import WaylineDomain
import WaylineApplication
import WaylinePersistence

@Test @MainActor func closingAndResumingCapture() async throws {
    let store = SettingsStore()
    let power = PowerSession(started: .now, step: .zero) {}
    store.attach(power)
    #expect(CaptureMode.allCases == [.system, .tun])
    #expect(store.settings.proxy.keepRunningWhenDisabled)
    #expect(store.settings.captureMode == "系统代理")
    store.togglePower()
    #expect(power.phase == .localOnly)
    store.update { $0.proxy.keepRunningWhenDisabled = false }
    #expect(power.phase == .stopped && power.started == nil)
    for mode in CaptureMode.allCases {
        store.selectCapture(mode)
        #expect(power.phase == .stopped)
        store.update { $0.proxy.keepRunningWhenDisabled = true }
        store.togglePower()
        for _ in 0..<100 where !power.capturing { try await Task.sleep(for: .milliseconds(2)) }
        let start = try #require(power.started)
        store.togglePower()
        #expect(power.phase == .localOnly)
        #expect(!power.capturing && power.started == start)
        #expect(store.settings.captureMode == mode.rawValue)
        store.togglePower()
        #expect(power.capturing && power.started == start)
        #expect(store.settings.captureMode == mode.rawValue)
        store.togglePower()
        power.restart()
        #expect(power.retainingLocal)
        store.update { $0.proxy.keepRunningWhenDisabled = false }
        #expect(power.phase == .stopped)
    }
}

@Test @MainActor func missingSystemPortRequiresConsent() {
    let store = SettingsStore()
    let power = PowerSession(started: .now) {}
    store.attach(power)
    store.selectCapture(.tun)
    store.update {
        $0.proxy.keepRunningWhenDisabled = false
        $0.proxy.mixedPort.enabled = false
    }
    store.selectCapture(.system)
    #expect(store.portRequest == .selectSystem)
    #expect(store.settings.captureMode == "TUN" && !store.settings.proxy.hasListener)
    store.portRequest = nil
    store.update { $0.proxy.socksPort = ProxyPort(enabled: true, port: 7890) }
    #expect(store.settings.suggestedMixedPort == 7891)
    store.enableMixedPort(for: .selectSystem)
    #expect(store.settings.captureMode == "系统代理")
    #expect(store.settings.proxy.httpAddress == "127.0.0.1:7891")
    store.update { $0.proxy.mixedPort.enabled = false }
    #expect(store.settings.proxy.mixedPort.enabled)
    store.togglePower()
    store.update { $0.proxy.mixedPort.enabled = false }
    store.togglePower()
    #expect(power.phase == .stopped && store.portRequest == .start)
    store.enableMixedPort(for: .start)
    #expect(power.phase == .starting(1))
    power.stop()
}

@Test @MainActor func legacyLocalDoesNotEnableNetworkCapture() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let bytes = Data(#"{"schemaVersion":1,"captureMode":"本地端口","general":{"autoStartProxy":true}}"#.utf8)
    try bytes.write(to: root.appending(path: "settings.json"))
    let repo = SettingsFiles(directory: root)
    let store = SettingsStore(repository: repo)
    #expect(!store.settings.general.autoStartProxy)
    #expect(store.settings.captureMode == "系统代理")
    #expect(try SettingsArchive.readSettings(bytes).settings == store.settings)
    store.update { $0.proxy.keepRunningWhenDisabled = true }
    store.selectCapture(.tun)
    let reopened = try repo.loadSettings()
    #expect(reopened.proxy.keepRunningWhenDisabled && reopened.captureMode == "TUN")
    var invalid = reopened.proxy
    invalid.mixedPort.enabled = false
    #expect(throws: ProxyError.self) { try invalid.validate() }
}

@Test func retentionDefaultsRespectSavedPreferences() throws {
    let previous = Data(#"{"schemaVersion":1,"captureMode":"TUN","proxy":{"keepRunningWhenDisabled":false}}"#.utf8)
    let saved = try SettingsArchive.readSettings(previous).settings
    #expect(saved.captureMode == "TUN" && !saved.proxy.keepRunningWhenDisabled)
    let noPorts = Data(#"{"schemaVersion":1,"proxy":{"mixedPort":{"enabled":false}}}"#.utf8)
    let migrated = try SettingsArchive.readSettings(noPorts).settings
    #expect(!migrated.proxy.hasListener && !migrated.proxy.keepRunningWhenDisabled)
}
