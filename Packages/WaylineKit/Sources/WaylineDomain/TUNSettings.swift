import Foundation
import Network

public struct TUNSettings: Codable, Equatable, Sendable {
    public enum Stack: String, Codable, Sendable { case automatic, system, gvisor, mixed }
    public enum IPv6: String, Codable, Sendable { case inherit, enabled, disabled }
    public enum DNS: String, Codable, Sendable { case automatic, disabled, udp, tcpAndUDP }

    public var autoRoute = true
    public var autoDetectInterface = true
    public var strictRoute = false
    public var ipv6 = IPv6.inherit
    public var dnsHijack = DNS.automatic
    public var stack = Stack.automatic
    public var mtu = 1500
    public var device = ""
    public var routeAddress: [String] = []
    public var routeExcludeAddress: [String] = []

    public init() {}

    public struct Issue: LocalizedError {
        let message: String
        public var errorDescription: String? { message }
        public let field: SettingID
        init(_ message: String, _ field: SettingID) { self.message = message; self.field = field }
    }

    public func validated(mtuText: String, included: String, excluded: String, preserving saved: Self? = nil) throws -> Self {
        let result = checked(mtuText: mtuText, included: included, excluded: excluded, preserving: saved)
        if let issue = result.issues.first { throw issue }
        return result.value
    }

    func checked(mtuText: String, included: String, excluded: String,
                 preserving saved: Self? = nil) -> (value: Self, issues: [Issue]) {
        var result = self
        var issues = [Issue]()
        if let number = Int(mtuText), mtuText.allSatisfy(\.isNumber), (1280...65535).contains(number) {
            result.mtu = number
        } else if let saved, mtuText == String(saved.mtu) {
            result.mtu = saved.mtu
        } else {
            issues.append(Issue(String(localized: "MTU 请输入 1280 至 65535 之间的整数。", table: "Settings"), .mtu))
        }
        result.device = device.trimmingCharacters(in: .whitespacesAndNewlines)
        if !result.device.isEmpty {
            let suffix = result.device.dropFirst(4)
            let valid = result.device.hasPrefix("utun") && UInt32(suffix).map {
                $0 < UInt32.max && String($0) == suffix
            } == true
            if !valid {
                result.device = device
                if device != saved?.device { issues.append(Issue(String(localized: "虚拟接口名称请留空或使用 utun 加数字。", table: "Settings"), .device)) }
            }
        }
        func list(_ text: String, _ old: [String]?, _ title: String, _ field: SettingID) -> [String] {
            do { return try Self.networks(text, title: title, field: field) }
            catch {
                if let old, old.joined(separator: "\n") == text { return old }
                issues.append(error)
                return []
            }
        }
        result.routeAddress = list(included, saved?.routeAddress, String(localized: "包含接管网段"), .included)
        result.routeExcludeAddress = list(excluded, saved?.routeExcludeAddress, String(localized: "排除接管网段"), .excluded)
        if !Set(result.routeAddress).isDisjoint(with: result.routeExcludeAddress),
           saved?.routeAddress.joined(separator: "\n") != included ||
            saved?.routeExcludeAddress.joined(separator: "\n") != excluded {
            issues.append(Issue(String(localized: "包含和排除接管网段重复。", table: "Settings"), .excluded))
        }
        return (result, issues)
    }

    private static func networks(_ text: String, title: String, field: SettingID) throws(Issue) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for (index, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let entry = line.trimmingCharacters(in: .whitespaces)
            if entry.isEmpty { continue }
            let parts = entry.split(separator: "/", omittingEmptySubsequences: false)
            let error = Issue(String(localized: "\(title)第 \(index + 1) 行需要有效的 IPv4 或 IPv6 CIDR。", table: "Settings"), field)
            guard parts.count == 2, !entry.contains("%"), !entry.contains("\0"),
                  parts[1].allSatisfy(\.isNumber), let prefix = Int(parts[1]) else { throw error }
            let address = String(parts[0])
            let bytes: Data
            let canonical: String
            if let v4 = IPv4Address(address) {
                bytes = v4.rawValue
                canonical = v4.debugDescription
            } else if let v6 = IPv6Address(address) {
                bytes = v6.rawValue
                canonical = v6.debugDescription
            } else { throw error }
            guard prefix <= bytes.count * 8 else { throw error }
            for (offset, byte) in bytes.enumerated() {
                let networkBits = min(8, max(0, prefix - offset * 8))
                if byte & (UInt8.max >> networkBits) != 0 {
                    throw Issue(String(localized: "\(title)第 \(index + 1) 行应填写网络地址，如 192.168.1.0/24。", table: "Settings"), field)
                }
            }
            let value = "\(canonical)/\(prefix)"
            if seen.insert(value).inserted { result.append(value) }
        }
        return result
    }
}
