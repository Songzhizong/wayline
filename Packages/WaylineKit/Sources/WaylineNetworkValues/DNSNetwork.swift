import Foundation
import Darwin

public struct DNSNetwork: Codable, Equatable, Sendable {
    public var zones: [String:[String]] = [:]
    public var lan: [String] = []
    package var lanZones: [String] = []
    public var service = ""
    public var conflict = false
    public var tunnels = [String]()
    public var protected: [String] = []
    // Swift compares service bindings even when the same addresses move
    // between VPNs. Service identifiers stay out of the resolver wire format.
    package var resolverBindings = [String:[String]]()
    private enum CodingKeys: String, CodingKey {
        case zones, lan, lanZones, service, conflict, tunnels, protected
    }
    public init() {}

    // Mounting or removing our own utun changes the interface list.
    public func sameUpstream(as baseline: Self) -> Bool {
        var current = self
        current.tunnels = baseline.tunnels
        return current == baseline
    }
}

public struct DNSIssue: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum DNSName {
    public static func clean(_ domain: String) -> String {
        domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
    public static func contains(_ zone: String, _ name: String) -> Bool {
        !zone.isEmpty && (zone == name || name.hasSuffix("." + zone))
    }
    public static func ip(_ value: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET,value,&v4) == 1 || inet_pton(AF_INET6,value,&v6) == 1
    }
    public static func domain(_ value: String) -> Bool {
        value.utf8.count <= 253 && !ip(value) && value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
            label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
    }
}
