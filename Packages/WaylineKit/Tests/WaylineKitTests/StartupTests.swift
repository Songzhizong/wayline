import Foundation
import Testing
import WaylineApplication
import WaylinePersistence
import WaylineDomain

@MainActor private final class TestLoginItem: LoginItemService {
    var status = LoginItemStatus.disabled
    var deny = false
    var calls = [Bool]()
    func setRegistered(_ registered: Bool) throws {
        calls.append(registered)
        if deny { throw CocoaError(.fileWriteNoPermission) }
        status = registered ? .requiresApproval : .disabled
    }
    func openLoginItems() {}
}

@Test @MainActor func loginItemStatusAndFailures() {
    let login = TestLoginItem()
    let store = SettingsStore()
    let startup = StartupPreferences(store: store, service: login, power: PowerSession {})
    #expect(login.calls.isEmpty)
    login.status = .unavailable
    startup.refresh()
    #expect(startup.loginStatus == .unavailable)
    startup.setLogin(true)
    #expect(startup.loginStatus == .requiresApproval)
    #expect(store.settings.general.launchAtLogin)
    login.status = .enabled
    startup.refresh()
    #expect(startup.loginStatus == .enabled)
    startup.setLogin(false)
    #expect(!store.settings.general.launchAtLogin)
    login.deny = true
    startup.setLogin(true)
    #expect(startup.loginError != nil)
    #expect(!store.settings.general.launchAtLogin)
    login.status = .enabled
    startup.refresh()
    #expect(store.settings.general.launchAtLogin)
    #expect(startup.loginError == nil)
    login.status = .disabled
    startup.refresh()
    #expect(!store.settings.general.launchAtLogin)
    #expect(login.calls == [true, false, true])
}

@Test @MainActor func pendingLoginReadCannotUndoRegistration() async {
    final class Login: LoginItemService {
        var status = LoginItemStatus.disabled
        var pending: CheckedContinuation<LoginItemStatus, Never>?
        func readStatus() async -> LoginItemStatus {
            await withCheckedContinuation { pending = $0 }
        }
        func setRegistered(_ registered: Bool) { status = registered ? .enabled : .disabled }
        func openLoginItems() {}
    }
    let login = Login()
    let startup = StartupPreferences(store: SettingsStore(), service: login, power: PowerSession {})
    let refresh = Task { await startup.refreshInBackground() }
    while login.pending == nil { await Task.yield() }
    startup.setLogin(true)
    login.pending?.resume(returning: .disabled)
    await refresh.value
    #expect(startup.loginStatus == .enabled)
    #expect(startup.store.settings.general.launchAtLogin)
}

@Test @MainActor func missingLoginRecordBeforeAndAfterRegistration() {
    let login = TestLoginItem()
    login.status = .unavailable
    let store = SettingsStore()
    let startup = StartupPreferences(store: store, service: login, power: PowerSession {})
    #expect(!startup.missingExpectedLoginItem)
    #expect(startup.loginError == nil)
    login.deny = true
    startup.setLogin(true)
    #expect(startup.loginError != nil)
    login.deny = false
    startup.setLogin(true)
    #expect(startup.loginError == nil)
    login.status = .unavailable
    startup.refresh()
    #expect(startup.missingExpectedLoginItem)
    #expect(store.settings.general.launchAtLogin)
}

@Test @MainActor func startupSettingsRoundTrip() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(#"{"schemaVersion":1,"proxy":{"mixedPort":{"port":8111}}}"#.utf8)
        .write(to: root.appending(path: "settings.json"))
    let files = SettingsFiles(directory: root)
    let store = SettingsStore(repository: files)
    let login = TestLoginItem()
    let power = PowerSession {}
    let first = StartupPreferences(store: store, service: login, power: power)
    #expect(!first.silentLaunch)
    #expect(power.phase == .stopped)
    first.setLogin(true)
    store.update { $0.general.silentLaunch = true }
    store.update { $0.general.autoStartProxy = true }
    #expect(power.phase == .stopped)
    #expect(!first.silentLaunch)
    let reopened = SettingsStore(repository: files)
    #expect(reopened.settings.general.launchAtLogin)
    #expect(reopened.settings.proxy.mixedPort.port == 8111)
    let next = StartupPreferences(store: reopened, service: login, power: power)
    #expect(next.silentLaunch)
    #expect(power.phase == .starting(1))
    power.toggle()
    #expect(login.calls == [true])
}

