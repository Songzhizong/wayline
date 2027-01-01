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
        var plan = try ProxyPlan(settings: settings, live: settings.proxy)
        #expect(plan.http == 7890 && plan.https == 7890 && plan.socks == 7890)
        #expect(plan.simple && plan.exceptions.contains("10.0.0.0/8"))
        let previous = settings.proxy
        settings.proxy.allowLan = true
        #expect(throws: ProxyPlan.Issue.self) { try ProxyPlan(settings: settings, live: previous) }
        #expect(try ProxyPlan(settings: settings, live: settings.proxy) == plan)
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
        #expect(try ProxyPlan(settings: settings, live: settings.proxy) == plan)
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
        let previous = store.proxyStateAtExit
        power.stop()
        await power.waitUntilStopped()
        #expect(events == ["ready", "verified", "restore", "verified", "restore", "shutdown"])
        #expect(power.phase == .stopped)
        store.recordNormalExit(previous)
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
    store.recordNormalExit(.running)
    store.beginSession()
    for _ in 0..<100 where !power.capturing { try await Task.sleep(for: .milliseconds(2)) }
    #expect(store.activeCapture == .system)
    store.stopCapture()
    await power.waitUntilStopped()
    #expect(power.phase == .stopped)
    #expect(events == ["local", "system", "restore", "stop"])
}

@Test @MainActor func firstSetupSuppressesSavedAutomaticCapture() {
    for preference in AppSettings.General.ProxyStartup.allCases {
        let power = PowerSession {}
        let store = SettingsStore()
        power.connectLocal {} stop: {}
        power.acquire = {}
        power.release = {}
        store.attach(power)
        store.update { $0.general.proxyStartup = preference }
        store.recordNormalExit(.running)
        store.beginSession(timing: .disabled)
        store.completeAuthorization()
        #expect(power.phase == .stopped)
        #expect(store.settings.general.proxyStartup == preference)
    }
}

@Test @MainActor func manualTUNUsesDedicatedLaunchAndKeepsPreference() async throws {
    let store = SettingsStore()
    let power = PowerSession {}
    var events = [String]()
    power.connectLocal { events.append("local") } stop: { events.append("shutdown") }
    power.acquire = { events.append("system") }
    power.launchTUN = { events.append("tun") }
    power.releaseTUN = { events.append("detach") }
    power.finishTUN = { events.append($0 ? "resume" : "discard") }
    store.attach(power)
    store.selectCapture(.tun)
    store.update { $0.general.proxyStartup = .automatic }
    store.beginSession()
    #expect(!power.capturing && events.isEmpty && store.startBlock != nil)
    store.togglePower()
    for _ in 0..<100 where !power.capturing { try await Task.sleep(for: .milliseconds(5)) }
    #expect(power.usingTUN && store.activeCapture == .tun && events == ["tun"])
    #expect(store.proxyStateAtExit == .tun)
    store.selectCapture(.system)
    #expect(store.startBlock != nil && store.activeCapture == .tun)
    store.stopCapture()
    await power.waitUntilStopped()
    for _ in 0..<100 where power.phase != .localOnly { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!power.usingTUN && power.phase == .localOnly && store.settings.captureMode == "TUN")
    store.startCapture(.tun)
    for _ in 0..<100 where !power.capturing { try await Task.sleep(for: .milliseconds(5)) }
    #expect(store.activeCapture == .tun)
    power.stop()
    await power.waitUntilStopped()
    #expect(events == ["tun", "detach", "resume", "tun", "detach", "shutdown", "resume"])
}

