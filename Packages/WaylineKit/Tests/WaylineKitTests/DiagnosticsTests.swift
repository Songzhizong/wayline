import Foundation
import Testing
import WaylineApplication
import WaylineDomain
import WaylineMock
import WaylinePersistence

@MainActor private func editors(_ store: SettingsStore) -> SettingsDrafts {
    let drafts = SettingsDrafts(store: store, services: { [.init(id: "wifi", name: "Wi-Fi")] },
                                interfaces: { ["en0"] })
    drafts.capture.system.refresh()
    drafts.kernel.refresh()
    return drafts
}

private extension DiagnosticInput {
    func level(_ rule: SettingsDiagnostic.Rule) -> SettingsDiagnostic.Level? {
        evaluate().first { $0.id == rule }?.level
    }
}

@Test @MainActor func ipv6ScopeMatrix() {
    for kernel in [true, false] {
        for mode in [TUNSettings.IPv6.inherit, .enabled, .disabled] {
            let store = SettingsStore()
            store.update {
                $0.kernel.ipv6 = kernel
                $0.tun.ipv6 = mode
                $0.tun.routeAddress = ["2001:db8::/32"]
            }
            let input = editors(store).diagnosticInput(.saved)
            #expect(input.level(.ipv6) == (!kernel && mode == .enabled ? .warning : .passed))
            let off = mode == .disabled || (!kernel && mode == .inherit)
            #expect(input.ipv6Enabled != off)
            #expect((input.level(.ranges) == .info) == off)
            let rows = input.evaluate()
            #expect(Set(rows.map(\.id)).count == rows.count)
        }
    }
}

@Test @MainActor func crossPageDraftScopes() throws {
    let store = SettingsStore()
    store.update { $0.kernel.ipv6 = false }
    let drafts = editors(store)
    drafts.capture.tun.draft.ipv6 = .enabled
    drafts.kernel.draft.ipv6 = true
    #expect(drafts.diagnosticInput(.saved).level(.ipv6) == .passed)
    #expect(drafts.diagnosticInput(.page(.capture)).level(.ipv6) == .warning)
    #expect(drafts.diagnosticInput(.combined).level(.ipv6) == .passed)
    drafts.capture.save()
    #expect(store.settings.tun.ipv6 == .enabled && !store.settings.kernel.ipv6)
    #expect(drafts.diagnosticInput(.saved).level(.ipv6) == .warning)
    #expect(drafts.kernel.changed)
    try drafts.saveAll()
    #expect(drafts.diagnosticInput(.saved).level(.ipv6) == .passed)
}

@Test @MainActor func runningSystemCanSwitchPortsInOneCommit() throws {
    let store = SettingsStore()
    let power = PowerSession(started: .now) {}
    store.attach(power)
    store.update {
        $0.proxy.mixedPort.enabled = false
        $0.proxy.httpPort.enabled = true
        $0.systemProxy.socks = false
    }
    let drafts = editors(store)
    drafts.proxy.http.enabled = false
    drafts.proxy.socks.enabled = true
    drafts.capture.system.draft.http = false
    drafts.capture.system.draft.https = false
    drafts.capture.system.draft.socks = true
    #expect(drafts.failure(for: .proxy)?.field == .ports)
    #expect(drafts.failure(for: .capture)?.field == .system)
    #expect(drafts.diagnosticInput(.page(.proxy)).level(.listeners) == .error)
    #expect(drafts.diagnosticInput(.page(.capture)).level(.listeners) == .error)
    #expect(drafts.diagnosticInput(.combined).level(.listeners) == .passed)
    drafts.proxy.save()
    #expect(store.settings.proxy.httpPort.enabled)
    try drafts.saveAll()
    #expect(power.capturing && store.settings.systemProxy.socks && store.settings.proxy.socksPort.enabled)
    #expect(drafts.changed.isEmpty)
}

