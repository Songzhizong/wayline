import Foundation
import Testing
import WaylineDomain
import WaylineApplication
import WaylinePersistence
@MainActor private final class HealthLogin: LoginItemService {
    var status = LoginItemStatus.disabled
    func setRegistered(_ registered: Bool) {}
    func openLoginItems() {}
}

private struct RepairFixture {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    var url: URL { root.appending(path: "settings.json") }
    var backup: URL { url.appendingPathExtension("bak") }
    var recovery: URL { root.appending(path: "Recovery") }
    var files: SettingsFiles { .init(directory: root) }
    var maintenance: MaintenanceFiles { .init(root: root) }

    init(_ configure: (inout AppSettings) -> Void) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var value = AppSettings()
        configure(&value)
        try JSONEncoder().encode(value).write(to: url)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func quitConfirmationDefaultsOnAndPersistsOptOut() throws {
    let legacy = try JSONDecoder().decode(AppSettings.General.self, from: Data("{}".utf8))
    #expect(legacy.confirmQuit)
    let disk = try RepairFixture { _ in }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    #expect(store.settings.general.confirmQuit)
    #expect(store.update { $0.general.confirmQuit = false })
    #expect(!SettingsStore(repository: disk.files).settings.general.confirmQuit)
}

@Test @MainActor func protectedRepairSurvivesReopen() throws {
    let disk = try RepairFixture {
        $0.tun.mtu = 1
        $0.tun.device = "bad"
        $0.kernel.geo.geoIP = "bad"
        $0.kernel.speedTest.timeout = 0
    }
    defer { disk.remove() }
    let original = try Data(contentsOf: disk.url)
    let good = try JSONEncoder().encode(AppSettings())
    try good.write(to: disk.backup)
    let first = SettingsStore(repository: disk.files)
    #expect(first.loadError == nil && first.issues.count == 4)
    first.update { $0.general.silentLaunch = true }
    #expect(first.settings.general.silentLaunch)
    first.update { $0.tun.mtu = 2 }
    #expect(first.settings.tun.mtu == 1 && first.errorMessage != nil)
    let store = SettingsStore(repository: disk.files)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    drafts.capture.tun.mtu = "1480"
    drafts.capture.save()
    #expect(!drafts.capture.changed && store.issues.count == 3)
    drafts.kernel.draft.speedTest.timeout = 10
    drafts.kernel.save()
    #expect(!drafts.kernel.changed && store.issues.count == 2)
    drafts.kernel.draft.geo.geoIP = "still bad"
    drafts.capture.tun.draft.device = ""
    #expect(throws: SettingsDrafts.Failure.self) { try drafts.saveAll() }
    #expect(drafts.changed.count == 2 && store.issues.count == 2)
    drafts.kernel.draft.geo.geoIP = ""
    try drafts.saveAll()
    #expect(store.issues.isEmpty)
    let copies = try FileManager.default.contentsOfDirectory(at: disk.recovery, includingPropertiesForKeys: nil)
    #expect(copies.count == 1)
    #expect(try Data(contentsOf: copies[0]) == original)
    #expect(try Data(contentsOf: disk.backup) == good)
    let fixed = try Data(contentsOf: disk.url)
    store.update { $0.appearance.bits.toggle() }
    #expect(try Data(contentsOf: disk.backup) == fixed)
}

@Test @MainActor func failedArchiveOrChangedOriginalPreventsOverwrite() throws {
    let disk = try RepairFixture { $0.tun.mtu = 1 }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    try Data().write(to: disk.recovery)
    store.update { $0.tun.mtu = 1500 }
    #expect(try disk.files.loadSettings().tun.mtu == 1)
    try FileManager.default.removeItem(at: disk.recovery)
    var other = store.settings
    other.tun.mtu = 2
    try JSONEncoder().encode(other).write(to: disk.url)
    store.update { $0.general.silentLaunch = true }
    #expect(try disk.files.loadSettings() == other)
    #expect(store.errorMessage != nil)
}

@Test @MainActor func repairsWithinProxyAndCapture() throws {
    let disk = try RepairFixture {
        $0.proxy.httpPort.port = 0
        $0.proxy.socksPort.port = 99999
        $0.systemProxy.http = false
        $0.systemProxy.https = false
        $0.systemProxy.socks = false
        $0.systemProxy.automatic = false
        $0.bypass.bypassList = ["bad entry"]
    }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    #expect(store.issues.count == 5)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    drafts.proxy.http.text = "8443"
    drafts.capture.system.draft.http = true
    try drafts.saveAll()
    #expect(store.issues.count == 3)
    drafts.capture.system.draft.automatic = true
    drafts.capture.text = ""
    drafts.proxy.socks.text = "1080"
    try drafts.saveAll()
    #expect(store.issues.isEmpty)
}

@Test @MainActor func blockedColdStartNeverEnablesPorts() throws {
    let disk = try RepairFixture {
        $0.general.proxyStartup = .automatic
        $0.general.silentLaunch = true
        $0.proxy.mixedPort.enabled = false
        $0.proxy.keepRunningWhenDisabled = false
        $0.systemProxy.http = false
        $0.systemProxy.https = false
        $0.systemProxy.socks = false
    }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let power = PowerSession {}
    _ = StartupPreferences(store: store, service: HealthLogin(), power: power)
    #expect(store.startBlock?.issues.first?.id == .system)
    #expect(store.startBlock?.automatic == true && store.portRequest == nil)
    store.update { $0.systemProxy.http = true }
    #expect(power.phase == .stopped && store.portRequest == nil)
    store.retryStart()
    #expect(store.portRequest == .start && !store.settings.proxy.hasListener)
}

@Test @MainActor func startChecksSpecificToTarget() throws {
    let disk = try RepairFixture {
        $0.tun.mtu = 0
        $0.kernel.geo.geoSite = "bad"
        $0.kernel.speedTest.timeout = 0
        $0.systemProxy.automatic = false
        $0.systemProxy.serviceIDs = ["missing", "available"]
    }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files, services: { [.init(id: "available", name: "Test")] })
    let power = PowerSession(started: .distantPast) {}
    store.attach(power)
    store.selectCapture(.tun)
    #expect(store.startBlock?.issues.map(\.id) == [.mtu])
    #expect(store.settings.captureMode == "系统代理" && power.started == .distantPast)
    store.restartPower()
    #expect(store.startBlock == nil && power.phase == .starting(1))
    power.stop()
    let unavailable = SettingsStore(repository: disk.files, services: { throw CocoaError(.fileReadUnknown) })
    unavailable.attach(power)
    unavailable.togglePower()
    #expect(unavailable.startBlock?.issues.map(\.id) == [.services])
    unavailable.update { $0.general.proxyStartup = .localOnly }
    _ = StartupPreferences(store: unavailable, service: HealthLogin(), power: power)
    #expect(power.retainingLocal && power.phase == .starting(1))
    power.stop()
}

