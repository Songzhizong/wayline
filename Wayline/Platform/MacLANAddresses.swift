import Foundation
import SystemConfiguration
import WaylineApplication
import WaylineDomain

struct MacLANAddresses: LANAddressProviding {
    // System notifications also cover unrelated service edits. Keep only an in-memory
    // fingerprint of the default paths and proxy settings, never the addresses themselves.
    static func exitPath() -> Int? {
        let patterns = ["State:/Network/Global/(IPv4|IPv6|Proxies)$",
                        "State:/Network/Service/[^/]+/(IPv4|IPv6)$",
                        "State:/Network/Interface/[^/]+/AirPort$"]
        guard let store = SCDynamicStoreCreate(nil, "Wayline Exit" as CFString, nil, nil),
              let state = SCDynamicStoreCopyMultiple(store, nil, patterns as CFArray)
                as? [String: [String: Any]] else { return nil }
        var hash = Hasher()
        for family in ["IPv4", "IPv6"] {
            let route = state["State:/Network/Global/" + family]
            let service = route?["PrimaryService"] as? String ?? ""
            let device = route?["PrimaryInterface"] as? String ?? ""
            hash.combine(service)
            hash.combine(device)
            hash.combine(route?["Router"] as? String)
            hash.combine(state["State:/Network/Service/\(service)/\(family)"]?["Addresses"] as? [String])
            hash.combine(state["State:/Network/Interface/\(device)/AirPort"]?["SSID"] as? Data)
        }
        let proxy = state["State:/Network/Global/Proxies"]
        for key in ["HTTPSEnable", "HTTPSProxy", "HTTPSPort", "SOCKSEnable", "SOCKSProxy", "SOCKSPort",
                    "ProxyAutoConfigEnable", "ProxyAutoConfigURLString", "ProxyAutoDiscoveryEnable"] {
            hash.combine(proxy?[key] as? String)
            hash.combine(proxy?[key] as? Int)
        }
        return hash.finalize()
    }

    func addresses() async throws -> [LANAddress] {
        guard let preferences = SCPreferencesCreate(nil, "Wayline" as CFString, nil),
              let set = SCNetworkSetCopyCurrent(preferences),
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService],
              let store = SCDynamicStoreCreate(nil, "Wayline" as CFString, nil, nil),
              let snapshot = SCDynamicStoreCopyMultiple(store, nil, Self.patterns as CFArray)
                as? [String: [String: Any]] else { throw CocoaError(.fileReadUnknown) }
        let primary = snapshot["State:/Network/Global/IPv4"]?["PrimaryInterface"] as? String
        var addresses = [LANAddress]()
        for service in services where SCNetworkServiceGetEnabled(service) {
            guard let device = SCNetworkServiceGetInterface(service),
                  let type = SCNetworkInterfaceGetInterfaceType(device),
                  let bsd = SCNetworkInterfaceGetBSDName(device) as String?,
                  let serviceID = SCNetworkServiceGetServiceID(service) as String?,
                  let state = snapshot["State:/Network/Service/\(serviceID)/IPv4"],
                  state["InterfaceName"] as? String == bsd,
                  let ips = state["Addresses"] as? [String],
                  snapshot["State:/Network/Interface/\(bsd)/Link"]?["Active"] as? Bool != false
            else { continue }
            let kind: LANAddress.Kind
            if type == kSCNetworkInterfaceTypeIEEE80211 { kind = .wifi }
            else if type == kSCNetworkInterfaceTypeEthernet && bsd.hasPrefix("en") { kind = .ethernet }
            else if type == kSCNetworkInterfaceTypeWWAN { kind = .cellular }
            else { continue }
            let name = SCNetworkServiceGetName(service) as String? ?? bsd
            for ip in ips {
                if let address = LANAddress(interface: bsd, name: name, kind: kind, ip: ip, primary: bsd == primary) {
                    addresses.append(address)
                }
            }
        }
        return addresses
    }

    private static let patterns = [
        "State:/Network/Global/IPv4", "State:/Network/Service/[^/]+/IPv4",
        "State:/Network/Interface/[^/]+/Link", "Setup:/Network/Service/[^/]+$"
    ]

    // SystemConfiguration retains the callback context until all queued notifications finish.
    private final class Events {
        let continuation: AsyncStream<Void>.Continuation
        init(_ continuation: AsyncStream<Void>.Continuation) { self.continuation = continuation }
    }

    private final class Subscription: @unchecked Sendable {
        let store: SCDynamicStore
        init(_ store: SCDynamicStore) { self.store = store }
        func cancel() { SCDynamicStoreSetDispatchQueue(store, nil) }
    }

    func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let events = Events(continuation)
            var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(events).toOpaque(),
                retain: { pointer in
                    _ = Unmanaged<Events>.fromOpaque(pointer).retain()
                    return pointer
                }, release: { pointer in Unmanaged<Events>.fromOpaque(pointer).release() }, copyDescription: nil)
            defer { withExtendedLifetime(events) {} }
            guard let store = SCDynamicStoreCreate(nil, "Wayline LAN" as CFString, { _, _, info in
                guard let info else { return }
                Unmanaged<Events>.fromOpaque(info).takeUnretainedValue().continuation.yield()
            }, &context),
            SCDynamicStoreSetNotificationKeys(store, nil, Self.patterns as CFArray),
            SCDynamicStoreSetDispatchQueue(store, .main) else {
                continuation.finish()
                return
            }
            let subscription = Subscription(store)
            continuation.onTermination = { _ in subscription.cancel() }
        }
    }
}
