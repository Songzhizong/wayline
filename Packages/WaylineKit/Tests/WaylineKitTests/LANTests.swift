import Foundation
import Testing
import WaylineDomain
import WaylineApplication
import WaylineMock

private actor LANFixture: LANAddressProviding {
    private var items = [LANAddress]()
    private var failed = false
    private(set) var reads = 0
    private let events = AsyncStream<Void>.makeStream()

    func publish(_ values: [LANAddress], failed: Bool = false) {
        items = values
        self.failed = failed
        events.continuation.yield()
    }

    func addresses() async throws -> [LANAddress] {
        reads += 1
        if failed { throw CocoaError(.fileReadUnknown) }
        return items
    }

    nonisolated func changes() -> AsyncStream<Void> { events.stream }
}

@Test func validLANIPv4() {
    for invalid in ["", "127.0.0.1", "127.12.0.2", "169.254.1.2", "0.0.0.0", "224.0.0.1",
                    "255.255.255.255", "::1", "fe80::2", "10..0.0.1", "192.168.1.999", "10.0.0.1:7890"] {
        #expect(LANAddress(interface: "en0", name: "Wi-Fi", kind: .wifi, ip: invalid) == nil)
    }
    #expect(LANAddress(interface: "en3", name: "Office", kind: .ethernet, ip: "192.0.2.7") != nil)
}

@Test func sharedAddressesFollowListenerSelection() async throws {
    let samples = try await MockLANAddresses(.single).addresses()
    let network = try #require(samples.first)
    var proxy = ProxySettings()
    #expect(proxy.lanAddress(for: .http, on: network) == nil)
    proxy.allowLan = true
    proxy.credentialID = UUID()
    #expect(proxy.lanAddress(for: .http, on: network) == "192.168.1.100:7890")
    #expect(proxy.lanAddress(for: .socks, on: network) == "192.168.1.100:7890")
    proxy.httpPort.enabled = true
    #expect(proxy.lanAddress(for: .http, on: network) == "192.168.1.100:7891")
    #expect(proxy.httpAddress == "127.0.0.1:7891")
    let report = await PortInspector(MockPortChecker([7891: .occupied])).inspect(ListenerPorts(proxy))
    let web = try #require(proxy.listener(for: .http))
    let socks = try #require(proxy.listener(for: .socks))
    #expect(report.results[web.kind] == .occupied && report.results[socks.kind] == .available)
    proxy.mixedPort.enabled = false
    proxy.httpPort.enabled = false
    proxy.socksPort.enabled = true
    #expect(proxy.lanAddress(for: .http, on: network) == nil)
    #expect(proxy.lanAddress(for: .socks, on: network) == "192.168.1.100:7892")
    #expect(proxy.terminalCommand == "export all_proxy=socks5h://127.0.0.1:7892")
}

@Test @MainActor func manualNetworkSelectionAndFallback() async throws {
    let provider = LANFixture()
    let networks = LANNetworks(provider: provider)
    let items = try await MockLANAddresses().addresses()
    let wifi = items[0], wired = items[1]
    await provider.publish([wired, wifi, wired])
    await networks.refresh()
    #expect(networks.addresses == [wifi, wired] && networks.selected == wifi)
    networks.select(wired)
    await networks.refresh()
    #expect(networks.selected == wired && networks.change == nil)
    let renewed = try #require(LANAddress(interface: wired.interface, name: wired.name,
                                          kind: wired.kind, ip: "192.168.2.9"))
    await provider.publish([wifi, renewed])
    await networks.refresh()
    #expect(networks.selected == renewed && networks.change == .address)
    await provider.publish([wifi])
    await networks.refresh()
    #expect(networks.selected == wifi && networks.change == .network)
    await provider.publish([])
    await networks.refresh()
    #expect(networks.selected == nil && networks.status == .ready)
}

@Test @MainActor func networkReadFailuresClearOldAddresses() async throws {
    let provider = LANFixture()
    let networks = LANNetworks(provider: provider)
    let samples = try await MockLANAddresses().addresses()
    await provider.publish(samples)
    await networks.refresh()
    networks.select(samples[1])
    await provider.publish([], failed: true)
    await networks.refresh()
    #expect(networks.status == .failed && networks.selected == nil && networks.addresses.isEmpty)
    await provider.publish(samples)
    await networks.refresh()
    #expect(networks.status == .ready && networks.selected == samples[1])
}

@Test @MainActor func changesRefreshOnlyWhileObserving() async throws {
    let provider = LANFixture()
    let networks = LANNetworks(provider: provider)
    let samples = try await MockLANAddresses().addresses()
    let task = Task { await networks.observe() }
    for _ in 0..<100 where networks.status == .loading { try await Task.sleep(for: .milliseconds(2)) }
    await provider.publish(samples)
    for _ in 0..<100 where networks.selected == nil { try await Task.sleep(for: .milliseconds(2)) }
    #expect(networks.selected == samples[0])
    task.cancel()
    await task.value
    let reads = await provider.reads
    await provider.publish([])
    #expect(await provider.reads == reads)
}

@Test @MainActor func sharingDraftAndLoginState() throws {
    let store = SettingsStore()
    let editor = ProxyEditor(store: store)
    editor.keepLocal = false
    #expect(!editor.sharingChanged)
    editor.allowLan = true
    #expect(editor.sharingChanged && !editor.loginChanged)
    editor.save()
    #expect(!editor.sharingChanged)
    editor.newLogin = try ProxyLogin(username: UUID().uuidString, password: UUID().uuidString)
    #expect(editor.loginChanged && editor.hasLogin && editor.sharingChanged)
    editor.save()
    #expect(!editor.loginChanged && editor.hasLogin)
    editor.credentialID = nil
    #expect(editor.loginChanged && !editor.hasLogin)
    editor.load(store.settings.proxy)
    editor.mixed.text = "0"
    #expect(editor.sharingChanged && editor.listeners == nil)
}