@Test @MainActor func invalidDraftDoesNotMaskIndependentChecks() {
    let drafts = editors(SettingsStore())
    drafts.kernel.draft.interfaceName = "gone"
    drafts.kernel.draft.speedTest.url = "invalid"
    drafts.proxy.mixed.text = "0"
    drafts.capture.tun.mtu = "x"
    drafts.capture.text = "invalid list"
    let input = drafts.diagnosticInput(.combined)
    #expect(input.level(.ports) == .error && input.listeners == nil)
    #expect(input.level(.binding) == .info && input.level(.listeners) == .info)
    #expect(input.level(.tun) == .error && input.level(.ranges) == .info)
    #expect(input.level(.bypass) == .error && input.level(.kernel) == .error)
    #expect(input.level(.interface) == .warning)
    #expect(input.evaluate().first { $0.id == .kernel }?.targets == [.testing])
}

@Test @MainActor func missingAndUnreadableServicesAreDistinct() {
    let store = SettingsStore()
    store.update {
        $0.systemProxy.automatic = false
        $0.systemProxy.serviceIDs = ["wifi", "gone"]
        $0.kernel.interfaceName = "en0"
    }
    let drafts = editors(store)
    #expect(drafts.diagnosticInput(.saved).level(.services) == .warning)
    #expect(drafts.diagnosticInput(.saved).level(.interface) == .passed)
    drafts.capture.system.draft.serviceIDs = ["gone"]
    #expect(drafts.diagnosticInput(.combined).level(.services) == .error)
    let failed = SettingsDrafts(store: store, services: { throw CocoaError(.fileReadUnknown) },
                                interfaces: { throw CocoaError(.fileReadUnknown) })
    failed.capture.system.refresh()
    failed.kernel.refresh()
    #expect(failed.capture.system.missing.isEmpty)
    #expect(failed.diagnosticInput(.saved).serviceIDs == nil)
    #expect(failed.diagnosticInput(.saved).interfaces == nil)
    #expect(failed.diagnosticInput(.saved).level(.services) == .warning)
    #expect(store.settings.systemProxy.serviceIDs.count == 2)
}

@Test @MainActor func routingAndInterfaceRelationships() {
    let drafts = editors(SettingsStore())
    drafts.capture.tun.draft.autoRoute = false
    #expect(drafts.diagnosticInput(.combined).level(.routes) == nil)
    drafts.capture.tun.draft.strictRoute = true
    #expect(drafts.diagnosticInput(.combined).level(.routes) == .info)
    drafts.kernel.draft.interfaceName = "en0"
    #expect(drafts.diagnosticInput(.combined).level(.detection) == .info)
    drafts.capture.tun.draft.autoDetectInterface = false
    #expect(drafts.diagnosticInput(.combined).level(.detection) == .info)
    drafts.kernel.draft.interfaceName = ""
    #expect(drafts.diagnosticInput(.combined).level(.detection) == .info)
}

@Test @MainActor func startupAndLANChecksRespectIndependentSettings() {
    let store = SettingsStore()
    store.update {
        $0.proxy.keepRunningWhenDisabled = false
        $0.general.proxyStartup = .localOnly
        $0.proxy.allowLan = true
    }
    let drafts = editors(store)
    #expect(drafts.diagnosticInput(.saved).level(.startup) == .passed)
    #expect(drafts.diagnosticInput(.saved).level(.authentication) == .warning)
    drafts.proxy.allowLan = false
    drafts.proxy.mixed.enabled = false
    #expect(drafts.diagnosticInput(.combined).level(.startup) == .warning)
    store.update { $0.general.proxyStartup = .automatic }
    #expect(drafts.diagnosticInput(.combined).evaluate().contains { $0.id == .listeners && $0.targets.contains(.startup) })
    store.selectCapture(.tun)
    #expect(!drafts.diagnosticInput(.combined).evaluate().contains { $0.targets.contains(.startup) })
}

@Test @MainActor func reportRedactsSensitiveDetailsAndUsesMatchingProbe() async throws {
    let drafts = editors(SettingsStore())
    let secret = UUID().uuidString
    drafts.kernel.draft.interfaceName = secret
    drafts.kernel.draft.speedTest.url = "https://example.org/?q=" + secret
    drafts.capture.text = secret + ".example.org"
    drafts.capture.tun.included = secret
    drafts.proxy.newLogin = try ProxyLogin(username: secret, password: secret)
    let input = drafts.diagnosticInput(.combined)
    let inspector = PortInspector(MockPortChecker([7890: .occupied]))
    let report = SettingsReport(input: input, ports: await inspector.inspect(ListenerPorts(input.settings.proxy)), engine: "已停止")
    #expect(report.rows.contains { $0.id == .binding && $0.level == .error })
    #expect(!report.redacted.contains(secret) && !report.redacted.contains("example.org"))
    #expect(!report.redacted.contains("7890"))
    drafts.proxy.mixed.text = "9000"
    #expect(input != drafts.diagnosticInput(.combined))
    #expect(!drafts.diagnosticInput(.combined).evaluate(ports: await inspector.inspect(ListenerPorts(input.settings.proxy))).contains { $0.id == .binding })
}