@Test @MainActor func waitingTUNResumesIndependentlyAndHonorsStop() async throws {
    let power = PowerSession {}
    let store = SettingsStore()
    store.attach(power)
    power.connectLocal {} stop: {}
    power.acquire = {}
    var starts = 0
    power.launchTUN = { starts += 1 }
    power.activate(tun: true) { true }
    for _ in 0..<100 where !power.usingTUN { try await Task.sleep(for: .milliseconds(5)) }
    power.waitForTUN(.network)
    #expect(power.waitingForTUN && store.isActive(.tun))
    power.launchTUN = { starts += 1; throw CancellationError() }
    power.restoreTUN { _ in true }
    while power.addingCapture { await Task.yield() }
    #expect(power.waitingForTUN && starts == 2)
    power.launchTUN = { starts += 1 }
    power.restoreTUN { _ in false }
    power.restoreTUN { _ in false }
    while power.addingCapture { await Task.yield() }
    #expect(starts == 3 && power.usingTUN && !power.waitingForTUN)
    power.activate { true }
    while power.addingCapture { await Task.yield() }
    power.waitForTUN(.network)
    store.stopCapture(.system)
    await power.waitUntilStopped()
    #expect(!power.usingSystem && power.waitingForTUN)
    store.togglePower()
    await power.waitUntilStopped()
    power.restoreTUN { _ in false }
    #expect(!power.waitingForTUN && !power.usingTUN && starts == 3)
}

@Test @MainActor func cancellingTUNRestoreKeepsTheSystemLease() async throws {
    let power = PowerSession {}
    let store = SettingsStore()
    power.connectLocal {} stop: {}
    power.acquire = {}
    power.launchTUN = {}
    store.attach(power)
    power.activate { true }
    for _ in 0..<100 where !power.usingSystem { try await Task.sleep(for: .milliseconds(5)) }
    power.activate(tun: true) { true }
    for _ in 0..<100 where !power.bothActive { try await Task.sleep(for: .milliseconds(5)) }
    try #require(power.bothActive)
    var events = [String]()
    power.releaseTUN = { events.append("detach") }
    power.launchTUN = {
        events.append("restore")
        defer { events.append("rollback") }
        try await Task.sleep(for: .seconds(10))
    }
    power.waitForTUN(.network)
    power.restoreTUN { _ in Issue.record("Cancellation is not a network failure"); return false }
    for _ in 0..<100 where events.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    store.stopCapture(.tun)
    await power.waitUntilStopped()
    #expect(events == ["restore", "rollback", "detach"])
    #expect(!power.waitingForTUN && !power.usingTUN && power.usingSystem && !power.addingCapture)
    power.stop()
    await power.waitUntilStopped()
}

@Test @MainActor func tunCancellationFinishesOnceAfterCleanup() async throws {
    let power = PowerSession {}
    var events = [String]()
    power.connectLocal {} stop: { events.append("shutdown") }
    power.acquire = {}
    power.launchTUN = {
        events.append("pause")
        defer { events.append("rollback") }
        try await Task.sleep(for: .seconds(10))
    }
    power.finishTUN = { events.append($0 ? "resume" : "discard") }
    power.activate(tun: true) { true }
    while events.isEmpty { await Task.yield() }
    power.stop()
    await power.waitUntilStopped()
    #expect(events == ["pause", "rollback", "shutdown", "resume"])
    power.launchTUN = {}
    power.activate(tun: true) { true }
    for _ in 0..<100 where !power.usingTUN { try await Task.sleep(for: .milliseconds(5)) }
    power.lostTUN()
    power.stop()
    await power.waitUntilStopped()
    #expect(events.suffix(2) == ["discard", "shutdown"])
}

@Test @MainActor func tunRejectsUnsupportedOptionsAndNeverFallsBackToSystemProxy() async throws {
    let store = SettingsStore()
    let power = PowerSession {}
    power.connectLocal { Issue.record("Unexpected local launch") } stop: {}
    power.acquire = { Issue.record("Unexpected system capture") }
    var attempts = 0
    power.launchTUN = { attempts += 1; throw HelperFailure.tunConflict }
    store.attach(power)
    store.update { $0.tun.mtu = 1400 }
    store.startCapture(.tun)
    #expect(store.startBlock != nil && power.phase == .stopped)
    store.update { $0.tun = TUNSettings(); $0.kernel.interfaceName = "en0" }
    store.startCapture(.tun)
    #expect(store.startBlock != nil && power.phase == .stopped)
    store.update { $0.kernel.interfaceName = "" }
    store.startCapture(.tun)
    for _ in 0..<100 where power.phase != .failed { try await Task.sleep(for: .milliseconds(5)) }
    #expect(power.phase == .failed && !power.usingTUN && attempts == 1)
    #expect(store.activeCapture == nil && store.settings.captureMode == CaptureMode.system.rawValue)
}