@Test func exportRequiresReadableContent() throws {
    var value = AppSettings()
    value.advanced.maxSizeMB = 0
    let invalid = SettingsArchive(settings: value)
    #expect(throws: (any Error).self) { try invalid.plainSettings() }
    #expect(throws: (any Error).self) { try invalid.encrypted(password: "test-only") }
    let disk = try RepairFixture { _ in }
    defer { disk.remove() }
    #expect(disk.maintenance.previousStatus() == .missing)
    try JSONEncoder().encode(value).write(to: disk.backup)
    #expect(disk.maintenance.previousStatus() == .invalid)
    value.advanced.maxSizeMB = 100
    value.kernel.interfaceName = String(repeating: "a", count: SettingsArchive.plainLimit)
    #expect(throws: (any Error).self) { try SettingsArchive(settings: value).plainSettings() }
    try JSONEncoder().encode(value).write(to: disk.backup)
    #expect(try disk.maintenance.previousSettings().settings == value)
}

@Test @MainActor func restoringRunningStateChecksTargetBeforePorts() throws {
    let disk = try RepairFixture {
        $0.general.proxyStartup = .restorePrevious
        $0.captureMode = CaptureMode.tun.rawValue
        $0.tun.mtu = 65536
        $0.kernel.keepAliveIdle = 0
        $0.kernel.speedTest.url = "bad"
    }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    store.updateState { $0.lastProxyState = .running; $0.cleanExit = true }
    let power = PowerSession {}
    _ = StartupPreferences(store: store, service: HealthLogin(), power: power)
    #expect(store.startBlock?.issues.map(\.id) == [.mtu, .idle])
    #expect(power.phase == .stopped)
    store.update { $0.kernel.keepAliveIdle = 30; $0.tun.mtu = 1500 }
    #expect(store.startBlock?.issues.isEmpty == true && power.phase == .stopped)
    store.retryStart()
    #expect(power.phase == .starting(1) && store.startBlock == nil)
    power.stop()
}

