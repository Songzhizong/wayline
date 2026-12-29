import Foundation
import Observation
import Synchronization
import Testing
@testable import WaylineApplication
import WaylineDomain

@MainActor private func makeDrafts(_ store: SettingsStore) -> SettingsDrafts {
    SettingsDrafts(store: store, services: { [.init(id: "wifi", name: "Wi-Fi")] }, interfaces: { ["en0"] })
}

@MainActor private func compare(_ display: SettingsPresentation, _ drafts: SettingsDrafts) {
    #expect(display.changed == drafts.changed)
    for scope in [DiagnosticInput.Scope.saved, .page(.proxy), .page(.capture), .page(.core), .page(.testing), .combined] {
        let fresh = drafts.diagnosticInput(scope)
        let snapshot = display.snapshot(scope)
        #expect(snapshot.input == fresh)
        let ports = drafts.proxy.store.latestPorts(for: fresh.listeners)
        #expect(snapshot.rows(ports: ports) == fresh.evaluate(ports: ports))
        if case .page(let page) = scope {
            #expect(display.rows(for: page) == fresh.evaluate(ports: ports))
            #expect(display.failure(for: page)?.field == drafts.failure(for: page)?.field)
        }
    }
}

@Test @MainActor func displayScopesTrackOnlyTheirDraftAndMatchFreshChecks() throws {
    let store = SettingsStore()
    let drafts = makeDrafts(store)
    let display = SettingsPresentation(drafts: drafts)
    compare(display, drafts)
    let original = display.snapshot(.saved)
    let capture = display.snapshot(.page(.capture))
    let combined = display.snapshot(.combined)
    drafts.kernel.draft.sniffer.mode = .custom
    drafts.kernel.force = "bad host"
    drafts.kernel.draft.keepAliveIdle = 0
    #expect(display.snapshot(.saved) === original)
    #expect(display.snapshot(.page(.capture)) === capture)
    #expect(display.snapshot(.combined) !== combined)
    compare(display, drafts)
    drafts.capture.text = "bad domain"
    drafts.capture.tun.included = "invalid"
    drafts.capture.system.draft.automatic = false
    drafts.proxy.http.enabled = true
    drafts.proxy.http.text = "7890"
    compare(display, drafts)
    drafts.kernel.draft.keepAliveIdle = 600
    drafts.kernel.force = "*.example.org\n*.example.org"
    drafts.capture.text = "localhost, example.org"
    drafts.capture.tun.included = "10.0.0.0/8"
    drafts.capture.system.draft.automatic = true
    drafts.proxy.http.text = "18345"
    compare(display, drafts)
    try drafts.save(.core)
    compare(display, drafts)
    try drafts.saveAll()
    compare(display, drafts)
    store.update { $0.appearance.bits.toggle() }
    compare(display, drafts)
    drafts.capture.tun.draft.ipv6 = .disabled
    drafts.discard()
    compare(display, drafts)
}

@Test @MainActor func cachedSearchNotifiesViewsAndUpdatesIdenticalQuery() {
    let drafts = makeDrafts(SettingsStore())
    let display = SettingsPresentation(drafts: drafts)
    #expect(display.results("错误").isEmpty)
    let notified = Mutex(false)
    withObservationTracking {
        _ = display.results("错误")
    } onChange: {
        notified.withLock { $0 = true }
    }
    drafts.kernel.draft.geo.geoIP = "bad"
    #expect(notified.withLock { $0 })
    #expect(display.results("错误").map(\.id) == [.geoIP])
    let saved = display.snapshot(.saved)
    let core = display.snapshot(.page(.core))
    for text in ["连接", "保活", "未保存", "警告", "错误", "错误"] {
        _ = display.results(text)
        _ = display.problems(.core)
        _ = display.rows(for: .core)
    }
    #expect(display.snapshot(.saved) === saved && display.snapshot(.page(.core)) === core)
    drafts.kernel.draft.geo.geoIP = ""
    #expect(display.results("错误").isEmpty)
    #expect(display.results("18273").isEmpty)
    drafts.proxy.mixed.text = "18273"
    #expect(display.results("18273").first?.id == .mixed)
    #expect(display.results("en0").isEmpty)
    drafts.kernel.refresh()
    #expect(display.results("en0").first?.id == .interface)
    display.clearQuery()
    drafts.discard()
    #expect(display.results("未保存").isEmpty)
}

