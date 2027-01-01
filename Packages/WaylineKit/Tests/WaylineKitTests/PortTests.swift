import Foundation
import Synchronization
import Testing
@testable import WaylineApplication
import WaylineDomain
import WaylineMock

private final class TestPorts: PortAvailabilityChecking {
    let occupied = Mutex<Set<Int>>([7890])
    let calls = Mutex<[Int]>([])
    func checkTCP(port: Int, allowLan: Bool) -> PortAvailability {
        calls.withLock { $0.append(port) }
        return allowLan || occupied.withLock { $0.contains(port) } ? .occupied : .available
    }
}

@MainActor private func settle(_ store: SettingsStore, _ power: PowerSession) async throws {
    for _ in 0..<100 {
        if !store.checkingPorts {
            if case .starting = power.phase {} else { return }
        }
        try await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("Preflight did not finish")
}

@Test func recommendationsAvoidDisabledPortsAndOtherSuggestions() async {
    let inspector = PortInspector(MockPortChecker([7890: .occupied, 7891: .denied, 7893: .occupied]))
    var proxy = ProxySettings()
    let single = await inspector.inspect(ListenerPorts(proxy), suggest: true)
    #expect(single.suggestions[.mixed] == 7894)
    #expect(single.results.count == 1)
    proxy.httpPort.enabled = true
    let two = await inspector.inspect(ListenerPorts(proxy), suggest: true)
    #expect(two.suggestions[.mixed] == 7894 && two.suggestions[.http] == 7895)
    #expect(two.issues.count == 2)
    #expect(proxy.httpAddress == "127.0.0.1:7891")
    proxy.mixedPort.port = 65535
    let edge = await PortInspector(MockPortChecker([65535: .occupied])).inspect(ListenerPorts(proxy), suggest: true)
    #expect(edge.suggestions[.mixed] == 65534)
}

@Test func limitedRecommendationsAndLanScope() async {
    let checker = TestPorts()
    let inspector = PortInspector(checker)
    var proxy = ProxySettings()
    proxy.mixedPort.port = 20000
    let loopback = await inspector.inspect(ListenerPorts(proxy))
    #expect(loopback.issues.isEmpty)
    proxy.allowLan = true
    let all = await inspector.inspect(ListenerPorts(proxy), suggest: true)
    #expect(all.results[.mixed] == .occupied && all.suggestions.isEmpty)
    #expect(checker.calls.withLock { $0.count } == 22)
}

@Test @MainActor func saveWarningsAreScopedToListenerChanges() async throws {
    let store = SettingsStore(checker: MockPortChecker([7890: .occupied, 7891: .unknown]))
    let editor = ProxyEditor(store: store)
    editor.keepLocal = false
    let unchanged = try #require(editor.listeners)
    #expect(await editor.saveWarnings(for: unchanged).isEmpty)
    editor.http.enabled = true
    let changed = try #require(editor.listeners)
    #expect(await editor.saveWarnings(for: changed).count == 2)
    #expect(!store.settings.proxy.httpPort.enabled)
    editor.http.text = "7890"
    #expect(editor.listeners == nil)
    editor.http.text = "0"
    #expect(editor.listeners == nil)
}

@Test @MainActor func nonessentialConflictBlocksSystemAndTun() async throws {
    for mode in CaptureMode.allCases {
        let store = SettingsStore(checker: MockPortChecker([7892: .occupied]))
        let power = PowerSession(step: .zero) {}
        store.attach(power)
        store.selectCapture(mode)
        store.update { $0.proxy.socksPort.enabled = true }
        store.togglePower()
        try await settle(store, power)
        #expect(store.portBlock?.report.results[.socks] == .occupied)
        #expect(power.phase == .stopped && store.portRequest == nil)
        store.cancelPortCheck()
        #expect(store.portBlock == nil)
        store.update { $0.proxy.socksPort.enabled = false }
        store.togglePower()
        try await settle(store, power)
        #expect(power.capturing)
    }
}

@Test @MainActor func retryLocalStartupPreservesTarget() async throws {
    let checker = TestPorts()
    let store = SettingsStore(checker: checker)
    let power = PowerSession(step: .zero) {}
    store.update { $0.general.proxyStartup = .localOnly; $0.general.silentLaunch = true }
    _ = StartupPreferences(store: store, service: PortLogin(), power: power)
    try await settle(store, power)
    #expect(store.portBlock?.target == .local && power.phase == .stopped)
    checker.occupied.withLock { $0.removeAll() }
    store.retryPortCheck()
    try await settle(store, power)
    #expect(power.phase == .localOnly && store.portBlock == nil)
    checker.occupied.withLock { $0 = [7890] }
    store.togglePower()
    try await settle(store, power)
    #expect(power.phase == .localOnly && store.portBlock?.target == .capture)
}

@MainActor private final class PortLogin: LoginItemService {
    var status: LoginItemStatus { .disabled }
    func setRegistered(_ registered: Bool) throws {}
    func openLoginItems() {}
}

@Test @MainActor func restartBlockedPreservesCurrentSession() async throws {
    let checker = TestPorts()
    let store = SettingsStore(checker: checker)
    let started = Date.distantPast
    let power = PowerSession(started: started, step: .zero) {}
    store.attach(power)
    store.restartPower()
    try await settle(store, power)
    #expect(store.portBlock?.target == .restart && power.started == started)
    checker.occupied.withLock { $0.removeAll() }
    store.retryPortCheck()
    try await settle(store, power)
    #expect(power.capturing && power.started != started)
}

@Test @MainActor func obsoletePreflightCannotStartOrPublish() async throws {
    let store = SettingsStore(checker: MockPortChecker([7890: .unknown]))
    let power = PowerSession(step: .zero) {}
    store.attach(power)
    store.togglePower()
    store.selectCapture(.tun)
    await Task.yield()
    #expect(store.portBlock == nil && !store.checkingPorts)
    store.togglePower()
    try await settle(store, power)
    #expect(store.portBlock?.report.results[.mixed] == .unknown)
    store.update {
        $0.proxy.mixedPort.enabled = false
        $0.proxy.keepRunningWhenDisabled = false
    }
    #expect(store.portBlock == nil)
    store.togglePower()
    try await settle(store, power)
    #expect(power.capturing)
}

@Test @MainActor func restoredSessionRechecksSavedPorts() async throws {
    let store = SettingsStore(checker: MockPortChecker([7890: .occupied]))
    store.update { $0.general.proxyStartup = .restorePrevious }
    store.updateState { $0.lastProxyState = .running; $0.cleanExit = true }
    let draft = ProxyEditor(store: store)
    draft.mixed.text = "8888"
    let power = PowerSession(step: .zero) {}
    _ = StartupPreferences(store: store, service: PortLogin(), power: power)
    try await settle(store, power)
    #expect(store.portBlock?.report.results[.mixed] == .occupied)
    #expect(store.settings.proxy.mixedPort.port == 7890 && draft.mixed.text == "8888")
    #expect(!power.capturing)
}

@Test @MainActor func menuCaptureAndOverviewPowerShareSession() async throws {
    let store = SettingsStore(checker: MockPortChecker())
    let power = PowerSession(step: .zero) {}
    store.attach(power)
    store.selectCapture(.tun)
    #expect(store.activeCapture == nil && power.phase == .stopped)
    store.startCapture(.system)
    try await settle(store, power)
    #expect(store.activeCapture == .system)
    let start = try #require(power.started)
    store.startCapture(.system)
    #expect(!store.checkingPorts && power.started == start)
    store.startCapture(.tun)
    try await settle(store, power)
    #expect(store.isActive(.tun) && store.isActive(.system) && power.started == start)
    store.stopCapture()
    store.stopCapture()
    #expect(store.activeCapture == nil && power.phase == .localOnly && power.started == start)
    store.togglePower()
    try await settle(store, power)
    #expect(store.activeCapture == .system && power.started == start)
    store.togglePower()
    #expect(power.phase == .localOnly)
    store.stopPower()
    #expect(power.phase == .stopped)
}

@Test @MainActor func localControlIsIndependentOfRetention() async throws {
    let store = SettingsStore()
    let power = PowerSession(step: .zero) {}
    store.attach(power)
    store.update { $0.proxy.keepRunningWhenDisabled = false }
    store.startLocal()
    try await settle(store, power)
    #expect(power.phase == .localOnly)
    store.selectCapture(.tun)
    #expect(power.phase == .localOnly && store.activeCapture == nil)
    store.startCapture(.system)
    #expect(store.activeCapture == .system)
    store.startLocal()
    #expect(store.activeCapture == .system)
    store.stopCapture()
    #expect(power.phase == .stopped)
}

@Test @MainActor func menuTargetSurvivesPortRetryAndFailure() async throws {
    let ports = TestPorts()
    let store = SettingsStore(checker: ports)
    let power = PowerSession(step: .zero) {}
    store.attach(power)
    store.startCapture(.tun)
    try await settle(store, power)
    #expect(store.portBlock?.target == .activate(.tun))
    #expect(store.activeCapture == nil && store.settings.captureMode == "系统代理")
    ports.occupied.withLock { $0 = [] }
    store.retryPortCheck()
    try await settle(store, power)
    #expect(store.activeCapture == .tun)
    ports.occupied.withLock { $0 = [7890] }
    store.startCapture(.system)
    try await settle(store, power)
    #expect(store.portBlock?.target == .activate(.system) && store.activeCapture == .tun)
    store.stopCapture()
    #expect(power.phase == .localOnly && store.portBlock == nil)
}

@Test @MainActor func menuSystemConsentFromStoppedTun() async throws {
    let store = SettingsStore()
    let power = PowerSession(step: .zero) {}
    store.attach(power)
    store.selectCapture(.tun)
    store.update {
        $0.proxy.keepRunningWhenDisabled = false
        $0.proxy.mixedPort.enabled = false
    }
    store.startCapture(.system)
    #expect(store.portRequest == .startSystem && power.phase == .stopped)
    #expect(store.settings.captureMode == "TUN")
    store.enableMixedPort(for: .startSystem)
    try await settle(store, power)
    #expect(store.activeCapture == .system && store.settings.proxy.hasListener)
}

@Test @MainActor func canceledOrFailedMenuStartPreservesPreselection() async throws {
    let store = SettingsStore()
    let power = PowerSession(step: .zero) { throw CocoaError(.fileReadUnknown) }
    store.attach(power)
    store.startCapture(.tun)
    store.stopPower()
    try await Task.sleep(for: .milliseconds(4))
    #expect(power.phase == .stopped && store.settings.captureMode == "系统代理")
    store.startCapture(.tun)
    try await settle(store, power)
    #expect(power.phase == .failed && store.activeCapture == nil && store.settings.captureMode == "系统代理")
}

@Test @MainActor func overviewPowerStopsExistingCaptureAfterBlockedMenuSwitch() async throws {
    let store = SettingsStore(checker: MockPortChecker([7890: .occupied]))
    let power = PowerSession(started: .distantPast, step: .zero) {}
    store.attach(power)
    store.startCapture(.tun)
    try await settle(store, power)
    #expect(store.activeCapture == .system && store.portBlock?.target == .activate(.tun))
    store.togglePower()
    #expect(store.activeCapture == nil && power.phase == .localOnly)
    #expect(store.portBlock == nil && !store.checkingPorts)
    #expect(store.settings.captureMode == "系统代理")
}

@Test func lateAndIncompletePortReportsCannotReplaceNewerResults() {
    var cache = PortResults()
    let saved = ListenerPorts(ProxySettings())
    let old = PortReport(listeners: saved, results: [.mixed: .available], suggestions: [:], checkedAt: .distantFuture)
    let latest = PortReport(listeners: saved, results: [.mixed: .occupied], suggestions: [:], checkedAt: .distantPast)
    cache.publish(latest, request: 2, saved: saved)
    cache.publish(old, request: 1, saved: saved)
    cache.publish(PortReport(listeners: saved, results: [:], suggestions: [:]), request: 3, saved: saved)
    #expect(cache.latest(for: saved) == latest)
    var draft = ProxySettings()
    draft.allowLan = true
    let lan = ListenerPorts(draft)
    draft.httpPort.enabled = true
    let both = ListenerPorts(draft)
    cache.publish(PortReport(listeners: both, results: [.mixed: .occupied, .http: .available], suggestions: [:]),
                  request: 5, saved: saved)
    cache.publish(PortReport(listeners: lan, results: [.mixed: .available], suggestions: [:]), request: 4, saved: saved)
    #expect(cache.latest(for: both)?.results[.http] == .available)
    #expect(cache.latest(for: lan) == nil)
    #expect(cache.latest(for: saved) == latest)
}

@Test @MainActor func saveAndStartupPublishOnlyMatchingPorts() async throws {
    let checker = TestPorts()
    let store = SettingsStore(checker: checker)
    let power = PowerSession(step: .zero) {}
    store.attach(power)
    let editor = ProxyEditor(store: store)
    let saved = ListenerPorts(store.settings.proxy)
    checker.occupied.withLock { $0.removeAll() }
    await store.inspectPorts(saved)
    #expect(store.latestPorts(for: saved)?.results[.mixed] == .available)
    editor.mixed.text = "10000"
    let draft = try #require(editor.listeners)
    checker.occupied.withLock { $0 = [7890] }
    #expect(await editor.saveWarnings(for: draft).isEmpty)
    store.startLocal()
    try await settle(store, power)
    #expect(store.latestPorts(for: saved)?.results[.mixed] == .occupied)
    #expect(store.latestPorts(for: draft)?.results[.mixed] == .available)
    #expect(store.portBlock?.target == .local && power.phase == .stopped)
    editor.save()
    #expect(store.latestPorts(for: ListenerPorts(store.settings.proxy))?.results[.mixed] == .available)
    checker.occupied.withLock { $0 = [10000] }
    store.togglePower()
    try await settle(store, power)
    #expect(store.latestPorts(for: draft)?.results[.mixed] == .occupied)
    #expect(power.phase == .stopped)
}

@Test @MainActor func diagnosticSnapshotComparesStatusesOnly() async throws {
    let checker = TestPorts()
    let store = SettingsStore(checker: checker)
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    let input = drafts.diagnosticInput(.saved)
    let plan = try #require(input.listeners)
    let report = SettingsReport(input: input, ports: await store.inspectPorts(plan), engine: "Mock", date: .distantPast)
    let original = report.redacted
    let same = await store.inspectPorts(plan, suggest: true)
    #expect(!report.portsChanged(comparedWith: same))
    #expect(same?.suggestions[.mixed] != nil)
    checker.occupied.withLock { $0.removeAll() }
    var other = store.settings.proxy
    other.mixedPort.port = 23456
    let unrelated = await store.inspectPorts(ListenerPorts(other))
    #expect(!report.portsChanged(comparedWith: unrelated))
    #expect(!report.portsChanged(comparedWith: store.latestPorts(for: plan)))
    await store.inspectPorts(plan)
    #expect(report.portsChanged(comparedWith: store.latestPorts(for: plan)))
    #expect(report.redacted == original)
    #expect(report.rows.first { $0.id == .binding }?.level == .error)
    #expect(input.evaluate(ports: store.latestPorts(for: plan)).first { $0.id == .binding }?.level == .passed)
}

@Test @MainActor func successfulRefreshDoesNotResumeBlockedOperation() async throws {
    let checker = TestPorts()
    let store = SettingsStore(checker: checker)
    let power = PowerSession(step: .zero) {}
    store.attach(power)
    store.startLocal()
    try await settle(store, power)
    checker.occupied.withLock { $0.removeAll() }
    await store.inspectPorts(ListenerPorts(store.settings.proxy))
    #expect(store.portBlock == nil && power.phase == .stopped)
    #expect(store.startBlock?.target == .local && store.startBlock?.issues.isEmpty == true)
    checker.occupied.withLock { $0 = [7890] }
    store.retryStart()
    try await settle(store, power)
    #expect(store.portBlock?.target == .local && power.phase == .stopped)
    checker.occupied.withLock { $0.removeAll() }
    store.retryPortCheck()
    try await settle(store, power)
    #expect(power.phase == .localOnly)
    #expect(store.latestPorts(for: ListenerPorts(store.settings.proxy))?.issues.isEmpty == true)
}

@Test @MainActor func cancelledInspectionKeepsLastCompletedResult() async throws {
    let checker = TestPorts()
    let store = SettingsStore(checker: checker)
    let saved = ListenerPorts(store.settings.proxy)
    let initial = await store.inspectPorts(saved)
    checker.occupied.withLock { $0.removeAll() }
    let task = Task { @MainActor in await store.inspectPorts(saved) }
    task.cancel()
    let cancelled = await task.value
    #expect(cancelled == nil && store.latestPorts(for: saved) == initial)
    #expect(checker.calls.withLock { $0 } == [7890])
}

@Test @MainActor func immediateRestoreLetsCoreBindDespiteRetiredConnection() async throws {
    for local in [true, false] {
        let checker = TestPorts() // GUI bind would still return EADDRINUSE.
        let store = SettingsStore(checker: checker)
        store.updateState { $0.lastProxyState = local ? .localOnly : .running; $0.cleanExit = true }
        let power = PowerSession {}
        var events = [String]()
        power.connectLocal { events.append("bind") } stop: {}
        power.acquire = { events.append("capture") }
        _ = StartupPreferences(store: store, service: PortLogin(), power: power)
        try await settle(store, power)
        #expect(power.phase == (local ? .localOnly : .running))
        #expect(events == (local ? ["bind"] : ["bind", "capture"]))
        #expect(store.portBlock == nil && checker.calls.withLock { $0.isEmpty })
    }
}

@Test @MainActor func coreConflictPreservesTargetUntilSuccessfulRetry() async throws {
    for target in [SettingsStore.StartTarget.local, .capture, .activate(.system), .activate(.tun)] {
        let store = SettingsStore(checker: MockPortChecker())
        store.update { $0.proxy.socksPort = ProxyPort(enabled: true, port: 8100) }
        let power = PowerSession {}
        let occupied = Mutex(true)
        var captures = 0
        power.connectLocal { if occupied.withLock({ $0 }) { throw ListenerConflict(port: 8100) } } stop: {}
        power.acquire = { captures += 1 }
        power.launchTUN = {
            if occupied.withLock({ $0 }) { throw ListenerConflict(port: 8100) }
            captures += 1
        }
        store.attach(power)
        switch target {
        case .local: store.startLocal()
        case .capture: store.togglePower()
        case .activate(let mode): store.startCapture(mode)
        default: fatalError()
        }
        try await settle(store, power)
        #expect(power.phase == .failed && captures == 0)
        #expect(store.portBlock?.target == target)
        #expect(store.portBlock?.report.results == [.socks: .occupied])
        #expect(store.portBlock?.report.issues.count == 1)
        // A TCP-only settings refresh cannot clear a real UDP conflict.
        await store.inspectPorts(ListenerPorts(store.settings.proxy))
        #expect(store.portBlock?.target == target)
        occupied.withLock { $0 = false }
        store.retryPortCheck()
        try await settle(store, power)
        #expect(store.portBlock == nil)
        #expect(power.phase == (target == .local ? .localOnly : .running))
        #expect(captures == (target == .local ? 0 : 1))
        #expect(power.usingTUN == (target == .activate(.tun)))
    }
}

@Test @MainActor func lanSwitchReusesOwnPortButReportsOtherListeners() async throws {
    let store = SettingsStore(checker: TestPorts())
    var draft = store.settings.proxy
    store.runningListeners = ListenerPorts(draft)
    draft.allowLan = true
    draft.httpPort.enabled = true
    let report = try #require(await store.inspectPorts(ListenerPorts(draft), suggest: true))
    #expect(report.results[.mixed] == .available && report.suggestions[.mixed] == nil)
    #expect(report.results[.http] == .occupied)
    store.runningListeners = ListenerPorts(draft)
    #expect(await store.inspectPorts(ListenerPorts(draft))?.issues.isEmpty == true)
    draft.allowLan = false
    #expect(await store.inspectPorts(ListenerPorts(draft))?.issues.isEmpty == true)
    store.runningListeners = nil
    #expect(await store.inspectPorts(ListenerPorts(draft))?.results[.mixed] == .occupied)
}

@Test @MainActor func warmSystemCaptureReusesOnlyMatchingRunningListeners() async throws {
    let checker = TestPorts()
    checker.occupied.withLock { $0.removeAll() }
    let store = SettingsStore(checker: checker)
    let power = PowerSession {}
    var launches = 0
    var acquisitions = 0
    power.connectLocal { launches += 1 } stop: {}
    power.acquire = { acquisitions += 1 }
    power.release = {}
    store.attach(power)
    store.startLocal()
    try await settle(store, power)
    #expect(power.phase == .localOnly)
    #expect(checker.calls.withLock { $0.isEmpty })
    store.runningListeners = ListenerPorts(store.settings.proxy)

    for menu in [true, false] {
        if menu { store.startCapture(.system) } else { store.togglePower() }
        #expect(!store.checkingPorts)
        try await settle(store, power)
        #expect(power.capturing)
        store.stopCapture()
        await power.waitUntilStopped()
        #expect(power.phase == .localOnly)
    }
    #expect(launches == 1 && acquisitions == 2)
    #expect(checker.calls.withLock { $0.isEmpty })

    // A pending port change must still be checked against other applications.
    store.update { $0.proxy.mixedPort.port = 8100 }
    checker.occupied.withLock { $0 = [8100] }
    store.startCapture(.system)
    try await settle(store, power)
    #expect(store.portBlock?.report.results[.mixed] == .occupied)
    #expect(checker.calls.withLock { $0 } == [8100])
    #expect(power.phase == .localOnly && acquisitions == 2)
}