@Test @MainActor func diagnosticSnapshotChangesWhenDraftIsSaved() throws {
    let store = SettingsStore()
    let drafts = editors(store)
    drafts.kernel.draft.ipv6 = false
    let saved = drafts.diagnosticInput(.saved)
    let combined = drafts.diagnosticInput(.combined)
    drafts.capture.tun.draft.ipv6 = .enabled
    #expect(saved == drafts.diagnosticInput(.saved))
    #expect(combined != drafts.diagnosticInput(.combined))
    let before = drafts.diagnosticInput(.combined)
    try drafts.saveAll()
    #expect(before != drafts.diagnosticInput(.combined))
    #expect(saved != drafts.diagnosticInput(.saved))
}

@Test @MainActor func brokenSettingsSkipFallbackChecks() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("broken".utf8).write(to: root.appending(path: "settings.json"))
    let drafts = editors(SettingsStore(repository: SettingsFiles(directory: root)))
    let rows = drafts.diagnosticInput(.saved).evaluate()
    #expect(rows.count == 1 && rows.first?.id == .storage && rows.first?.level == .error)
}

@Test @MainActor func sharedBypassAndRouteExclusion() throws {
    let drafts = editors(SettingsStore())
    let capture = drafts.capture
    let subnet = "10.20.30.0/24"
    capture.tun.draft.autoRoute = true
    capture.tun.excluded = subnet
    // The default LAN preference alone says nothing about a private VPN subnet.
    #expect(drafts.diagnosticInput(.combined).level(.excludedBypass) == nil)
    capture.text = subnet
    #expect(drafts.diagnosticInput(.saved).level(.excludedBypass) == nil)
    let row = try #require(drafts.diagnosticInput(.page(.capture)).evaluate().first { $0.id == .excludedBypass })
    #expect(row.level == .info)
    #expect(row.field(for: .tun) == .excluded)
    #expect(row.field(for: .bypass) == .bypass)
    #expect(!row.detail.contains(subnet))
    #expect(drafts.failure(for: .capture) == nil)
    capture.tun.draft.autoRoute = false
    #expect(drafts.diagnosticInput(.combined).level(.excludedBypass) == nil)
    capture.tun.draft.autoRoute = true
    capture.text += "\ninvalid/"
    #expect(drafts.diagnosticInput(.combined).level(.excludedBypass) == nil)
}

@Test @MainActor func bypassCoverageUsesUnionPerEntry() throws {
    let drafts = editors(SettingsStore())
    let capture = drafts.capture
    capture.tun.draft.autoRoute = true
    capture.tun.draft.ipv6 = .enabled
    capture.text = """
    10.0.0.255, 10.0.0.42/24, 10.0.0.0/23, 10.0.1.0, 10.0.0.255
    2001:0DB8:0000::1, 2001:db8::/63, *.local, printer
    """
    capture.tun.excluded = """
    10.0.0.128/25
    10.0.0.0/26
    10.0.0.0/25
    2001:db8::/64
    """
    func detail() -> String? {
        drafts.diagnosticInput(.combined).evaluate().first { $0.id == .excludedBypass }?.detail
    }
    let mixed = try #require(detail())
    #expect(mixed.contains("3 项被完全覆盖"))
    #expect(mixed.contains("2 项部分重叠"))
    #expect(!mixed.contains("10.0") && !mixed.contains("db8"))
    capture.tun.draft.ipv6 = .disabled
    #expect(detail()?.contains("2 项被完全覆盖，1 项部分重叠") == true)
    capture.tun.excluded = "10.0.0.0/26\n10.0.0.128/25"
    #expect(detail()?.contains("1 项被完全覆盖，2 项部分重叠") == true)
    capture.tun.excluded = "10.0.2.0/24"
    #expect(detail() == nil)
    capture.tun.excluded = "10.0.0.0/24\ninvalid"
    #expect(detail() == nil)
}

