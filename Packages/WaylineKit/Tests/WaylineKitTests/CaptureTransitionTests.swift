import Foundation
import Testing
@testable import WaylineApplication
import WaylineDomain
import WaylineMock

@MainActor
struct CaptureTransitionTests {
    private func settle(_ store: SettingsStore, _ power: PowerSession) async throws {
        for _ in 0..<500 {
            if !store.checkingPorts {
                switch power.phase {
                case .starting: break
                default: return
                }
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("模拟启动未结束")
    }

    @Test func latestCaptureRequestWins() async throws {
        let store = SettingsStore(checker: MockPortChecker())
        let power = PowerSession(started: .distantPast, step: .zero) {}
        store.attach(power)
        store.startCapture(.tun)
        #expect(store.checkingPorts)
        store.startCapture(.system)
        try await settle(store, power)
        #expect(store.activeCapture == .system)
        #expect(power.started == .distantPast)
    }

    @Test func savedListenerInvalidatesPendingStart() async throws {
        for action in [SettingsStore.StartTarget.capture, .local, .restart, .activate(.tun)] {
            let store = SettingsStore()
            let power = PowerSession(started: action == .restart ? .distantPast : nil, step: .zero) {}
            store.attach(power)
            switch action {
            case .capture: store.togglePower()
            case .local: store.startLocal()
            case .restart: store.restartPower()
            case .activate(let mode): store.startCapture(mode)
            case .switchTo: Issue.record("Unexpected target")
            }
            #expect(power.phase == .starting(1))
            #expect(store.update { $0.proxy.mixedPort.port = 18900 })
            try await settle(store, power)
            #expect(power.phase == .stopped)
            #expect(store.activeCapture == nil && store.settings.proxy.mixedPort.port == 18900)
            #expect(store.settings.captureMode == CaptureMode.system.rawValue)
        }
    }

    @Test func transitionsPreserveChoicesAndListeners() async throws {
        let store = SettingsStore(checker: MockPortChecker())
        let power = PowerSession(step: .zero) {}
        store.attach(power)
        store.updateState {
            $0.mockProfile = "A"
            $0.mockMode = RoutingMode.global.rawValue
            $0.globalExits = ["A": "A:group"]
            $0.mockSelections = ["A": ["A:group": "A:node"], "personal": ["personal:g": "personal:n"]]
        }
        var proxy = store.settings.proxy
        proxy.mixedPort.port = 18901
        proxy.socksPort.enabled = true
        proxy.allowLan = true
        let login = try ProxyLogin(username: UUID().uuidString, password: UUID().uuidString)
        #expect(store.saveProxy(proxy, newLogin: login))
        let state = store.state
        let saved = store.settings.proxy
        #expect(saved.credentialID != nil)
        for mode in [CaptureMode.system, .tun, .system] {
            store.startCapture(mode)
            try await settle(store, power)
            #expect(store.activeCapture == mode)
            let started = try #require(power.started)
            store.stopCapture()
            #expect(power.phase == .localOnly && power.started == started)
            store.selectCapture(mode == .system ? .tun : .system)
            #expect(store.activeCapture == nil)
            store.restartPower()
            try await settle(store, power)
            #expect(power.phase == .localOnly)
            store.togglePower()
            try await settle(store, power)
            #expect(store.activeCapture == (mode == .system ? .tun : .system))
            store.selectCapture(mode)
            try await settle(store, power)
            #expect(store.activeCapture == mode)
            store.restartPower()
            try await settle(store, power)
            #expect(store.activeCapture == mode)
            store.stopPower()
            #expect(store.state == state && store.settings.proxy == saved)
            #expect(try store.login() == login)
        }
    }

    @Test func blockedSwitchKeepsRunningModeAndExitRecord() async throws {
        for mode in CaptureMode.allCases {
            let store = SettingsStore(checker: MockPortChecker([18903: .occupied]))
            store.selectCapture(mode)
            store.update { $0.proxy.mixedPort.port = 18903 }
            let power = PowerSession(started: .distantPast) {}
            store.attach(power)
            let target: CaptureMode = mode == .system ? .tun : .system
            let saved = store.settings
            store.startCapture(target)
            try await settle(store, power)
            #expect(store.portBlock?.target == .activate(target))
            #expect(store.settings == saved && store.activeCapture == mode)
            #expect(power.started == .distantPast)
            store.recordNormalExit()
            #expect(store.state.cleanExit == true && store.state.lastProxyState == .running)
        }
    }

    @Test func cancelledSystemConsentKeepsTunAndLocalSession() {
        let store = SettingsStore()
        store.selectCapture(.tun)
        store.update {
            $0.proxy.mixedPort.enabled = false
            $0.proxy.socksPort.enabled = true
        }
        let power = PowerSession(started: .distantPast) {}
        store.attach(power)
        let saved = store.settings
        store.startCapture(.system)
        #expect(store.portRequest == .startSystem)
        store.portRequest = nil
        #expect(store.activeCapture == .tun && store.settings == saved)
        store.stopCapture()
        store.startCapture(.system)
        #expect(store.portRequest == .startSystem)
        store.portRequest = nil
        #expect(store.settings == saved && store.activeCapture == nil)
        #expect(power.phase == .localOnly && power.started == .distantPast)
    }

    @Test func runningProxyEditsAndDefaultsPreserveCapture() {
        let store = SettingsStore()
        store.selectCapture(.tun)
        let power = PowerSession(started: .distantPast) {}
        store.attach(power)
        let editor = ProxyEditor(store: store)
        editor.mixed.text = "18902"
        editor.allowLan = true
        editor.save()
        #expect(store.settings.proxy.mixedPort.port == 18902 && store.settings.proxy.allowLan)
        #expect(store.activeCapture == .tun && power.started == .distantPast)
        editor.load(ProxySettings())
        #expect(store.settings.proxy.mixedPort.port == 18902)
        editor.save()
        #expect(store.settings.proxy == ProxySettings())
        #expect(store.activeCapture == .tun && power.started == .distantPast)
    }

    @Test func newLoginCancelsStartButUnrelatedEditDoesNot() async throws {
        let store = SettingsStore()
        store.update { $0.proxy.allowLan = true }
        let power = PowerSession(step: .zero) {}
        store.attach(power)
        store.togglePower()
        let login = try ProxyLogin(username: UUID().uuidString, password: UUID().uuidString)
        #expect(store.saveProxy(store.settings.proxy, newLogin: login))
        #expect(power.phase == .stopped)
        store.startCapture(.tun)
        store.update { $0.general.silentLaunch = true }
        try await settle(store, power)
        #expect(store.activeCapture == .tun && store.settings.general.silentLaunch)
    }

    @Test func failedTunRestartDoesNotFallBack() async throws {
        let store = SettingsStore()
        store.selectCapture(.tun)
        let power = PowerSession(started: .distantPast, step: .zero) { throw CocoaError(.fileReadUnknown) }
        store.attach(power)
        store.restartPower()
        try await settle(store, power)
        #expect(power.phase == .failed && store.activeCapture == nil)
        #expect(store.settings.captureMode == CaptureMode.tun.rawValue)
        store.recordNormalExit()
        #expect(store.state.lastProxyState == .stopped)
    }
}
