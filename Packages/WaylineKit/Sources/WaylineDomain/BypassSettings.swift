import Foundation
import Darwin

public struct BypassSettings: Codable, Equatable, Sendable {
    public var bypassLAN = true
    public var excludeSimpleHostnames = true
    public var bypassList = ["localhost", "127.0.0.1", "::1", "*.local"]

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if values.contains(.bypassLAN) {
            bypassLAN = try values.decode(Bool.self, forKey: .bypassLAN)
        }
        if values.contains(.excludeSimpleHostnames) {
            excludeSimpleHostnames = try values.decode(Bool.self, forKey: .excludeSimpleHostnames)
        }
        if values.contains(.bypassList) {
            bypassList = try values.decode([String].self, forKey: .bypassList)
        }
    }

    public struct InvalidEntry: LocalizedError {
        public let line: Int
        public var errorDescription: String? { String(localized: "第 \(line) 行无效，请输入主机名、域名、IP 或 CIDR 网段。", table: "Settings") }
    }

    public static func parse(_ text: String) throws -> [String] {
        var seen = Set<String>()
        var entries: [String] = []
        for (index, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            for part in line.split(whereSeparator: { ",;，；".contains($0) }) {
                let value = part.trimmingCharacters(in: .whitespaces)
                if value.isEmpty { continue }
                guard valid(value) else { throw InvalidEntry(line: index + 1) }
                if seen.insert(value.lowercased()).inserted { entries.append(value) }
            }
        }
        return entries
    }

    private static func valid(_ value: String) -> Bool {
        guard value.utf8.count <= 254, !value.contains("\0") else { return false }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        let host = String(parts[0])
        var v4 = in_addr()
        var v6 = in6_addr()
        let ipv4 = inet_pton(AF_INET, host, &v4) == 1
        if ipv4 || inet_pton(AF_INET6, host, &v6) == 1 {
            if parts.count == 1 { return true }
            return parts.count == 2 && parts[1].allSatisfy(\.isNumber)
                && (Int(parts[1]) ?? 999) <= (ipv4 ? 32 : 128)
        }
        guard parts.count == 1 else { return false }
        var domain = value[...]
        if domain.hasPrefix("*.") { domain = domain.dropFirst(2) }
        if domain.last == "." { domain = domain.dropLast() }
        guard !domain.isEmpty, !domain.allSatisfy({ $0 == "." || $0.isNumber }) else { return false }
        return domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }
}