@Test @MainActor func bypassCoverageBoundaries() {
    let drafts = editors(SettingsStore())
    let capture = drafts.capture
    capture.tun.draft.autoRoute = true
    capture.tun.draft.ipv6 = .enabled
    func check(_ entries: String, _ excluded: String, _ expected: String?) {
        capture.text = entries
        capture.tun.excluded = excluded
        let row = drafts.diagnosticInput(.combined).evaluate().first { $0.id == .excludedBypass }
        if let expected {
            #expect(row?.level == .info)
            #expect(row?.detail.contains(expected) == true)
        } else {
            #expect(row == nil)
        }
    }
    check("0.0.0.0, 255.255.255.255/32", "0.0.0.0/0", "2 项被完全覆盖")
    check("::/0", "::/1\n8000::/1", "1 项被完全覆盖")
    check("::/0", "::1/128", "1 项部分重叠")
    check("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "::/0\nffff::/16", "1 项被完全覆盖")
    check("10.0.0.0/24", "10.0.0.255/32", "1 项部分重叠")
    check("10.0.0.0/24", "10.0.1.0/24", nil)
    check("10.0.0.0/24", "10.0.0.0/23", "1 项被完全覆盖")
    check("::1, ::ffff:192.0.2.1, localhost, *.local", "0.0.0.0/0", nil)
    check("0.0.0.1, 192.0.2.1", "::/0", nil)
}

@Test @MainActor func coverageDetailsKeepSourcePrefixesLocal() throws {
    let drafts = editors(SettingsStore())
    let capture = drafts.capture
    capture.tun.draft.autoRoute = true
    capture.tun.draft.ipv6 = .enabled
    capture.text = "2001:0DB8::5, 10.9.0.7/24, 10.9.0.0/23, 10.9.0.129, 10.9.1.1, *.local"
    capture.tun.excluded = "10.9.0.128/25\n10.9.0.0/25\n10.9.0.128/26\n2001:db8::/64\n10.9.2.0/24"
    let input = drafts.diagnosticInput(.combined)
    let report = SettingsReport(input: input, ports: nil, engine: "已停止")
    let data = try #require(report.input.bypassCoverageDetails())
    #expect(data.matches.map(\.address) == ["2001:0DB8::5", "10.9.0.7/24", "10.9.0.0/23", "10.9.0.129"])
    #expect(data.matches.map(\.fullyCovered) == [true, true, false, true])
    let both = ["10.9.0.128/25", "10.9.0.0/25", "10.9.0.128/26"]
    #expect(data.matches.map { data.exclusions(for: $0) } ==
            [["2001:db8::/64"], both, both, ["10.9.0.128/25", "10.9.0.128/26"]])
    #expect(report.redacted.contains("3 项被完全覆盖，1 项部分重叠"))
    for fragment in ["10.9.", "2001:", "*.local"] {
        #expect(!report.redacted.contains(fragment))
        #expect(!report.rows.contains { $0.detail.contains(fragment) })
    }
    capture.tun.excluded = "10.9.2.0/24"
    #expect(drafts.diagnosticInput(.combined).bypassCoverageDetails() == nil)
    #expect(report.input.bypassCoverageDetails()?.matches.count == 4)
    capture.tun.excluded = "10.9.0.0/24"
    capture.tun.draft.autoRoute = false
    #expect(drafts.diagnosticInput(.combined).bypassCoverageDetails() == nil)
}

@Test func coverageEditorLocatesWholeTokens() throws {
    let text = "10.0.0.10，10.0.0.1/32； 10.0.0.1\n"
    let range = try #require(BypassCoverage.sourceRange(of: "10.0.0.1", in: text, excluded: false))
    #expect(text[range.lowerBound...] == "10.0.0.1\n")
    let routes = "\n  2001:0DB8:0000::/064  \n"
    let subnet = try #require(BypassCoverage.sourceRange(of: "2001:db8::/64", in: routes, excluded: true))
    #expect(routes[subnet] == "2001:0DB8:0000::/064")
    #expect(BypassCoverage.sourceRange(of: "2001:db8::/6", in: routes, excluded: true) == nil)
}
