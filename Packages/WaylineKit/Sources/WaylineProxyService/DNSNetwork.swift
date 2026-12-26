import Foundation
import SystemConfiguration
import WaylineNetworkValues

public enum MacDNS {
    public static let key = "State:/Network/Service/WaylineDNS/DNS"
    public static func current() throws -> DNSNetwork {
        snapshot(try records())
    }

    private static func records() throws -> [String:[String:Any]] {
        guard let store = SCDynamicStoreCreate(nil, "Wayline DNS" as CFString, nil, nil),
              let data = SCDynamicStoreCopyMultiple(store, nil, [
                "State:/Network/(Global|Service/[^/]+)/(IPv4|IPv6|DNS)$",
                "Setup:/Network/Service/[^/]+/DNS$"
              ] as CFArray) as? [String:[String:Any]] else { throw DNSIssue(String(localized: "无法读取系统 DNS 状态。", table: "DNS")) }
        return data
    }

    // A valid native registration with a changed upstream can be remounted.
    // A missing or externally modified registration must not trigger a retry.
    public struct UpstreamChanged: Error {}

    public static func hasTUNUplink() throws -> Bool {
        let primary = try records()["State:/Network/Global/IPv4"]
        guard let device = primary?["PrimaryInterface"] as? String else { return false }
        return !device.isEmpty && !tunnel(device)
    }

    public static func verifyTUN(_ baseline: DNSNetwork, registration: String?, ipv6: Bool) throws -> String? {
        try tunRegistration(in: records(), baseline: baseline, registration: registration, ipv6: ipv6)
    }

    // sing-tun publishes a random service key synchronously during mount.
    // Pin the single addition to the pre-mount snapshot for subsequent heartbeats.
    static func tunRegistration(in data: [String:[String:Any]], baseline: DNSNetwork,
                                registration: String?, ipv6: Bool) throws -> String? {
        guard !baseline.conflict else { return nil }
        let servers = ipv6 ? ["198.18.0.2", "fdfe:dcba:9876::2"] : ["198.18.0.2"]
        let candidates = data.filter { key, dns in
            key.wholeMatch(of: /State:\/Network\/Service\/sing-tun-[0-9a-f]{32}\/DNS/) != nil &&
            dns.count == 3 &&
            dns["ServerAddresses"] as? [String] == servers &&
            dns["SupplementalMatchDomains"] as? [String] == [""] &&
            dns["SupplementalMatchOrders"] as? [Int] == [1]
        }
        guard candidates.count == 1, let key = candidates.keys.first,
              registration == nil || registration == key else { return nil }
        var remaining = data
        remaining.removeValue(forKey: key)
        var current = snapshot(remaining)
        current.tunnels = baseline.tunnels
        guard !current.conflict else { return nil }
        guard current == baseline else { throw UpstreamChanged() }
        return key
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
        var primaryZones = Set<String>(), otherZones = Set<String>()
        for key in data.keys.sorted() where key.hasSuffix("/DNS") && key.contains("/Service/") && key != self.key {
            let path = String(key.dropLast(4)).replacingOccurrences(of: "Setup:", with: "State:")
            let v4 = data[path + "/IPv4"], v6 = data[path + "/IPv6"]
            if key.hasPrefix("Setup:") && v4 == nil && v6 == nil { continue }
            let dns = data[key] ?? [:]
            let device = (dns["InterfaceName"] ?? v4?["InterfaceName"] ?? v6?["InterfaceName"]) as? String ?? ""
            let ips = (dns["ServerAddresses"] as? [String] ?? []).filter(DNSName.ip)
            let match = dns["SupplementalMatchDomains"] as? [String] ?? []
            let searches = dns["SearchDomains"] as? [String] ?? []
            let domain = (dns["DomainName"] as? String).map { [$0] } ?? []
            let suffixes = Set((match + searches + domain).map(DNSName.clean).filter(DNSName.domain))
            if !ips.isEmpty || !suffixes.isEmpty {
                state.resolverBindings[key] = [device] + suffixes.sorted() + ips
            }
            let special = tunnel(device) || !match.isEmpty || (v4 == nil && v6 == nil)
            if special && (!ips.isEmpty || !match.isEmpty) {
                if match.contains("") || (match.isEmpty && (searches + domain).isEmpty) ||
                    (tunnel(device) && match.isEmpty) { state.conflict = true }
            }
            // Prefer active DNS over saved preferences. Only an unambiguous
            // primary-service zone may override a protected parent under TUN.
            let effective = key.hasPrefix("State:") || data[path + "/DNS"] == nil
            let supported = (dns["ServerPort"] as? Int ?? 53) == 53
            let ordinary = path == prefix + primary && !special && supported
            if ordinary && effective {
                state.lan = ips
                if !ips.isEmpty && !device.isEmpty && device == state.service {
                    primaryZones.formUnion(suffixes)
                }
            } else if !ordinary {
                otherZones.formUnion(suffixes)
            }
            // A saved-only suffix stays private without using a stale server.
            let targets = supported && (!ordinary || effective) ? ips : []
            for label in suffixes {
                if let old = state.zones[label], old != targets { state.zones[label] = [] }
                else { state.zones[label] = targets }
                if special { state.protected.append(label) }
            }
        }
        state.protected = Array(Set(state.protected)).sorted()
        state.lanZones = primaryZones.subtracting(otherZones).sorted()
        for label in state.lanZones { state.zones[label] = state.lan }
        return state
    }
    private static func tunnel(_ device: String) -> Bool {
        ["utun","tun","tap","ppp","ipsec"].contains { device.hasPrefix($0) }
    }
}