@Test @MainActor func localRepairDoesNotSwitchToCapture() throws {
    let disk = try RepairFixture {
        $0.general.proxyStartup = .localOnly
        $0.kernel.keepAliveInterval = 0
        $0.tun.device = "bad"
    }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let power = PowerSession {}
    _ = StartupPreferences(store: store, service: HealthLogin(), power: power)
    #expect(store.startBlock?.issues.map(\.id) == [.interval])
    store.update { $0.kernel.keepAliveInterval = 20 }
    #expect(power.phase == .stopped)
    store.retryStart()
    #expect(power.retainingLocal && power.phase == .starting(1))
    power.stop()
}

@Test @MainActor func repairPreservesLocalIdentityAndChecksBackups() throws {
    let id = UUID()
    let disk = try RepairFixture {
        $0.proxy.credentialID = id
        $0.advanced.retentionDays = 0
    }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    store.update { $0.advanced.retentionDays = 7 }
    #expect(try disk.files.loadSettings().proxy.credentialID == id)
    let backup = SettingsArchive(settings: store.settings)
    #expect(try SettingsArchive.readSettings(backup.plainSettings()).settings.proxy.credentialID == nil)
    var state = SessionState()
    state.schemaVersion = 2
    #expect(throws: (any Error).self) {
        try SettingsArchive(settings: store.settings, state: state).encrypted(password: "test-only")
    }
}

@Test @MainActor func disabledKernelTimingsKeepInvalidDraftsVisible() throws {
    for timing in KernelSettings.Timing.allCases {
        let store = SettingsStore()
        store.update {
            $0.kernel.keepAlive = false
            $0.kernel.speedTest.automatic = false
            $0.kernel[keyPath: timing.key] = 123
        }
        let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
        let editor = drafts.kernel
        #expect(!editor.shows(timing))
        for invalid in [0, timing.bounds.upperBound + 1] {
            editor.draft[keyPath: timing.key] = invalid
            #expect(editor.shows(timing))
            #expect(editor.repairValue(for: timing) == 123)
            #expect(editor.saveIssue != nil)
            do {
                try drafts.saveAll()
                Issue.record("Unexpectedly saved invalid interval")
            } catch {
                #expect(error.field == timing.field)
            }
            #expect(store.settings.kernel[keyPath: timing.key] == 123)
            #expect(editor.draft[keyPath: timing.key] == invalid)
            editor.repair(timing)
            #expect(!editor.shows(timing) && !editor.changed)
        }
        for valid in [timing.bounds.lowerBound, timing.bounds.upperBound] {
            editor.draft[keyPath: timing.key] = valid
            #expect(editor.shows(timing, editing: true))
            #expect(!editor.shows(timing))
            #expect(editor.repairValue(for: timing) == nil)
            try drafts.saveAll()
            #expect(store.settings.kernel[keyPath: timing.key] == valid)
        }
    }
}

