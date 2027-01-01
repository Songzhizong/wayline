import Foundation
import Synchronization
import Testing
import WaylineApplication
import WaylineDomain
import WaylineSystemProxy
@testable import WaylinePersistence

private final class TestCredentials: ProxyCredentialStorage {
    struct State {
        var items = [UUID: Data]()
        var reads = [Bool]()
        var denied = false
        var corrupt = false
        var denyRemoval = false
        var blockedID: UUID?
    }
    let state = Mutex(State())
    let afterAdd = Mutex<(@Sendable () throws -> Void)?>(nil)
    let release = DispatchSemaphore(value: 0)
    let waiting = Mutex(false)

    func add(_ data: Data, id: UUID) throws {
        state.withLock { $0.items[id] = data }
        try afterAdd.withLock { $0 }?()
    }
    func read(_ id: UUID, interactive: Bool) throws -> Data {
        if state.withLock({ $0.blockedID == id }) {
            waiting.withLock { $0 = true }
            _ = release.wait(timeout: .now() + 3)
            throw CredentialFailure.missing
        }
        return try state.withLock {
            $0.reads.append(interactive)
            if $0.denied { throw CredentialFailure.unavailable }
            if $0.corrupt { return Data() }
            guard let value = $0.items[id] else { throw CredentialFailure.missing }
            return value
        }
    }
    func remove(_ id: UUID) throws {
        try state.withLock {
            if $0.denyRemoval { throw CredentialFailure.unavailable }
            $0.items[id] = nil
        }
    }
}

