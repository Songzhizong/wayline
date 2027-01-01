import Darwin
import Foundation
import Network
import Synchronization
import WaylineDomain

/// Shared by the lazy observations of one poll. Loopback and internal flows need no interface lookup.
final class ConnectionSources: Sendable {
    private let snapshot = Mutex<Set<Data>?>(nil)

    private func addresses() -> Set<Data> {
        snapshot.withLock { cached in
            if let cached { return cached }
            let result = Self.interfaceAddresses()
            cached = result
            return result
        }
    }

    private static func interfaceAddresses() -> Set<Data> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var result = Set<Data>()
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            // Numeric conversion accounts for Darwin's embedded IPv6 link-local scope.
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { return [] }
            let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if let ip = Self.address(text) { result.insert(ip.rawValue) }
        }
        return result
    }

    private static func address(_ value: String) -> (any IPAddress & CustomDebugStringConvertible)? {
        if let v4 = IPv4Address(value) { return v4 }
        guard let v6 = IPv6Address(value) else { return nil }
        if v6.isIPv4Mapped { return v6.asIPv4 }
        return v6
    }

    func resolve(_ meta: MihomoController.Metadata, listeners: ProxySettings) -> Connection.Source {
        Self.resolve(meta, listeners: listeners, local: addresses())
    }

    static func resolve(_ meta: MihomoController.Metadata, listeners: ProxySettings,
                        local: @autoclosure () -> Set<Data>) -> Connection.Source {
        if meta.type == "Inner" { return .init(.core) }
        func port(_ value: String?) -> Int? {
            guard let value, let port = UInt16(value), port > 0 else { return nil }
            return Int(port)
        }
        let inbound = port(meta.inboundPort)
        let client = port(meta.sourcePort)
        guard let ip = meta.sourceIP.flatMap(address), !ip.isMulticast,
              !ip.rawValue.allSatisfy({ $0 == 0 }), ip.rawValue != IPv4Address.broadcast.rawValue else {
            return .init(.unknown, port: client, inboundPort: inbound)
        }
        let kind: Connection.Source.Kind
        if ip.isLoopback || (ip is IPv4Address && ip.rawValue.first == 127) {
            kind = .local
        } else {
            let addresses = local()
            if addresses.contains(ip.rawValue) {
                kind = .local
            } else if !addresses.isEmpty, listeners.allowLan, let inbound,
                      shared(meta, port: inbound, listeners: listeners) {
                kind = .lan
            } else {
                kind = .unknown
            }
        }
        return .init(kind, ip: ip.debugDescription, port: client, inboundPort: inbound)
    }

    private static func shared(_ meta: MihomoController.Metadata, port: Int, listeners: ProxySettings) -> Bool {
        func matches(_ listener: ProxyPort) -> Bool { listener.enabled && listener.port == port }
        // Mixed dispatches TCP by protocol and uses the native SOCKS listener for UDP.
        switch (meta.type, meta.network) {
        case ("HTTP", "tcp"), ("HTTPS", "tcp"):
            return matches(listeners.httpPort) || matches(listeners.mixedPort)
        case ("Socks4", "tcp"), ("Socks5", "tcp"):
            return matches(listeners.socksPort) || matches(listeners.mixedPort)
        case ("Socks5", "udp"):
            return listeners.lanCredentialID == nil && (matches(listeners.socksPort) || matches(listeners.mixedPort))
        default: return false
        }
    }
}