@Test @MainActor func timingRepairIsPerFieldAndPreservesOtherDrafts() throws {
    let store = SettingsStore()
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    let editor = drafts.kernel
    editor.draft.keepAliveIdle = 9999
    editor.draft.keepAliveInterval = 999
    editor.draft.keepAlive = false
    editor.draft.speedTest.intervalMinutes = 121
    #expect(editor.shows(.idle) && editor.shows(.interval))
    #expect(Set(SettingsSearch(drafts: drafts).results("错误").map(\.id)) == [.idle, .interval])
    editor.repair(.idle)
    #expect(SettingsSearch(drafts: drafts).results("错误").map(\.id) == [.interval])
    #expect(!editor.shows(.idle) && editor.shows(.interval))
    #expect(editor.draft.keepAliveInterval == 999 && editor.saveIssue != nil)
    editor.repair(.interval)
    #expect(editor.saveIssue == nil && !editor.shows(.interval))
    #expect(store.settings.kernel.keepAlive)
    editor.draft.keepAlive = true
    #expect(editor.shows(.idle) && editor.shows(.interval))
    editor.draft.keepAlive = false
    try drafts.saveAll()
    #expect(!store.settings.kernel.keepAlive && store.settings.kernel.speedTest.intervalMinutes == 121)
}

@Test @MainActor func brokenSavedTimingsFallBackToDefaultsIndividually() throws {
    let disk = try RepairFixture {
        $0.kernel.keepAlive = false
        $0.kernel.speedTest.automatic = false
        for timing in KernelSettings.Timing.allCases { $0.kernel[keyPath: timing.key] = 9999 }
    }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let editor = KernelEditor(store: store, discover: { [] })
    for timing in KernelSettings.Timing.allCases {
        #expect(editor.shows(timing))
        let fallback = KernelSettings()[keyPath: timing.key]
        #expect(editor.repairValue(for: timing) == fallback)
        editor.repair(timing)
        #expect(!editor.shows(timing))
        #expect(editor.saveIssue == nil)
        #expect(try disk.files.loadSettings().kernel[keyPath: timing.key] == 9999)
        editor.save()
        #expect(try disk.files.loadSettings().kernel[keyPath: timing.key] == fallback)
    }
    #expect(store.issues.isEmpty)
}

@Test @MainActor func otherSessionCannotBeOverwrittenByPreferencesOrDrafts() throws {
    let disk = try RepairFixture { _ in }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    drafts.proxy.mixed.text = "18231"
    drafts.kernel.draft.tcpConcurrent.toggle()
    let other = SettingsStore(repository: disk.files)
    other.update { $0.general.silentLaunch = true }
    let current = try Data(contentsOf: disk.url)
    let previous = try Data(contentsOf: disk.backup)
    let baseline = store.settings
    store.update { $0.appearance.bits.toggle() }
    #expect(store.storageFailure?.conflictingFile == disk.url)
    #expect(store.loadError == nil && store.settings == baseline)
    store.errorMessage = nil
    #expect(store.storageFailure == nil)
    for all in [false, true] {
        do {
            if all { try drafts.saveAll() } else { try drafts.save(.proxy) }
            Issue.record("Expected an external change")
        } catch {
            #expect(error.conflictingFile == disk.url && error.field == nil)
        }
        #expect(drafts.changed == [.proxy, .core] && drafts.proxy.mixed.text == "18231")
        #expect(store.settings == baseline && store.storageFailure == nil)
    }
    #expect(try Data(contentsOf: disk.url) == current)
    #expect(try Data(contentsOf: disk.backup) == previous)
    let reopened = SettingsStore(repository: disk.files)
    #expect(reopened.settings.general.silentLaunch)
    reopened.update { $0.appearance.bits.toggle() }
    #expect(reopened.errorMessage == nil)
}

@Test @MainActor func matchingRestoreStillChecksTheSessionBaseline() throws {
    let disk = try RepairFixture { _ in }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let baseline = store.settings
    #expect(store.replaceSettings(baseline))
    #expect(!FileManager.default.fileExists(atPath: disk.backup.path))
    var changed = baseline
    changed.proxy.mixedPort.port = 17771
    let bytes = try JSONEncoder().encode(changed)
    try bytes.write(to: disk.url, options: .atomic)
    #expect(!store.replaceSettings(AppSettings()))
    #expect(store.storageFailure?.conflictingFile == disk.url)
    store.errorMessage = nil
    var state = store.state
    state.mockMode = "全局"
    let archive = SettingsArchive(settings: baseline, state: state)
    #expect(throws: (any Error).self) { try disk.maintenance.restore(archive, store: store) }
    #expect(store.storageFailure?.conflictingFile == disk.url)
    #expect(store.state.mockMode != state.mockMode)
    #expect(!FileManager.default.fileExists(atPath: disk.root.appending(path: "state.json").path))
    #expect(try Data(contentsOf: disk.url) == bytes)
}