private struct CredentialFixture {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let keys = TestCredentials()
    let files: SettingsFiles
    let id = UUID()
    init(_ configure: (inout AppSettings) -> Void = { _ in }) throws {
        files = SettingsFiles(directory: root, storage: keys)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var settings = AppSettings()
        settings.proxy.credentialID = id
        configure(&settings)
        try JSONEncoder().encode(settings).write(to: root.appending(path: "settings.json"))
    }
    func login() throws -> ProxyLogin { try ProxyLogin(username: UUID().uuidString, password: UUID().uuidString) }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@MainActor private final class CredentialStartup: LoginItemService {
    var status = LoginItemStatus.disabled
    func setRegistered(_ registered: Bool) {}
    func openLoginItems() {}
}

@MainActor private func settle(_ store: SettingsStore) async throws {
    for _ in 0..<500 where store.checkingPorts { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!store.checkingPorts)
}

@Test @MainActor func dormantLANLoginDoesNotBlockLocalOrSystemProxy() async throws {
    let disk = try CredentialFixture()
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let power = PowerSession {}
    store.attach(power)
    await store.refreshCredentials()
    #expect(store.credentialStatus == .failed(.missing))
    #expect(try await store.runtimeLogin() == nil)
    #expect(store.settings.proxy.credentialID == disk.id)
    store.startCapture(.system)
    try await settle(store)
    #expect(store.startBlock == nil && power.phase == .starting(1))
    power.stop()
}

@Test @MainActor func missingLANCredentialsPreserveStartup() async throws {
    for policy in [AppSettings.General.ProxyStartup.automatic, .localOnly, .restorePrevious] {
        let disk = try CredentialFixture {
            $0.proxy.allowLan = true
            $0.general.proxyStartup = policy
            $0.general.silentLaunch = true
        }
        defer { disk.remove() }
        let store = SettingsStore(repository: disk.files)
        store.updateState { $0.cleanExit = true; $0.lastProxyState = .running }
        let power = PowerSession {}
        _ = StartupPreferences(store: store, service: CredentialStartup(), power: power)
        try await settle(store)
        #expect(store.startBlock == nil && power.phase == .starting(1))
        #expect(store.settings.proxy.allowLan && store.settings.proxy.credentialID == disk.id)
        #expect(!store.runtimeSettings.proxy.allowLan && store.runtimeSettings.proxy.credentialID == nil)
        #expect(store.lanState == .paused)
        #expect(disk.keys.state.withLock { !$0.reads.contains(true) })
        power.stop()
    }
}

@Test @MainActor func credentialFailureAndRepairOnlyChangeRuntimeSharing() async throws {
    let disk = try CredentialFixture { $0.proxy.allowLan = true }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    try disk.keys.add(JSONEncoder().encode(disk.login()), id: disk.id)
    await store.refreshCredentials()
    #expect(store.lanState == .waiting)
    store.publishListeners(store.runtimeSettings.proxy)
    #expect(store.lanState == .authenticated)
    let original = store.settings
    var revoked = 0
    store.listenerAccessRevoked = { revoked += 1 }
    disk.keys.state.withLock { $0.denied = true }
    await store.refreshCredentials()
    #expect(revoked == 1)
    #expect(try await store.runtimeLogin() == nil)
    store.publishListeners(store.runtimeSettings.proxy)
    #expect(store.lanState == .paused && store.credentialStatus == .failed(.unavailable))
    disk.keys.state.withLock { $0.denied = false; $0.corrupt = true }
    #expect(try await store.runtimeLogin() == nil)
    #expect(store.credentialStatus == .failed(.corrupt))
    let generation = store.listenerAccessGeneration
    disk.keys.state.withLock { $0.corrupt = false }
    store.retryCredentials()
    #expect(store.listenerAccessGeneration == generation + 1)
    #expect(try await store.runtimeLogin()?.0 == disk.id)
    #expect(store.runtimeSettings == original && store.settings == original)
    store.publishListeners(store.runtimeSettings.proxy)
    #expect(store.lanState == .authenticated)
    var open = original.proxy
    open.credentialID = nil
    store.publishListeners(open)
    #expect(store.lanState == .open)
}

@Test @MainActor func missingCredentialsAllowSystemAndTUNCaptureOnLoopback() async throws {
    for mode in [CaptureMode.system, .tun] {
        let disk = try CredentialFixture { $0.proxy.allowLan = true }
        defer { disk.remove() }
        let store = SettingsStore(repository: disk.files)
        let power = PowerSession {}
        power.connectLocal {
            let login = try await store.runtimeLogin()
            #expect(login == nil)
            #expect(!store.runtimeSettings.proxy.allowLan)
            store.publishListeners(store.runtimeSettings.proxy)
        } stop: { store.publishListeners(nil) }
        power.acquire = {
            let value = store.runtimeSettings
            let plan = try ProxyPlan(settings: value, live: value.proxy)
            #expect(plan.http == value.proxy.mixedPort.port)
        }
        power.launchTUN = { #expect(store.lanState == .paused) }
        power.release = {}
        power.releaseTUN = {}
        store.attach(power)
        store.startCapture(mode)
        try await settle(store)
        for _ in 0..<200 where !power.capturing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(store.isActive(mode) && store.lanState == .paused)
        #expect(try disk.files.loadSettings().proxy.lanCredentialID == disk.id)
        store.stopPower()
        await power.waitUntilStopped()
    }
}

@Test func lanCredentialsUseUTF8ByteLimits() throws {
    let limit = String(repeating: "测", count: 85)
    _ = try ProxyLogin(username: limit, password: limit)
    #expect(throws: ProxyError.loginTooLong) { try ProxyLogin(username: limit + "a", password: limit) }
    #expect(throws: ProxyError.loginTooLong) { try ProxyLogin(username: limit, password: limit + "a") }

    // The archive writer verifies its output through the same reader used on restore.
    let data = try JSONEncoder().encode(["username": "test", "password": limit + "a"])
    let legacy = try JSONDecoder().decode(ProxyLogin.self, from: data)
    let password = UUID().uuidString
    let archive = SettingsArchive(settings: AppSettings(), login: legacy)
    #expect(throws: ProxyError.loginTooLong) { try archive.encrypted(password: password) }
}

@Test @MainActor func credentialDiagnosticsSeparateDraftAndLAN() async throws {
    let disk = try CredentialFixture { $0.proxy.allowLan = true }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    await store.refreshCredentials()
    let initial = drafts.diagnosticInput(.saved)
    #expect(initial.evaluate().first { $0.id == .credentials }?.level == .error)
    #expect(!initial.evaluate().contains { $0.id == .authentication })
    disk.keys.state.withLock { $0.denied = true }
    await store.refreshCredentials()
    #expect(initial != drafts.diagnosticInput(.saved))
    #expect(drafts.diagnosticInput(.saved).evaluate().first { $0.id == .credentials }?.level == .warning)
    disk.keys.state.withLock { $0.denied = false; $0.items[disk.id] = Data(#"{"username":"","password":""}"#.utf8) }
    store.retryCredentials()
    #expect(store.credentialStatus == .failed(.corrupt))
    #expect(disk.keys.state.withLock { $0.reads.last == true })
    let login = try disk.login()
    drafts.proxy.editLogin(login)
    let report = SettingsReport(input: drafts.diagnosticInput(.combined), ports: nil, engine: "Mock")
    #expect(report.rows.first { $0.id == .credentials }?.level == .info)
    #expect(!report.redacted.contains(login.username) && !report.redacted.contains(login.password))
    #expect(!report.redacted.contains(disk.id.uuidString))
    drafts.proxy.editLogin(nil)
    #expect(drafts.proxy.requiresRemovalConfirmation)
    drafts.proxy.editLogin(nil, confirmed: true)
    #expect(!drafts.proxy.requiresRemovalConfirmation)
    #expect(drafts.diagnosticInput(.combined).evaluate().first { $0.id == .authentication }?.level == .warning)
    #expect(try disk.files.loadSettings().proxy.credentialID == disk.id)
    drafts.discard()
    #expect(!drafts.proxy.changed && drafts.proxy.hasLogin)
}

@Test @MainActor func credentialReplacementRollbackAndCleanup() async throws {
    let disk = try CredentialFixture()
    defer { disk.remove() }
    let old = try disk.login()
    try disk.keys.add(JSONEncoder().encode(old), id: disk.id)
    let store = SettingsStore(repository: disk.files)
    await store.refreshCredentials()
    let login = try disk.login()
    disk.keys.state.withLock { $0.corrupt = true }
    #expect(!store.saveProxy(store.settings.proxy, newLogin: login))
    #expect(try disk.files.loadSettings().proxy.credentialID == disk.id)
    #expect(disk.keys.state.withLock { Array($0.items.keys) == [disk.id] })
    disk.keys.state.withLock { $0.corrupt = false }
    let backup = disk.root.appending(path: "settings.json.bak")
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
    #expect(!store.saveProxy(store.settings.proxy, newLogin: login))
    #expect(try store.login() == old)
    #expect(disk.keys.state.withLock { $0.items.count == 1 })
    try FileManager.default.removeItem(at: backup)
    disk.keys.state.withLock { $0.denyRemoval = true }
    #expect(store.saveProxy(store.settings.proxy, newLogin: login))
    #expect(store.needsCredentialCleanup && store.credentialStatus == .valid)
    disk.keys.state.withLock { $0.denyRemoval = false }
    store.retryCredentialCleanup()
    #expect(!store.needsCredentialCleanup && disk.keys.state.withLock { $0.items.count == 1 })
    #expect(try store.login() == login)
}

@Test @MainActor func restoreWithoutLoginPreservesBrokenReference() async throws {
    let disk = try CredentialFixture()
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    await store.refreshCredentials()
    store.update { $0.proxy.allowLan = true }
    #expect(store.issues.isEmpty && store.settings.proxy.allowLan)
    let files = MaintenanceFiles(root: disk.root)
    _ = try files.restore(files.previousSettings(), store: store)
    #expect(store.settings.proxy.credentialID == disk.id)
    #expect(throws: CredentialFailure.missing) { try store.login() }
    let plain = try SettingsArchive(settings: store.settings).plainSettings()
    #expect(!String(decoding: plain, as: UTF8.self).contains(disk.id.uuidString))
    let login = try disk.login()
    let backup = SettingsArchive(settings: store.settings, login: login)
    let password = UUID().uuidString
    _ = try files.restore(SettingsArchive.decrypt(backup.encrypted(password: password), password: password), store: store)
    #expect(store.settings.proxy.credentialID != disk.id && store.credentialStatus == .valid)
    #expect(try store.login() == login)
}

@Test @MainActor func replacedCredentialIgnoresLateRead() async throws {
    let disk = try CredentialFixture()
    defer { disk.remove() }
    disk.keys.state.withLock { $0.blockedID = disk.id }
    let store = SettingsStore(repository: disk.files)
    let pending = Task { await store.refreshCredentials() }
    for _ in 0..<300 where !disk.keys.waiting.withLock({ $0 }) {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(disk.keys.waiting.withLock { $0 })
    let login = try disk.login()
    #expect(store.saveProxy(store.settings.proxy, newLogin: login))
    disk.keys.release.signal()
    await pending.value
    #expect(store.credentialStatus == .valid)
    #expect(try store.login() == login)
}

@Test @MainActor func mixedPortConfirmationIgnoresDormantLANCredentials() async throws {
    let disk = try CredentialFixture {
        $0.proxy.mixedPort.enabled = false
        $0.proxy.keepRunningWhenDisabled = false
    }
    defer { disk.remove() }
    try disk.keys.add(JSONEncoder().encode(disk.login()), id: disk.id)
    let store = SettingsStore(repository: disk.files)
    let power = PowerSession {}
    store.attach(power)
    store.togglePower()
    try await settle(store)
    #expect(store.portRequest == .start)
    try disk.keys.remove(disk.id)
    store.enableMixedPort(for: .start)
    try await settle(store)
    #expect(store.startBlock == nil)
    #expect(store.settings.proxy.mixedPort.enabled && power.phase == .starting(1))
    power.stop()
}

@Test @MainActor func explicitlyDisabledCredentialsAllowLANWithWarning() async throws {
    let disk = try CredentialFixture { $0.proxy.allowLan = true }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let power = PowerSession {}
    store.attach(power)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    await store.refreshCredentials()
    drafts.proxy.load(ProxySettings())
    drafts.proxy.allowLan = true
    #expect(drafts.proxy.requiresRemovalConfirmation)
    drafts.proxy.editLogin(nil, confirmed: true)
    try drafts.saveAll()
    #expect(store.credentialStatus == .disabled)
    #expect(try disk.files.loadSettings().proxy.credentialID == nil)
    #expect(drafts.diagnosticInput(.saved).evaluate().first { $0.id == .authentication }?.level == .warning)
    store.startLocal()
    #expect(power.phase == .starting(1))
    power.stop()
}

@Test @MainActor func menuPortConsentUpdatesEditorWithDormantCredentials() async throws {
    let disk = try CredentialFixture {
        $0.proxy.mixedPort.enabled = false
        $0.proxy.keepRunningWhenDisabled = false
        $0.captureMode = "TUN"
    }
    defer { disk.remove() }
    try disk.keys.add(JSONEncoder().encode(disk.login()), id: disk.id)
    let store = SettingsStore(repository: disk.files)
    let power = PowerSession(step: .zero) {}
    store.attach(power)
    let editor = ProxyEditor(store: store)
    store.startCapture(.system)
    try await settle(store)
    #expect(store.portRequest == .startSystem)
    store.enableMixedPort(for: .startSystem, editor: editor)
    try await settle(store)
    #expect(store.settings.proxy.mixedPort.enabled)
    #expect(editor.mixed.enabled && !editor.changed)
    power.stop()
}

@Test @MainActor func menuPortConsentDoesNotOverwritePendingEdits() async throws {
    let disk = try CredentialFixture {
        $0.proxy.mixedPort.enabled = false
        $0.proxy.keepRunningWhenDisabled = false
    }
    defer { disk.remove() }
    try disk.keys.add(JSONEncoder().encode(disk.login()), id: disk.id)
    let store = SettingsStore(repository: disk.files)
    let power = PowerSession(step: .zero) {}
    store.attach(power)
    let editor = ProxyEditor(store: store)
    store.startCapture(.system)
    try await settle(store)
    editor.http.enabled = true
    store.enableMixedPort(for: .startSystem, editor: editor)
    try await settle(store)
    #expect(editor.changed && editor.http.enabled)
    #expect(!store.settings.proxy.hasListener && power.phase == .stopped)
}

@Test @MainActor func writeFailureTargetsOnlyKnownCredentials() throws {
    let disk = try CredentialFixture()
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    drafts.proxy.editLogin(try disk.login())
    drafts.kernel.draft.tcpConcurrent.toggle()
    try drafts.save(.core)
    #expect(drafts.changed == [.proxy])
    #expect(disk.keys.state.withLock { $0.items.isEmpty })
    #expect(store.settings.proxy.credentialID == disk.id)
    disk.keys.state.withLock { $0.corrupt = true }
    do {
        try drafts.save(.proxy)
        Issue.record("Expected failed credential verification")
    } catch { #expect(error.field == .auth) }
    disk.keys.state.withLock { $0.corrupt = false }
    try FileManager.default.removeItem(at: disk.root.appending(path: "settings.json.bak"))
    try FileManager.default.createDirectory(at: disk.root.appending(path: "settings.json.bak"),
                                            withIntermediateDirectories: false)
    for single in [true, false] {
        do {
            if single { try drafts.save(.proxy) } else { try drafts.saveAll() }
            Issue.record("Expected failed backup write")
        } catch { #expect(error.field == nil && !error.message.isEmpty) }
        #expect(drafts.proxy.newLogin != nil && store.settings.proxy.credentialID == disk.id)
        #expect(disk.keys.state.withLock { $0.items.isEmpty })
    }
}

@Test @MainActor func fileChangedDuringCredentialReplacementRetainsOriginalLogin() throws {
    let disk = try CredentialFixture()
    defer { disk.remove() }
    let old = try disk.login()
    try disk.keys.add(JSONEncoder().encode(old), id: disk.id)
    let store = SettingsStore(repository: disk.files)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    let url = disk.root.appending(path: "settings.json")
    var other = store.settings
    other.general.silentLaunch.toggle()
    let external = try JSONEncoder().encode(other)
    disk.keys.afterAdd.withLock { $0 = { try external.write(to: url, options: .atomic) } }
    drafts.proxy.editLogin(try disk.login())
    do {
        try drafts.saveAll()
        Issue.record("Expected an external change after staging the new credential")
    } catch {
        #expect(error.conflictingFile == url && error.field == nil)
    }
    #expect(try Data(contentsOf: url) == external)
    #expect(!FileManager.default.fileExists(atPath: url.appendingPathExtension("bak").path))
    #expect(disk.keys.state.withLock { Array($0.items.keys) == [disk.id] })
    #expect(try store.login() == old)
    #expect(drafts.proxy.newLogin != nil)
}

@Test @MainActor func searchReflectsCredentialChecksWithoutReadingKeychain() async throws {
    let disk = try CredentialFixture { $0.proxy.allowLan = true }
    defer { disk.remove() }
    let store = SettingsStore(repository: disk.files)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    let display = SettingsPresentation(drafts: drafts)
    await store.refreshCredentials()
    #expect(display.results("错误").contains { $0.id == .auth })
    let reads = disk.keys.state.withLock { $0.reads.count }
    for word in ["凭据", "认证", "错误", "认证", "警告"] { _ = display.results(word) }
    #expect(disk.keys.state.withLock { $0.reads.count } == reads)
    disk.keys.state.withLock { $0.denied = true }
    await store.refreshCredentials()
    #expect(display.results("警告").contains { $0.id == .auth })
    #expect(!display.results("错误").contains { $0.id == .auth })
    disk.keys.state.withLock { $0.denied = false }
    try disk.keys.add(JSONEncoder().encode(disk.login()), id: disk.id)
    await store.refreshCredentials()
    #expect(display.results("局域网认证").first?.level == nil)
}

@Test @MainActor func credentialRevocationSignalsEveryCommittedChange() throws {
    let store = SettingsStore()
    store.update { $0.proxy.allowLan = true }
    let generation = store.listenerAccessGeneration
    var revoked = 0
    store.listenerAccessRevoked = { revoked += 1 }
    let login = try ProxyLogin(username: UUID().uuidString, password: UUID().uuidString)
    #expect(store.saveProxy(store.settings.proxy, newLogin: login))
    var disabled = store.settings.proxy
    disabled.credentialID = nil
    #expect(store.saveProxy(disabled, newLogin: nil))
    #expect(store.settings.proxy.credentialID == nil)
    #expect(revoked == 2 && store.listenerAccessGeneration == generation + 2)
}