@Test @MainActor func failedWarmTUNKeepsTheLocalListener() async throws {
    let store = SettingsStore()
    let power = PowerSession {}
    var events = [String]()
    power.connectLocal { events.append("listen") } stop: { events.append("stop") }
    power.acquire = { Issue.record("Unexpected system proxy") }
    power.launchTUN = { events.append("tun"); throw HelperFailure.tunConflict }
    store.attach(power)
    store.startLocal()
    for _ in 0..<100 where power.phase != .localOnly { try await Task.sleep(for: .milliseconds(5)) }
    store.startCapture(.tun)
    for _ in 0..<100 where power.phase != .localOnly { try await Task.sleep(for: .milliseconds(5)) }
    #expect(power.phase == .localOnly && !power.usingTUN)
    #expect(events == ["listen", "tun"])
    power.stop()
    await power.waitUntilStopped()
}

@Test @MainActor func interruptedTUNPowerRetriesTUN() async throws {
    let store = SettingsStore()
    let power = PowerSession {}
    var launches = 0
    power.connectLocal { Issue.record("Unexpected local launch") } stop: {}
    power.acquire = { Issue.record("Unexpected system proxy") }
    power.launchTUN = { launches += 1 }
    store.attach(power)
    store.selectCapture(.tun)
    store.togglePower()
    for _ in 0..<100 where !power.capturing { try await Task.sleep(for: .milliseconds(5)) }
    power.terminated()
    #expect(!power.usingTUN && power.phase == .failed)
    store.togglePower()
    for _ in 0..<100 where !power.capturing { try await Task.sleep(for: .milliseconds(5)) }
    #expect(launches == 2 && power.usingTUN && store.activeCapture == .tun)
    power.stop()
    await power.waitUntilStopped()
}

@Test @MainActor func independentCaptureLeases() async throws {
    for first in [CaptureMode.system, .tun] {
        let second: CaptureMode = first == .tun ? .system : .tun
        let store = SettingsStore()
        let power = PowerSession {}
        var events = [String]()
        var fail = false
        power.connectLocal { events.append("listen") } stop: { events.append("shutdown") }
        power.acquire = { [weak power] in
            #expect(power?.startingTUN == false)
            if fail { throw HelperFailure.busy }
            events.append("system")
        }
        power.release = { events.append("restore") }
        power.launchTUN = { [weak power] in
            #expect(power?.startingTUN == true)
            if fail { throw HelperFailure.tunConflict }
            events.append("tun")
        }
        power.releaseTUN = { events.append("detach") }
        store.attach(power)
        store.update { $0.proxy.keepRunningWhenDisabled = false }
        store.startCapture(first)
        for _ in 0..<100 where !power.capturing { try await Task.sleep(for: .milliseconds(5)) }
        let started = power.started
        fail = true
        store.startCapture(second)
        for _ in 0..<100 where power.addingCapture { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!power.startingTUN && store.isActive(first) && !store.isActive(second))
        fail = false
        store.startCapture(second)
        for _ in 0..<100 where !power.bothActive { try await Task.sleep(for: .milliseconds(5)) }
        #expect(store.isActive(.system) && store.isActive(.tun))
        #expect(store.proxyStateAtExit == .systemAndTUN)
        store.stopCapture(first)
        await power.waitUntilStopped()
        #expect(store.isActive(second) && !store.isActive(first))
        #expect(power.started == started && !events.contains("shutdown"))
        #expect(events.last == (first == .system ? "restore" : "detach"))
        store.stopCapture(second)
        await power.waitUntilStopped()
        #expect(power.phase == .stopped && events.last == "shutdown")
    }
}

