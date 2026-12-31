import Foundation
import SystemConfiguration
import Testing
import os
@testable import WaylineProxyService

@Test func macProxyPhysicalServicesOnly() {
    #expect(MacProxyBackend.physical(kSCNetworkInterfaceTypeIEEE80211, bsd: "en0"))
    #expect(MacProxyBackend.physical(kSCNetworkInterfaceTypeEthernet, bsd: "en9"))
    #expect(!MacProxyBackend.physical(kSCNetworkInterfaceTypeEthernet, bsd: "bridge0"))
    #expect(!MacProxyBackend.physical("VPN" as CFString, bsd: "en9"))
}

@Test func macProxySelectionTracksCurrentLocationAndPrimaryService() {
    let available: Set<String> = ["wifi", "ethernet"]
    let select = MacProxyBackend.selection
    #expect(select(available, ["wifi"], nil) == ["wifi"])
    #expect(select(available, ["ethernet", "wifi"], nil) == ["ethernet"])
    #expect(select(available, ["vpn", "wifi"], nil) == ["wifi"])
    #expect(select(available, ["vpn"], nil).isEmpty)
    #expect(select(available, [], ["wifi"]).isEmpty)
    #expect(select(available, ["ethernet"], ["wifi"]).isEmpty)
    #expect(select(available, ["wifi"], ["ethernet", "deleted", "wifi"]) == ["ethernet", "wifi"])
    #expect(select(["new"], ["new"], ["wifi"]).isEmpty)
}

@Test func macProxyRequiresGlobalPublishedEndpointsAndBypass() {
    let plan = ProxyPlan(http: 8100, https: 8100, socks: 8101, services: nil,
                         exceptions: ["local", "*.example"], simple: true)
    var state: [String: Any] = ["ExcludeSimpleHostnames": 1, "ExceptionsList": ["*.example", "local"]]
    for key in ["HTTP", "HTTPS", "SOCKS"] {
        state[key + "Enable"] = 1
        state[key + "Proxy"] = "127.0.0.1"
        state[key + "Port"] = key == "SOCKS" ? 8101 : 8100
    }
    #expect(plan.matches(state))
    #expect(!plan.matches(["__SCOPED__": ["en0": state]]))
    for key in state.keys {
        var incomplete = state
        incomplete[key] = nil
        #expect(!plan.matches(incomplete))
    }
    let overrides: [String: Any] = [
        "ProxyAutoConfigEnable": 1, "ProxyAutoDiscoveryEnable": 1,
        "SOCKSPort": 8100, "HTTPSProxy": "192.0.2.1", "HTTPEnable": 0
    ]
    for (key, value) in overrides {
        var conflict = state
        conflict[key] = value
        #expect(!plan.matches(conflict))
    }
}

@Test func macProxyRestorationDetectsEvenOneRemainingEndpoint() {
    let plan = ProxyPlan(http: 8100, https: 8100, socks: nil, services: nil, exceptions: [], simple: false)
    var state: [String: Any] = ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 8100]
    #expect(plan.referencesEndpoint(in: state))
    state["HTTPSEnable"] = 0
    #expect(!plan.referencesEndpoint(in: state))
    state["HTTPSEnable"] = 1
    state["HTTPSPort"] = 8101
    #expect(!plan.referencesEndpoint(in: state))
}

@Test func macProxyRejectsAnAlreadyPublishedProxy() {
    for key in ["HTTP", "HTTPS", "SOCKS", "FTP", "ProxyAutoConfig", "ProxyAutoDiscovery"] {
        #expect(ProxySnapshot.hasConflict([key + "Enable": 1]))
        #expect(!ProxySnapshot.hasConflict([key + "Enable": 0]))
    }
}

@Test func dnsChangesAreDeliveredBeforeProxyDebounce() {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let notify: @Sendable () -> Void = { calls.withLock { $0 += 1 } }
    var window = MacProxyObserver.ChangeWindow()
    let start = DispatchTime.now()
    let proxy = "State:/Network/Global/Proxies"
    _ = window.signal(at: start, keys: [proxy], dnsChanged: notify)
    #expect(calls.withLock { $0 } == 0)
    for (index, source) in ["State", "Setup"].enumerated() {
        let now = start + .milliseconds(100 * (index + 1))
        let scheduled = window.signal(at: now, keys: [proxy, source + ":/Network/Service/vpn/DNS"], dnsChanged: notify)
        #expect(calls.withLock { $0 } == index + 1)
        #expect(scheduled == now + .milliseconds(750))
    }
}

@Test func macProxyCoalescesBurstsWithoutStarvingVerification() {
    var window = MacProxyObserver.ChangeWindow()
    let start = DispatchTime.now()
    let first = window.signal(at: start)
    let second = window.signal(at: start + .milliseconds(400))
    #expect(first == start + .milliseconds(750))
    #expect(second == start + .milliseconds(1150))
    for offset in 2...12 {
        let event = start + .milliseconds(offset * 400)
        let deadline = window.signal(at: event)
        #expect(deadline <= start + .seconds(5))
    }
    let last = window.signal(at: start + .milliseconds(4900))
    #expect(last == start + .seconds(5))
}

@Test func proxyPublicationRechecksStateAndBoundsMissingNotifications() {
    var reads = 0
    func published(after count: Int) -> Bool {
        reads = 0
        return ProxyPublication.wait {
            reads += 1
            return reads == count
        }
    }
    #expect(published(after: 1))
    #expect(reads == 1)
    // Publication can precede notification registration or arrive without a callback.
    #expect(published(after: 2))
    #expect(published(after: 3))
    #expect(!ProxyPublication.wait { false })
}

@Test(arguments: [true, false])
func recoveryRechecksPrimaryUnderLock(_ manual: Bool) throws {
    let first = UUID().uuidString, second = UUID().uuidString
    let available: Set<String> = [first, second]
    var plan = ProxyPlan(http: 1234, https: nil, socks: nil, services: manual ? [first, second] : nil,
                         exceptions: [], simple: false, reapply: false)
    let legacy = try JSONEncoder().encode(plan)
    #expect(try JSONDecoder().decode(ProxyPlan.self, from: legacy).requiredPrimary == nil)
    plan.requiredPrimary = first
    let wire = try JSONDecoder().decode(ProxyPlan.self, from: JSONEncoder().encode(plan))
    #expect(try MacProxyBackend.targets(available: available, primary: [first], plan: wire) == (manual ? available.sorted() : [first]))
    for primary in [[], [second], [second, first]] {
        #expect(throws: ProxyTransactionError.targetsChanged) {
            try MacProxyBackend.targets(available: available, primary: primary, plan: wire)
        }
    }
}