@Test @MainActor func combinedHintsAndReportStalenessStaySeparate() {
    let store = SettingsStore()
    store.update { $0.kernel.ipv6 = false }
    let drafts = makeDrafts(store)
    let display = SettingsPresentation(drafts: drafts)
    let report = SettingsReport(input: drafts.diagnosticInput(.saved), ports: nil, engine: "Mock")
    drafts.capture.tun.draft.ipv6 = .enabled
    #expect(!display.resolvedTogether(.ipv6))
    drafts.kernel.draft.ipv6 = true
    #expect(display.resolvedTogether(.ipv6))
    #expect(display.problems(.capture).contains { $0.id == .ipv6 })
    #expect(display.staleReason(for: report, scope: .saved) == nil)
    #expect(display.staleReason(for: report, scope: .combined) != nil)
    let combined = SettingsReport(input: drafts.diagnosticInput(.combined), ports: nil, engine: "Mock")
    #expect(display.staleReason(for: combined, scope: .combined) == nil)
    drafts.kernel.draft.ipv6 = false
    #expect(!display.resolvedTogether(.ipv6))
    #expect(display.staleReason(for: combined, scope: .combined) != nil)
    store.update { $0.general.silentLaunch.toggle() }
    #expect(display.staleReason(for: report, scope: .saved) != nil)
}

private final class PresentationPorts: PortAvailabilityChecking {
    let result = Mutex(PortAvailability.available)
    let calls = Mutex(0)
    func checkTCP(port: Int, allowLan: Bool) -> PortAvailability {
        calls.withLock { $0 += 1 }
        return result.withLock { $0 }
    }
}

@Test @MainActor func portResultsUpdateSearchWithoutReparsing() async {
    let checker = PresentationPorts()
    let store = SettingsStore(checker: checker)
    let display = SettingsPresentation(drafts: makeDrafts(store))
    let plan = ListenerPorts(store.settings.proxy)
    let input = display.snapshot(.saved)
    let report = SettingsReport(input: input.input, ports: await store.inspectPorts(plan), engine: "Mock")
    #expect(display.results("错误").isEmpty)
    checker.result.withLock { $0 = .occupied }
    await store.inspectPorts(plan)
    #expect(display.results("错误").contains { $0.id == .mixed })
    #expect(display.snapshot(.saved) === input)
    #expect(display.staleReason(for: report, scope: .saved) == "端口状态已变化，请重新检查。")
    checker.result.withLock { $0 = .available }
    await store.inspectPorts(plan)
    #expect(display.results("错误").isEmpty)
    #expect(display.staleReason(for: report, scope: .saved) == nil)
    #expect(checker.calls.withLock { $0 } == 3)
}

@Test @MainActor func displayTracksEnvironmentAndPowerWithoutStartingOperations() {
    let store = SettingsStore()
    store.update {
        $0.kernel.interfaceName = "en0"
        $0.systemProxy.automatic = false
        $0.systemProxy.serviceIDs = ["wifi"]
    }
    let drafts = makeDrafts(store)
    let display = SettingsPresentation(drafts: drafts)
    #expect(display.results("警告").contains { $0.id == .services })
    #expect(display.results("警告").contains { $0.id == .interface })
    drafts.kernel.refresh()
    drafts.capture.system.refresh()
    #expect(display.results("警告").isEmpty)
    let power = PowerSession(started: .now) {}
    store.attach(power)
    drafts.proxy.mixed.enabled = false
    drafts.proxy.socks.enabled = true
    #expect(display.failure(for: .proxy)?.field == .ports)
    #expect(display.problems(.proxy).contains { $0.id == .listeners && $0.level == .error })
    power.stop()
    #expect(display.failure(for: .proxy) == nil)
    #expect(display.problems(.proxy).contains { $0.id == .listeners && $0.level == .warning })
    compare(display, drafts)
}
