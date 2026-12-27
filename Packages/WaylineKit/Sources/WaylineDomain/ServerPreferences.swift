import Foundation
import Network

/// Personal metadata stays outside the YAML consumed by the core.
public struct ServerPreferences: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, CaseIterable, Sendable { case global, connection, custom }
    public var country: String
    public var mode: Mode
    public var address: String

    public init(country: String = "", mode: Mode = .global, address: String = "") {
        self.country = country
        self.mode = mode
        self.address = address
    }

    public func validate() throws {
        guard country.isEmpty || ServerRegion.codes.contains(country) else {
            throw SourceIssue.invalid(String(localized: "请选择国家或地区。", table: "Settings"))
        }
        if mode == .custom && !ServiceTarget("测速", address).valid {
            throw SourceIssue.invalid(String(localized: "请填写有效的 HTTP 或 HTTPS 测速地址，不含账号、密码或片段。"))
        }
    }
}

/// Store only display and transport metadata, never raw credentials or a full source record.
public struct ServerEndpoint: Sendable, Equatable {
    public let host: String
    public let port: UInt16?
    public let ports: String
    public let tcp: Bool
    public let socksGreeting: Bool
    public let quicALPN: [String]?
    public let serverName: String?

    public init?(_ fields: [String: String]) {
        guard let host = fields["server"], !host.isEmpty, NodeSettings.validHost(host) else { return nil }
        self.host = host
        port = UInt16(fields["port"] ?? "")
        let range = fields["ports"] ?? ""
        ports = range.allSatisfy { $0.isNumber || ",-:".contains($0) } ? range : ""
        let type = fields["type"]?.lowercased() ?? ""
        tcp = NodeSettings(type).known && !["hysteria2", "tuic"].contains(type)
            && fields["plugin"] != "kcptun" && fields["network"] != "quic"
        socksGreeting = type == "socks5" && fields["tls"] != "true"
        // A generic QUIC handshake cannot reproduce obfuscation or a custom trust policy.
        if ["tuic", "hysteria2"].contains(type), (fields["obfs"] ?? "").isEmpty,
           fields["skip-cert-verify"] != "true", fields["disable-sni"] != "true" {
            let protocols = (fields["alpn"] ?? "").split { $0 == "," || $0.isWhitespace }.map(String.init)
            quicALPN = protocols.isEmpty ? ["h3"] : protocols
        } else { quicALPN = nil }
        serverName = fields["sni"].flatMap { !$0.isEmpty && NodeSettings.validHost($0) ? $0 : nil }
    }

    public var canProbe: Bool {
        guard let port, port > 0 else { return false }
        if tcp { return true }
        guard let quicALPN, !quicALPN.isEmpty else { return false }
        return quicALPN.allSatisfy { (1...255).contains($0.utf8.count) }
    }

    public var display: String {
        let suffix = port.map(String.init) ?? ports
        return (host.contains(":") ? "[\(host)]" : host) + (suffix.isEmpty ? "" : ":" + suffix)
    }
}

public enum ServerRegion: Equatable, Sendable {
    case country(String), local, unknown

    public static let codes = Set(Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 })

    public static func isIP(_ host: String) -> Bool { IPv4Address(host) != nil || IPv6Address(host) != nil }

    public static func local(_ host: String) -> Bool {
        if let v6 = IPv6Address(host) {
            if let mapped = v6.asIPv4 { return local(mapped.debugDescription) }
            return v6.isLoopback || v6.isLinkLocal || v6.rawValue.first.map { $0 & 0xfe == 0xfc } == true
        }
        if let ip = IPv4Address(host) {
            let b = Array(ip.rawValue)
            return ip.isLoopback || ip.isLinkLocal || b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1]))
                || (b[0] == 192 && b[1] == 168) || (b[0] == 100 && (64...127).contains(b[1]))
        }
        return ["localhost", "localhost."].contains(host.lowercased())
    }

    public static func identify(manual: String = "", host: String = "", resolved: String? = nil,
                                countries: [String:String] = [:], name: String) -> Self {
        if codes.contains(manual) { return .country(manual) }
        let ip = isIP(host) ? host : resolved ?? host
        if local(host) || local(ip) { return .local }
        if let code = countries[ip], codes.contains(code) { return .country(code) }
        let flags = name.unicodeScalars.filter { (0x1F1E6...0x1F1FF).contains($0.value) }
        if flags.count == 2 {
            let code = flags.map { String(UnicodeScalar($0.value - 0x1F1E6 + 65)!) }.joined()
            if codes.contains(code) { return .country(code) }
        }
        let regions = [("香港","HK"), ("日本","JP"), ("东京","JP"), ("大阪","JP"), ("美国","US"),
                       ("洛杉矶","US"), ("纽约","US"), ("新加坡","SG"), ("台湾","TW"), ("韩国","KR"),
                       ("德国","DE"), ("英国","GB"), ("法国","FR"), ("加拿大","CA"), ("澳大利亚","AU")]
        let matches = Set(regions.filter { name.contains($0.0) }.map(\.1))
        if matches.count == 1, let code = matches.first { return .country(code) }
        return .unknown
    }
}