@Test @MainActor func restoreTUNAfterCleanExit() async throws {
    for both in [false, true] {
        let store = SettingsStore()
        let power = PowerSession {}
        var events = [String]()
        power.connectLocal { events.append("local") } stop: {}
        power.acquire = { events.append("system") }
        power.launchTUN = { events.append("tun") }
        store.attach(power)
        let saved: SessionState.ProxyState = both ? .systemAndTUN : .tun
        store.recordNormalExit(saved)
        let data = try JSONEncoder().encode(store.state)
        #expect(try JSONDecoder().decode(SessionState.self, from: data).lastProxyState == saved)
        store.beginSession(timing: .afterAuthorization)
        #expect(events.isEmpty)
        store.completeAuthorization()
        for _ in 0..<100 where !power.usingTUN { try await Task.sleep(for: .milliseconds(5)) }
        #expect(events == (both ? ["local", "system", "tun"] : ["tun"]))
        #expect(store.proxyStateAtExit == saved)
        power.stop()
        await power.waitUntilStopped()
        events.removeAll()
        store.beginSession()
        #expect(store.startupNotice == .interrupted)
        #expect(power.phase == .stopped && events.isEmpty)
    }
}

@Test @MainActor func restoreTUNFailureKeepsOnlyPreviouslyActiveSystemProxy() async throws {
    for both in [false, true] {
        let store = SettingsStore()
        let power = PowerSession {}
        var attempted = false
        power.connectLocal {} stop: {}
        power.acquire = { #expect(both) }
        power.launchTUN = { attempted = true; throw HelperFailure.tunConflict }
        store.attach(power)
        store.recordNormalExit(both ? .systemAndTUN : .tun)
        store.beginSession()
        for _ in 0..<100 where !attempted { try await Task.sleep(for: .milliseconds(5)) }
        #expect(attempted && !power.usingTUN)
        #expect(store.proxyStateAtExit == (both ? .running : .stopped))
    }
}

@Test @MainActor func restoreBothContinuesOnlyAfterIndependentProxyConflict() async {
    for conflict in [true, false] {
        let store = SettingsStore()
        let power = PowerSession {}
        var events = [String]()
        power.connectLocal {} stop: {}
        power.acquire = {
            events.append("system")
            if conflict { throw PowerSession.ProxyConflict() }
            throw HelperFailure.approval
        }
        power.launchTUN = { events.append("tun") }
        store.attach(power)
        let preferred = store.settings.captureMode
        store.recordNormalExit(.systemAndTUN)
        store.beginSession()
        while case .starting = power.phase { await Task.yield() }
        #expect(events == (conflict ? ["system", "tun"] : ["system"]))
        #expect(power.usingTUN == conflict && !power.usingSystem)
        #expect(store.settings.captureMode == preferred)
        power.stop()
        await power.waitUntilStopped()
    }
}

@Test @MainActor func sharingOutlivesLastCaptureUntilExplicitStop() async throws {
    for mode in [CaptureMode.system, .tun] {
        let store = SettingsStore()
        let power = PowerSession {}
        var stopped = false
        power.connectLocal {} stop: { stopped = true }
        power.acquire = {}
        power.release = {}
        power.launchTUN = {}
        power.releaseTUN = {}
        store.attach(power)
        store.update { $0.proxy.allowLan = true; $0.proxy.keepRunningWhenDisabled = false }
        store.startCapture(mode)
        for _ in 0..<100 where !power.capturing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(store.isActive(mode))
        store.stopCapture(mode)
        await power.waitUntilStopped()
        #expect(power.phase == .localOnly && !stopped)
        store.stopPower()
        await power.waitUntilStopped()
        #expect(power.phase == .stopped && stopped)
    }
}