@Test @MainActor func independentStartupOptions() {
    for silent in [false, true] {
        for auto in [false, true] {
            let store = SettingsStore()
            store.update {
                $0.general.silentLaunch = silent
                $0.general.autoStartProxy = auto
            }
            let power = PowerSession {}
            let startup = StartupPreferences(store: store, service: TestLoginItem(), power: power)
            #expect(startup.silentLaunch == silent)
            #expect(power.phase == (auto ? .starting(1) : .stopped))
            if auto { power.toggle() }
        }
    }
}

@Test @MainActor func silentStartupNeedsExplicitConsent() {
    let store = SettingsStore()
    store.update {
        $0.general.silentLaunch = true
        $0.general.autoStartProxy = true
        $0.proxy.keepRunningWhenDisabled = false
        $0.proxy.mixedPort.enabled = false
    }
    let power = PowerSession {}
    let startup = StartupPreferences(store: store, service: TestLoginItem(), power: power)
    #expect(startup.silentLaunch && store.awaitingStart)
    #expect(!store.settings.proxy.hasListener && power.phase == .stopped)
    store.portRequest = nil
    #expect(!store.awaitingStart && !store.settings.proxy.hasListener)
    store.togglePower()
    store.selectCapture(.tun)
    #expect(!store.awaitingStart && power.phase == .stopped)
    store.enableMixedPort(for: .start)
    #expect(!store.settings.proxy.hasListener)
    var restored = store.settings
    restored.captureMode = CaptureMode.system.rawValue
    #expect(store.replaceSettings(restored))
    store.togglePower()
    store.update { $0.proxy.mixedPort.enabled = true }
    #expect(!store.awaitingStart && power.phase == .stopped)
    store.update { $0.proxy.mixedPort.enabled = false }
    store.togglePower()
    store.enableMixedPort(for: .start)
    #expect(power.phase == .starting(1) && store.settings.proxy.mixedPort.enabled)
    power.stop()
}

@Test @MainActor func recoveryPreservesActualLoginRegistration() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appending(path: "settings.json")
    try Data("broken".utf8).write(to: url)
    let files = SettingsFiles(directory: root)
    let store = SettingsStore(repository: files)
    let login = TestLoginItem()
    login.status = .enabled
    let power = PowerSession {}
    _ = StartupPreferences(store: store, service: login, power: power)
    #expect(try String(contentsOf: url, encoding: .utf8) == "broken")
    var settings = AppSettings()
    settings.general.autoStartProxy = true
    #expect(store.replaceSettings(settings))
    #expect(try files.loadSettings().general.launchAtLogin)
    #expect(login.calls.isEmpty && power.phase == .stopped)
}

