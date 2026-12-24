import Foundation
import Testing
@testable import WaylineApplication
import WaylineDomain
import WaylineSystemProxy

@MainActor struct SystemPowerTests {
    private func settle(_ power: PowerSession) async throws {
        for _ in 0..<500 {
            if case .starting = power.phase { try await Task.sleep(for: .milliseconds(2)) }
            else { return }
        }
        Issue.record("接管状态未稳定")
    }

    @Test func liveEndpointsAndAuthentication() throws {
        var settings = AppSettings()
        settings.systemProxy.socks = true
        var plan = try ProxyPlan(settings: settings, live: settings.proxy)
        #expect(plan.http == 7890 && plan.https == 7890 && plan.socks == 7890)
        #expect(plan.simple && plan.exceptions.contains("10.0.0.0/8"))
        let previous = settings.proxy
        settings.proxy.httpPort.enabled = true
        settings.proxy.socksPort.enabled = true
        settings.bypass.bypassLAN = false
        settings.systemProxy.automatic = false
        settings.systemProxy.serviceIDs = [UUID().uuidString]
        #expect(throws: ProxyPlan.Issue.self) { try ProxyPlan(settings: settings, live: previous) }
        plan = try ProxyPlan(settings: settings, live: settings.proxy)
        #expect(plan.http == 7891 && plan.https == 7891 && plan.socks == 7892)
        #expect(plan.services == settings.systemProxy.serviceIDs && plan.exceptions == settings.bypass.bypassList)
        settings.proxy.credentialID = UUID()
        #expect(throws: ProxyPlan.Issue.self) { try ProxyPlan(settings: settings, live: settings.proxy) }
        settings.proxy.credentialID = nil
        settings.proxy.mixedPort.enabled = false
        settings.proxy.httpPort.enabled = false
        #expect(throws: ProxyPlan.Issue.self) { try ProxyPlan(settings: settings, live: settings.proxy) }
    }

    @Test func transitionsAndExitOrder() async throws {
        let store = SettingsStore()
        let power = PowerSession {}
        var events = [String]()
        power.connectLocal { events.append("ready") } stop: { events.append("shutdown") }
        power.acquire = { events.append("verified") }
        power.release = { events.append("restore") }
        store.attach(power)
        store.togglePower()
        #expect(!power.capturing)
        try await settle(power)
        #expect(power.capturing)
        store.startCapture(.tun)
        #expect(store.activeCapture == .system)
        store.stopCapture()
        await power.waitUntilStopped()
        #expect(power.phase == .localOnly)
        store.startCapture(.system)
        try await settle(power)
        #expect(power.capturing)
        power.stop()
        await power.waitUntilStopped()
        #expect(events == ["ready", "verified", "restore", "verified", "restore", "shutdown"])
        #expect(power.phase == .stopped)
        store.recordNormalExit(wasSystem: true)
        #expect(store.state.lastProxyState == .running)
    }

    @Test func startupFailureAndInterruptedSession() async throws {
        let store = SettingsStore()
        let power = PowerSession {}
        var attempts = 0
        power.connectLocal { throw CancellationError() } stop: {}
        power.acquire = { attempts += 1 }
        store.attach(power)
        store.togglePower()
        try await settle(power)
        #expect(power.phase == .failed && attempts == 0)
        power.stop()
        await power.waitUntilStopped()
        store.update { $0.general.proxyStartup = .automatic }
        store.updateState { $0.cleanExit = false }
        store.beginSession()
        #expect(power.phase == .stopped && store.startupNotice == .interrupted)
    }

    @Test func failedCaptureAndCancellation() async throws {
        let power = PowerSession {}
        power.connectLocal {} stop: {}
        power.acquire = { throw HelperFailure.approval }
        power.toggle()
        try await settle(power)
        #expect(power.phase == .localOnly)
        power.acquire = { try await Task.sleep(for: .seconds(5)) }
        power.toggle()
        power.stop()
        await power.waitUntilStopped()
        #expect(power.phase == .stopped && power.started == nil)
    }
}

@Test func untrustedProxyRequests() throws {
    let duplicate = UUID().uuidString
    for request in [
        ProxyPlan(http: nil, https: nil, socks: nil, services: nil, exceptions: [], simple: false),
        ProxyPlan(http: 0, https: nil, socks: nil, services: nil, exceptions: [], simple: false),
        ProxyPlan(http: 65536, https: nil, socks: nil, services: nil, exceptions: [], simple: false),
        ProxyPlan(http: 80, https: nil, socks: nil, services: [], exceptions: [], simple: false),
        ProxyPlan(http: 80, https: nil, socks: nil, services: [duplicate, duplicate], exceptions: [], simple: false),
        ProxyPlan(http: 80, https: nil, socks: nil, services: ["en0"], exceptions: [], simple: false),
        ProxyPlan(http: 80, https: nil, socks: nil, services: nil, exceptions: ["host\nsecond"], simple: false)
    ] {
        let decoded = try JSONDecoder().decode(ProxyPlan.self, from: JSONEncoder().encode(request))
        #expect(throws: ProxyPlan.Issue.self) { try decoded.validate() }
    }
}

@Test @MainActor func restoreActualSystemModeAndFullyStop() async throws {
    let power = PowerSession {}
    let store = SettingsStore()
    var events = [String]()
    power.connectLocal { events.append("local") } stop: { events.append("stop") }
    power.acquire = { events.append("system") }
    power.release = { events.append("restore") }
    store.attach(power)
    store.update {
        $0.general.proxyStartup = .restorePrevious
        $0.proxy.keepRunningWhenDisabled = false
    }
    store.recordNormalExit(wasSystem: true)
    store.beginSession()
    for _ in 0..<100 where !power.capturing { try await Task.sleep(for: .milliseconds(2)) }
    #expect(store.activeCapture == .system)
    store.stopCapture()
    await power.waitUntilStopped()
    #expect(power.phase == .stopped)
    #expect(events == ["local", "system", "restore", "stop"])
}

@Test @MainActor func firstSetupSuppressesSavedAutomaticCapture() {
    for preference in [AppSettings.General.ProxyStartup.stopped, .automatic, .restorePrevious] {
        let power = PowerSession {}
        let store = SettingsStore()
        power.connectLocal {} stop: {}
        power.acquire = {}
        power.release = {}
        store.attach(power)
        store.update { $0.general.proxyStartup = preference }
        store.recordNormalExit(wasSystem: true)
        store.beginSession(allowAutomatic: false)
        #expect(power.phase == .stopped)
        #expect(store.settings.general.proxyStartup == preference)
    }
}

@Test @MainActor func updatedSessionResumesOnlyCleanActiveSystemProxy() async throws {
    for (clean, active) in [(true, true), (false, true), (true, false)] {
        let power = PowerSession {}
        let store = SettingsStore()
        power.connectLocal {} stop: {}
        power.acquire = {}
        power.release = {}
        store.attach(power)
        store.update { $0.general.proxyStartup = .stopped }
        store.updateState {
            $0.cleanExit = clean
            $0.lastProxyState = active ? .running : .stopped
        }
        store.beginSession(resumeUpdatedSystem: true)
        await power.waitUntilStopped()
        for _ in 0..<100 where clean && active && !power.capturing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(power.capturing == (clean && active))
        #expect(store.settings.general.proxyStartup == .stopped)
        power.stop()
        await power.waitUntilStopped()
    }
}