@Test @MainActor func fileChangesAndUnrelatedIOFailuresHaveDistinctNotices() throws {
    let disk = try RepairFixture { _ in }
    defer { disk.remove() }
    let original = try Data(contentsOf: disk.url)
    let store = SettingsStore(repository: disk.files)
    for replacement in [Data([0xff]), Data(#"{"schemaVersion":42}"#.utf8)] {
        try replacement.write(to: disk.url)
        store.update { $0.general.silentLaunch.toggle() }
        #expect(store.storageFailure?.conflictingFile == disk.url)
        #expect(store.loadError == nil && !store.canRecover)
        #expect(try Data(contentsOf: disk.url) == replacement)
    }
    try original.write(to: disk.url)
    try FileManager.default.createDirectory(at: disk.backup, withIntermediateDirectories: false)
    store.update { $0.general.silentLaunch.toggle() }
    #expect(store.errorMessage != nil && store.storageFailure?.conflictingFile == nil)
    #expect(try Data(contentsOf: disk.url) == original)
}

@Test @MainActor func externalRepairPreventsRecoveryOfOldDamagedFile() throws {
    let disk = try RepairFixture { _ in }
    defer { disk.remove() }
    let repaired = try Data(contentsOf: disk.url)
    try Data([0xff]).write(to: disk.url)
    let store = SettingsStore(repository: disk.files)
    #expect(store.canRecover)
    try repaired.write(to: disk.url)
    #expect(!store.replaceSettings(AppSettings()))
    #expect(store.storageFailure?.conflictingFile == disk.url)
    #expect(try Data(contentsOf: disk.url) == repaired)
    #expect(!FileManager.default.fileExists(atPath: disk.recovery.path))
}

@Test @MainActor func preferenceFeedbackRequiresSuccessfulChange() throws {
    let disk = try RepairFixture { _ in }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    #expect(!store.update { _ in })
    #expect(store.storageFailure == nil)
    #expect(store.update { $0.advanced.saveToDisk.toggle() })
    let saved = store.settings
    #expect(try disk.files.loadSettings() == saved)
    let other = SettingsStore(repository: disk.files)
    #expect(other.update { $0.general.silentLaunch.toggle() })
    #expect(!store.update { $0.advanced.saveToDisk.toggle() })
    #expect(store.settings == saved)
    #expect(store.storageFailure?.conflictingFile == disk.url)
    #expect(try disk.files.loadSettings() == other.settings)
}

@Test @MainActor func partialSaveLeavesOnlyOutstandingPages() throws {
    let disk = try RepairFixture { _ in }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    let presentation = SettingsPresentation(drafts: drafts)
    let original = store.settings
    drafts.proxy.mixed.text = "51819"
    drafts.capture.bypassLAN.toggle()
    drafts.kernel.draft.tcpConcurrent.toggle()
    #expect(presentation.changed == [.proxy, .capture, .core])
    try drafts.save(.core)
    #expect(presentation.changed == [.proxy, .capture])
    let partial = try disk.files.loadSettings()
    #expect(partial.proxy == original.proxy && partial.bypass == original.bypass)
    #expect(partial.kernel != original.kernel)
    drafts.capture.tun.mtu = ""
    #expect(throws: SettingsDrafts.Failure.self) { try drafts.saveAll() }
    #expect(try disk.files.loadSettings() == partial)
    #expect(presentation.changed == [.proxy, .capture])
    drafts.capture.tun.load(partial.tun)
    try drafts.saveAll()
    #expect(presentation.changed.isEmpty)
    let final = try disk.files.loadSettings()
    #expect(final.proxy.mixedPort.port == 51819 && final.bypass != original.bypass)
}