@Test func startupPolicyMigration() throws {
    #expect(AppSettings().general.proxyStartup == .restorePrevious)
    for (input, expected): (String, AppSettings.General.ProxyStartup) in [
        ("{}", .restorePrevious),
        (#"{"proxyStartup":"stopped"}"#, .stopped),
        (#"{"autoStartProxy":false}"#, .stopped),
        (#"{"autoStartProxy":true}"#, .automatic),
        (#"{"autoStartProxy":true,"proxyStartup":"localOnly"}"#, .localOnly),
        (#"{"autoStartProxy":false,"proxyStartup":"restorePrevious"}"#, .restorePrevious)
    ] {
        let data = Data(#"{"schemaVersion":1,"general":\#(input)}"#.utf8)
        let archive = try SettingsArchive.readSettings(data)
        #expect(archive.settings.general.proxyStartup == expected)
        let encoded = try archive.plainSettings()
        #expect(!String(decoding: encoded, as: UTF8.self).contains("autoStartProxy"))
        #expect(try SettingsArchive.readSettings(encoded).settings.general.proxyStartup == expected)
    }
}

@MainActor private func settleStartup(_ power: PowerSession) async throws {
    for _ in 0..<100 {
        guard case .starting = power.phase else { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("Timed out waiting for startup")
}

@Test @MainActor func coldStartPolicies() async throws {
    for silent in [true, false] {
        for policy in AppSettings.General.ProxyStartup.allCases {
            for previous in [SessionState.ProxyState.stopped, .running, .localOnly] {
                let store = SettingsStore()
                store.update {
                    $0.general.proxyStartup = policy
                    $0.general.silentLaunch = silent
                    $0.captureMode = CaptureMode.tun.rawValue
                }
                store.updateState {
                    $0.cleanExit = true
                    $0.lastProxyState = previous
                }
                let power = PowerSession(step: .zero) {}
                let startup = StartupPreferences(store: store, service: TestLoginItem(), power: power)
                try await settleStartup(power)
                let target: SessionState.ProxyState = switch policy {
                case .automatic: .running
                case .localOnly: .localOnly
                case .restorePrevious: previous
                case .stopped: .stopped
                }
                #expect(startup.silentLaunch == silent)
                #expect(store.state.cleanExit == false)
                #expect(store.settings.captureMode == CaptureMode.tun.rawValue)
                #expect(power.phase == (target == .running ? .running : target == .localOnly ? .localOnly : .stopped))
                store.update { $0.general.proxyStartup = .stopped }
                store.recordNormalExit()
                #expect(store.state.cleanExit == true && store.state.lastProxyState == target)
            }
        }
    }
}

@Test @MainActor func interruptedSessionSkipsRestorationOnce() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = SettingsFiles(directory: root)
    let initial = SettingsStore(repository: files)
    initial.update { $0.general.proxyStartup = .restorePrevious }
    let first = PowerSession(step: .zero) {}
    _ = StartupPreferences(store: initial, service: TestLoginItem(), power: first)
    #expect(first.phase == .stopped && initial.startupNotice == nil)
    initial.togglePower()
    try await settleStartup(first)
    initial.recordNormalExit()
    let crashed = SettingsStore(repository: files)
    let second = PowerSession(step: .zero) {}
    _ = StartupPreferences(store: crashed, service: TestLoginItem(), power: second)
    try await settleStartup(second)
    #expect(second.capturing)
    crashed.updateState { $0.mockMode = "全局" }
    // No exit callback for this session.
    let recovered = SettingsStore(repository: files)
    let third = PowerSession(step: .zero) {}
    _ = StartupPreferences(store: recovered, service: TestLoginItem(), power: third)
    #expect(recovered.startupNotice == .interrupted && third.phase == .stopped)
    recovered.togglePower()
    try await settleStartup(third)
    #expect(recovered.startupNotice == nil)
    recovered.recordNormalExit()
    let next = SettingsStore(repository: files)
    let fourth = PowerSession(step: .zero) {}
    _ = StartupPreferences(store: next, service: TestLoginItem(), power: fourth)
    try await settleStartup(fourth)
    #expect(fourth.capturing && next.state.mockMode == "全局")
}

@Test @MainActor func localStartupDoesNotRequireRetentionOrSystemPorts() async throws {
    let store = SettingsStore()
    store.update {
        $0.general.proxyStartup = .localOnly
        $0.proxy.keepRunningWhenDisabled = false
        $0.proxy.mixedPort.enabled = false
        $0.proxy.socksPort.enabled = true
    }
    store.updateState { $0.cleanExit = false }
    let power = PowerSession(step: .zero) {}
    _ = StartupPreferences(store: store, service: TestLoginItem(), power: power)
    try await settleStartup(power)
    #expect(power.phase == .localOnly && store.portRequest == nil)
    store.update { $0.appearance.showsCat.toggle() }
    #expect(power.phase == .localOnly)
    store.update { $0.proxy.socksPort.enabled = false }
    #expect(power.phase == .stopped)
}

@Test @MainActor func unavailableLocalStartupDoesNotStartCapture() {
    for policy in [AppSettings.General.ProxyStartup.localOnly, .restorePrevious] {
        let store = SettingsStore()
        store.update {
            $0.general.proxyStartup = policy
            $0.proxy.keepRunningWhenDisabled = false
            $0.proxy.mixedPort.enabled = false
        }
        store.updateState { $0.cleanExit = true; $0.lastProxyState = .localOnly }
        let power = PowerSession {}
        _ = StartupPreferences(store: store, service: TestLoginItem(), power: power)
        #expect(store.startupNotice == .missingListener && power.phase == .stopped)
        #expect(!store.settings.proxy.hasListener && store.portRequest == nil)
        store.update { $0.proxy.mixedPort.enabled = true }
        #expect(store.startupNotice == nil && power.phase == .stopped)
        store.updateState { $0.cleanExit = true }
        _ = StartupPreferences(store: store, service: TestLoginItem(), power: power)
        #expect(power.retainingLocal && store.startupNotice == nil)
        power.stop()
    }
}

@Test @MainActor func pendingAndFailedStartupExitAsStopped() async throws {
    let store = SettingsStore()
    store.update {
        $0.general.proxyStartup = .restorePrevious
        $0.proxy.mixedPort.enabled = false
        $0.proxy.keepRunningWhenDisabled = false
    }
    store.updateState { $0.cleanExit = true; $0.lastProxyState = .running }
    let power = PowerSession(step: .zero) { throw CocoaError(.fileReadUnknown) }
    _ = StartupPreferences(store: store, service: TestLoginItem(), power: power)
    #expect(store.awaitingStart && !store.settings.proxy.hasListener)
    store.recordNormalExit()
    #expect(store.state.lastProxyState == .stopped)
    store.enableMixedPort(for: .start)
    store.recordNormalExit()
    #expect(store.state.lastProxyState == .stopped)
    try await settleStartup(power)
    #expect(power.phase == .failed)
    store.recordNormalExit()
    #expect(store.state.lastProxyState == .stopped)
}

@Test @MainActor func localRetryKeepsStartTarget() async throws {
    let store = SettingsStore()
    store.update { $0.general.proxyStartup = .localOnly }
    let power = PowerSession(step: .zero) { throw CocoaError(.fileReadUnknown) }
    _ = StartupPreferences(store: store, service: TestLoginItem(), power: power)
    try await settleStartup(power)
    #expect(power.failedLocalStart)
    store.togglePower()
    #expect(power.retainingLocal && !power.capturing)
    power.stop()
}

@Test @MainActor func backupNeverTransfersExitRecord() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = SettingsFiles(directory: root)
    let store = SettingsStore(repository: files)
    let local = SessionState.RecentChoice(id: "local", selectedAt: .now)
    store.updateState {
        $0.cleanExit = false
        $0.lastProxyState = .localOnly
        $0.recentChoices = ["personal": ["personal:group": [local]]]
    }
    var foreign = SessionState()
    foreign.cleanExit = true
    foreign.lastProxyState = .running
    foreign.recentChoices = ["personal": ["personal:group": [.init(id: "remote", selectedAt: .now)]]]
    foreign.mockMode = "直连"
    let archive = SettingsArchive(settings: AppSettings(), state: foreign)
    #expect(archive.state?.lastProxyState == nil && archive.state?.cleanExit == nil)
    let password = UUID().uuidString
    let decoded = try SettingsArchive.decrypt(archive.encrypted(password: password), password: password)
    #expect(decoded.state?.recentChoices == nil)
    let maintenance = MaintenanceFiles(root: root)
    _ = try maintenance.restore(decoded, store: store)
    let state = try files.loadState()
    #expect(state.mockMode == "直连" && state.lastProxyState == .localOnly && state.cleanExit == false)
    #expect(state.recentChoices?["personal"]?["personal:group"] == [local])
}

@Test @MainActor func unsafeSessionHistoryCannotResumeCapture() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = SettingsFiles(directory: root)
    let store = SettingsStore(repository: files)
    store.update { $0.general.proxyStartup = .restorePrevious }
    store.updateState {
        $0.lastProxyState = .running
        $0.cleanExit = true
    }
    let url = root.appending(path: "state.json")
    // The store has loaded a clean session but can no longer mark it in progress.
    let bytes = Data("broken".utf8)
    try bytes.write(to: url)
    let power = PowerSession {}
    _ = StartupPreferences(store: store, service: TestLoginItem(), power: power)
    #expect(store.startupNotice == .historyUnavailable && power.phase == .stopped)
    let reopened = SettingsStore(repository: files)
    _ = StartupPreferences(store: reopened, service: TestLoginItem(), power: power)
    #expect(reopened.startupNotice == .historyUnavailable && power.phase == .stopped)
    reopened.recordNormalExit()
    #expect(try Data(contentsOf: url) == bytes)
}

@Test @MainActor func removalChecksPendingAndMissingLoginRecords() async throws {
    let login = TestLoginItem()
    login.status = .requiresApproval
    let startup = StartupPreferences(store: SettingsStore(), service: login, power: PowerSession {})
    login.deny = true
    await #expect(throws: CocoaError.self) { try await startup.removeLoginItem() }
    login.deny = false
    login.status = .unavailable
    await #expect(throws: CocoaError.self) { try await startup.removeLoginItem() }
    login.status = .requiresApproval
    try await startup.removeLoginItem()
    try await startup.removeLoginItem()
    #expect(login.calls == [false, false])
    #expect(startup.loginStatus == .disabled)
}

@Test @MainActor func uninstallWaitsForLoginRegistrationToDisappear() async throws {
    @MainActor final class DelayedLogin: LoginItemService {
        var calls = [Bool]()
        var reads = 0
        var status: LoginItemStatus {
            if calls.isEmpty { return .enabled }
            reads += 1
            return reads == 1 ? .requiresApproval : .disabled
        }
        func setRegistered(_ registered: Bool) { calls.append(registered) }
        func openLoginItems() { Issue.record("Unregistering alone should not open Settings") }
    }
    let login = DelayedLogin()
    let startup = StartupPreferences(store: SettingsStore(), service: login, power: PowerSession {})
    try await startup.removeLoginItem()
    #expect(login.calls == [false])
    #expect(startup.loginStatus == .disabled)
}

@Test(arguments: [SettingsStore.StartupTiming.immediate, .afterAuthorization])
@MainActor func restartUsesSavedPolicyAfterRuntimeTeardown(timing: SettingsStore.StartupTiming) async throws {
    for prior in [SessionState.ProxyState.stopped, .localOnly, .running] {
        for policy in AppSettings.General.ProxyStartup.allCases {
            let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = SettingsFiles(directory: root)
            let store = SettingsStore(repository: files)
            let power = PowerSession {}
            power.connectLocal {} stop: {}
            power.acquire = {}
            power.release = {}
            store.update {
                $0.general.proxyStartup = policy
                $0.proxy.keepRunningWhenDisabled = false
            }
            _ = StartupPreferences(store: store, service: TestLoginItem(), power: power, timing: .disabled)
            if prior == .running { store.startCapture(.system) }
            if prior == .localOnly { store.startLocal() }
            try await settleStartup(power)
            let snapshot = store.proxyStateAtExit
            #expect(snapshot == prior)
            power.stop()
            await power.waitUntilStopped()
            #expect(store.state.cleanExit == false)
            store.recordNormalExit(snapshot)
            #expect(store.state.cleanExit == true && store.state.lastProxyState == prior)

            let reopened = SettingsStore(repository: files)
            _ = StartupPreferences(store: reopened, service: TestLoginItem(), power: power, timing: timing)
            if timing == .afterAuthorization {
                #expect(power.phase == .stopped && reopened.state.cleanExit == false)
                #expect(reopened.proxyStateAtExit == prior)
                reopened.completeAuthorization()
            }
            try await settleStartup(power)
            let expected: PowerSession.Phase = switch policy {
            case .stopped: .stopped
            case .automatic: .running
            case .localOnly: .localOnly
            case .restorePrevious: prior == .running ? .running : prior == .localOnly ? .localOnly : .stopped
            }
            #expect(power.phase == expected)
            #expect(reopened.settings.general.proxyStartup == policy)
            power.stop()
            await power.waitUntilStopped()
            reopened.completeAuthorization()
            #expect(power.phase == .stopped)
        }
    }
}

@Test @MainActor func deferredStartupRespectsSafetyAndManualChanges() async throws {
    for policy in [AppSettings.General.ProxyStartup.automatic, .restorePrevious] {
        for action in ["interrupted", "skip", "manual", "ports", "pendingQuit"] {
            let store = SettingsStore()
            store.update { $0.general.proxyStartup = policy }
            store.updateState {
                $0.cleanExit = action != "interrupted"
                $0.lastProxyState = .running
            }
            let power = PowerSession {}
            power.connectLocal {} stop: {}
            power.acquire = { Issue.record("Unexpected system capture") }
            _ = StartupPreferences(store: store, service: TestLoginItem(), power: power, timing: .afterAuthorization)
            switch action {
            case "skip": store.cancelDeferredStartup()
            case "manual":
                store.startLocal()
                try await settleStartup(power)
                #expect(power.phase == .localOnly)
                power.stop()
                await power.waitUntilStopped()
            case "ports":
                let saved = store.update {
                    $0.proxy.keepRunningWhenDisabled = false
                    $0.proxy.mixedPort.enabled = false
                }
                #expect(saved && !store.settings.proxy.hasListener)
            case "pendingQuit":
                store.recordNormalExit()
                #expect(store.state.lastProxyState == .running && store.state.cleanExit == true)
                continue
            default: break
            }
            store.completeAuthorization()
            #expect(power.phase == .stopped)
            #expect(store.awaitingStart == (action == "ports"))
            #expect((store.startupNotice == .interrupted) == (action == "interrupted"))
        }
    }
}
