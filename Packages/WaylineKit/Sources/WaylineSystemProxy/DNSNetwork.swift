import Foundation
import SystemConfiguration
import WaylineDomain

public enum MacDNS {
    public static let key = "State:/Network/Service/WaylineDNS/DNS"
    public static func current() throws -> DNSNetwork {
        guard let store = SCDynamicStoreCreate(nil, "Wayline DNS" as CFString, nil, nil),
              let data = SCDynamicStoreCopyMultiple(store, nil, [
                "State:/Network/(Global|Service/[^/]+)/(IPv4|IPv6|DNS)$",
                "Setup:/Network/Service/[^/]+/DNS$"
              ] as CFArray) as? [String:[String:Any]] else { throw DNSIssue(String(localized: "无法读取系统 DNS 状态。", table: "DNS")) }
        return snapshot(data)
    }

    // Native scoped resolvers remain owned by their network service. Never pool
    // nameservers across interfaces, even when they share the same suffix.
    public static func snapshot(_ data: [String:[String:Any]]) -> DNSNetwork {
        var state = DNSNetwork()
        let global = data["State:/Network/Global/IPv4"] ?? data["State:/Network/Global/IPv6"] ?? [:]
        let primary = global["PrimaryService"] as? String ?? ""
        state.service = global["PrimaryInterface"] as? String ?? ""
        let prefix = "State:/Network/Service/"
        for (key, value) in data where key.hasPrefix(prefix) && !key.hasSuffix("/DNS") {
            if let device = value["InterfaceName"] as? String, tunnel(device) {
                state.tunnels.append(device)
            }
        }
        state.tunnels = Array(Set(state.tunnels)).sorted()
        for key in data.keys.sorted() where key.hasSuffix("/DNS") && key.contains("/Service/") && key != self.key {
            let path = String(key.dropLast(4)).replacingOccurrences(of: "Setup:", with: "State:")
            let v4 = data[path + "/IPv4"], v6 = data[path + "/IPv6"]
            if key.hasPrefix("Setup:") && v4 == nil && v6 == nil { continue }
            let dns = data[key] ?? [:]
            let device = (dns["InterfaceName"] ?? v4?["InterfaceName"] ?? v6?["InterfaceName"]) as? String ?? ""
            let ips = (dns["ServerAddresses"] as? [String] ?? []).filter(DNSSettings.ip)
            let match = dns["SupplementalMatchDomains"] as? [String] ?? []
            let searches = dns["SearchDomains"] as? [String] ?? []
            let domain = (dns["DomainName"] as? String).map { [$0] } ?? []
            let special = tunnel(device) || !match.isEmpty || (v4 == nil && v6 == nil)
            if special && (!ips.isEmpty || !match.isEmpty) {
                if match.contains("") || (match.isEmpty && (searches + domain).isEmpty) ||
                    (tunnel(device) && match.isEmpty) { state.conflict = true }
            }
            if path == prefix + primary && !special && !ips.isEmpty && state.lan.isEmpty { state.lan = ips }
            for label in (match + searches + domain).map(DNSSettings.clean) where DNSSettings.domain(label) {
                let unsupported = (dns["ServerPort"] as? Int ?? 53) != 53
                let targets = unsupported ? [] : ips
                if let old = state.zones[label], old != targets { state.zones[label] = [] }
                else { state.zones[label] = targets }
                if special { state.protected.append(label) }
            }
        }
        state.protected = Array(Set(state.protected)).sorted()
        return state
    }
    private static func tunnel(_ device: String) -> Bool {
        ["utun","tun","tap","ppp","ipsec"].contains { device.hasPrefix($0) }
    }
}


import os

extension MacDNS {
    // A successful helper reply doesn't prove configd selected the resolver.
    // Verify via the same API as native clients, with a bounded lease wait.
    public static func verify(_ name: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<Bool,Never>?>(initialState: continuation)
            let finish: @Sendable (Bool) -> Void = { result in
                pending.withLock { slot in
                    slot?.resume(returning: result)
                    slot = nil
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { finish(false) }
            DispatchQueue.global().async {
                var hints = addrinfo(), result: UnsafeMutablePointer<addrinfo>?
                hints.ai_family = AF_INET
                guard getaddrinfo(name + ".", nil, &hints, &result) == 0, let result else { finish(false); return }
                defer { freeaddrinfo(result) }
                let address = result.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_addr.s_addr
                }
                finish(address == inet_addr("192.0.2.117"))
            }
        }
    }
}
