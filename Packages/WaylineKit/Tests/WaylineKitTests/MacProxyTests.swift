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
    #expect(MacProxyBackend.matches(state, plan: plan))
    #expect(!MacProxyBackend.matches(["__SCOPED__": ["en0": state]], plan: plan))
    for key in state.keys {
        var incomplete = state
        incomplete[key] = nil
        #expect(!MacProxyBackend.matches(incomplete, plan: plan))
    }
    let overrides: [String: Any] = [
        "ProxyAutoConfigEnable": 1, "ProxyAutoDiscoveryEnable": 1,
        "SOCKSPort": 8100, "HTTPSProxy": "192.0.2.1", "HTTPEnable": 0
    ]
    for (key, value) in overrides {
        var conflict = state
        conflict[key] = value
        #expect(!MacProxyBackend.matches(conflict, plan: plan))
    }
}

@Test func macProxyRestorationDetectsEvenOneRemainingEndpoint() {
    let plan = ProxyPlan(http: 8100, https: 8100, socks: nil, services: nil, exceptions: [], simple: false)
    var state: [String: Any] = ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 8100]
    #expect(MacProxyBackend.referencesEndpoint(state, plan: plan))
    state["HTTPSEnable"] = 0
    #expect(!MacProxyBackend.referencesEndpoint(state, plan: plan))
    state["HTTPSEnable"] = 1
    state["HTTPSPort"] = 8101
    #expect(!MacProxyBackend.referencesEndpoint(state, plan: plan))
}

@Test func macProxyRejectsAnAlreadyPublishedProxy() {
    for key in ["HTTP", "HTTPS", "SOCKS", "FTP", "ProxyAutoConfig", "ProxyAutoDiscovery"] {
        #expect(MacProxyBackend.hasConflict([key + "Enable": 1]))
        #expect(!MacProxyBackend.hasConflict([key + "Enable": 0]))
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
