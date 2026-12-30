import CryptoKit
import Foundation
import Darwin

/// Capabilities shared by the source editor and the saved node checks.
public struct NodeSettings: Sendable {
    public static let protocols = ["trojan", "ss", "vmess", "vless", "hysteria2", "tuic", "http", "socks5", "anytls", "ssh"]
    public static let vmessCiphers = ["auto", "aes-128-gcm", "chacha20-poly1305", "none", "zero"]
    public static let ssCiphers = [
        "aes-128-gcm", "aes-192-gcm", "aes-256-gcm", "chacha20-ietf-poly1305", "xchacha20-ietf-poly1305",
        "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305",
        "aes-128-ctr", "aes-192-ctr", "aes-256-ctr", "aes-128-cfb", "aes-192-cfb", "aes-256-cfb",
        "aes-128-ccm", "aes-192-ccm", "aes-256-ccm", "aes-128-gcm-siv", "aes-256-gcm-siv",
        "chacha20-ietf", "chacha20", "xchacha20", "chacha8-ietf-poly1305", "xchacha8-ietf-poly1305",
        "lea-128-gcm", "lea-192-gcm", "lea-256-gcm", "rabbit128-poly1305", "aegis-128l", "aegis-256",
        "aez-384", "deoxys-ii-256-128", "rc4-md5", "none"
    ]
    public static let plugins = ["obfs", "v2ray-plugin", "gost-plugin", "shadow-tls", "restls", "kcptun", "jls"]
    public static let congestion = ["bbr", "cubic", "new_reno"]
    public static let relay = ["native", "quic"]
    public static let fingerprints = ["chrome", "firefox", "safari", "ios", "android", "edge", "360", "qq", "random", "randomized", "none"]
    public static let obfuscation = ["salamander", "gecko"]

    public let type: String
    public init(_ type: String) { self.type = type }
    public var known: Bool { Self.protocols.contains(type) }
    public var optionalTLS: Bool { ["http", "socks5", "vmess", "vless"].contains(type) }
    public var builtInTLS: Bool { ["trojan", "tuic", "anytls", "hysteria2"].contains(type) }
    public var hasUDPOption: Bool { ["ss", "socks5", "vmess", "vless", "trojan", "anytls"].contains(type) }
    public var usesUUID: Bool { type == "vmess" || type == "vless" }
    public var clientFingerprint: Bool { usesUUID || type == "trojan" || type == "anytls" }
    public var serverName: String { usesUUID ? "servername" : "sni" }
    public var networks: [String] {
        switch type {
        case "trojan": ["tcp", "ws", "grpc"]
        case "vmess": ["tcp", "ws", "grpc", "h2", "http"]
        case "vless": ["tcp", "ws", "grpc", "h2", "http", "xhttp"]
        default: []
        }
    }

    public func defaultPort(tls: Bool) -> String {
        switch type {
        case "ssh": "22"
        case "ss": "8388"
        case "socks5": "1080"
        case "http" where !tls: "8080"
        default: "443"
        }
    }

    public var defaults: [String: String] {
        var values = ["type": type, "port": defaultPort(tls: false)]
        if type == "vmess" { values["cipher"] = "auto"; values["alterId"] = "0" }
        return values
    }

    public func secure(_ fields: [String: String]) -> Bool {
        builtInTLS || (optionalTLS && fields["tls"] == "true")
    }

    public func validPort(_ fields: [String: String]) -> Bool {
        let port = (fields["port"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if port.isEmpty, type == "hysteria2" {
            return !(fields["ports"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return Int(port).map((1...65535).contains) == true
    }

    // Only consult aliases when the exact server key is absent. As in
    // Core's proxyOption, don't guess between multiple folded matches.
    package static func serverAlias(in keys: some Sequence<String>) -> String? {
        var alias: String?
        for key in keys where key.caseInsensitiveCompare("server") == .orderedSame {
            guard alias == nil else { return nil }
            alias = key
        }
        return alias
    }

    public static func validHost(_ host: String) -> Bool {
        var ipv6 = in6_addr()
        if host.contains(":") { return inet_pton(AF_INET6, host, &ipv6) == 1 }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            var ipv4 = in_addr()
            return inet_pton(AF_INET, host, &ipv4) == 1
        }
        let domain = host.hasSuffix(".") ? host.dropLast() : host[...]
        return domain.utf8.count <= 253 && domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            (1...63).contains($0.utf8.count) && $0.first != "-" && $0.last != "-" &&
                $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }

    // Validate only explicit edits. Reading a subscription must not rewrite or reject legacy entries.
    public func validate(_ fields: [String: String]) throws {
        guard known else { throw SourceIssue.invalid(String(localized: "无法识别节点协议，请检查 type。", table: "Subscriptions")) }
        func text(_ key: String) -> String { (fields[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        func option(_ key: String, _ choices: [String]) throws {
            if let value = fields[key], !value.isEmpty && !choices.contains(value) {
                throw SourceIssue.invalid(String(localized: "不支持的 \(key) 设置，请检查协议及选项。", table: "Subscriptions"))
            }
        }
        try option("network", networks)
        try option("ip-version", ["dual", "ipv4", "ipv6", "ipv4-prefer", "ipv6-prefer"])
        if usesUUID { try option("packet-encoding", ["packetaddr", "xudp"]) }
        if type == "vless" { try option("flow", ["xtls-rprx-vision", "xtls-rprx-vision-udp443"]) }
        if clientFingerprint { try option("client-fingerprint", Self.fingerprints) }
        if type == "tuic" {
            try option("congestion-controller", Self.congestion)
            try option("udp-relay-mode", Self.relay)
        }
        if type == "ss" {
            try option("plugin", Self.plugins)
            try option("udp-over-tcp-version", ["1", "2"])
            if text("plugin") == "v2ray-plugin" { try option("plugin-opts.mode", ["websocket"]) }
        }
        let host = text("server")
        guard !host.isEmpty, host == fields["server"], Self.validHost(host) else {
            throw SourceIssue.invalid(String(localized: "请填写服务器域名或 IP 地址，不含协议、路径或端口。", table: "Subscriptions"))
        }
        guard validPort(fields) else {
            throw SourceIssue.invalid(String(localized: "端口必须是 1 至 65535 的整数。", table: "Subscriptions"))
        }
        if type == "ssh" {
            guard !text("username").isEmpty else {
                throw SourceIssue.invalid(String(localized: "请填写 SSH 用户名。", table: "Subscriptions"))
            }
            let key = fields["private-key"] ?? ""
            let password = fields["password"] ?? ""
            guard password.isEmpty != key.isEmpty, !key.isEmpty || (fields["private-key-passphrase"] ?? "").isEmpty else {
                throw SourceIssue.invalid(String(localized: "请使用密码或私钥其中一种方式登录 SSH。", table: "Subscriptions"))
            }
            if !key.isEmpty && !SSHKey.isInline(key) {
                throw SourceIssue.invalid(String(localized: "请导入或粘贴完整的 SSH 私钥正文，不能使用文件路径。", table: "Subscriptions"))
            }
            let keys = text("host-key").split(whereSeparator: \.isNewline)
            guard !keys.isEmpty, keys.allSatisfy({ SSHKey.fingerprint(String($0)) != nil }) else {
                throw SourceIssue.invalid(String(localized: "请填写可信的 SSH 服务器公钥，包含密钥类型和公钥正文。", table: "Subscriptions"))
            }
        }
        let token = type == "tuic" && !text("token").isEmpty
        if token && (!text("uuid").isEmpty || !text("password").isEmpty) {
            throw SourceIssue.invalid(String(localized: "TUIC 请选择 Token 或 UUID 与密码中的一种认证方式。", table: "Subscriptions"))
        }
        if usesUUID {
            // Mihomo maps non-UUID VMess/VLESS identifiers with UUIDMap.
            guard !text("uuid").isEmpty else { throw SourceIssue.invalid(String(localized: "请填写节点 UUID 或自定义标识。", table: "Subscriptions")) }
            if type == "vmess", fields["alterId"] == nil { throw SourceIssue.invalid(String(localized: "VMess 需要 alterId，通常为 0。", table: "Subscriptions")) }
        } else if type == "tuic" && !token {
            guard UUID(uuidString: text("uuid")) != nil else { throw SourceIssue.invalid(String(localized: "请填写有效的 UUID。", table: "Subscriptions")) }
        }
        if ["trojan", "ss", "hysteria2", "anytls", "tuic"].contains(type) && !token && text("password").isEmpty {
            throw SourceIssue.invalid(String(localized: "请填写节点密码。", table: "Subscriptions"))
        }
        if (type == "ss" || type == "vmess") && text("cipher").isEmpty {
            throw SourceIssue.invalid(String(localized: "请选择或填写加密方式。", table: "Subscriptions"))
        }
        if type == "vmess" || type == "ss" {
            let allowed = type == "ss" ? Self.ssCiphers : Self.vmessCiphers
            guard allowed.contains(text("cipher").lowercased()) else {
                throw SourceIssue.invalid(String(localized: "无法识别加密方式，请检查算法名称。", table: "Subscriptions"))
            }
        }
        if type == "ss", text("plugin") == "obfs", !["http", "tls"].contains(text("plugin-opts.mode")) {
            throw SourceIssue.invalid(String(localized: "请为混淆插件选择 HTTP 或 TLS 模式。", table: "Subscriptions"))
        }
        if type == "hysteria2" {
            try option("obfs", Self.obfuscation)
            for key in ["up", "down"] where !text(key).isEmpty {
                guard text(key).range(of: #"^[0-9]+(?:\.[0-9]+)?(?:\s*[kKmMgGtT]?[bB](?:ps)?)?$"#,
                                      options: .regularExpression) != nil else {
                    throw SourceIssue.invalid(String(localized: "请检查带宽值，如 20 Mbps。", table: "Subscriptions"))
                }
            }
            if !text("hop-interval").isEmpty {
                let parts = text("hop-interval").split(separator: "-", omittingEmptySubsequences: false)
                let seconds = parts.compactMap { Int($0) }
                guard (1...2).contains(parts.count), seconds.count == parts.count, let first = seconds.first,
                      let last = seconds.last, first > 0, last >= first else {
                    throw SourceIssue.invalid(String(localized: "跳跃间隔请填写正整数秒数或递增范围。", table: "Subscriptions"))
                }
            }
            if !text("obfs").isEmpty && text("obfs-password").isEmpty {
                throw SourceIssue.invalid(String(localized: "启用混淆后需要填写混淆密码。", table: "Subscriptions"))
            }
            let ports = text("ports")
            for part in ports.split(separator: ",", omittingEmptySubsequences: false) where !ports.isEmpty {
                let ends = part.split(separator: "-", omittingEmptySubsequences: false)
                let numbers = ends.compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                guard (1...2).contains(ends.count), numbers.count == ends.count,
                      numbers.allSatisfy({ (1...65535).contains($0) }), let first = numbers.first, let last = numbers.last, first <= last else {
                    throw SourceIssue.invalid(String(localized: "跳跃端口请按 443,8000-9000 的格式填写。", table: "Subscriptions"))
                }
            }
        }
        if secure(fields), !text("fingerprint").isEmpty {
            let parts = text("fingerprint").split(separator: ":", omittingEmptySubsequences: false)
            let width = parts.count == 1 ? 64 : 2
            guard parts.count * width == 64, parts.allSatisfy({ part in
                part.count == width && part.allSatisfy { $0.isASCII && $0.isHexDigit }
            }) else {
                throw SourceIssue.invalid(String(localized: "服务端证书指纹应为 SHA-256 的 64 位十六进制值，可用冒号分隔。", table: "Subscriptions"))
            }
        }
        if usesUUID && (!text("reality-opts.public-key").isEmpty || !text("reality-opts.short-id").isEmpty) {
            guard secure(fields), !text("reality-opts.public-key").isEmpty else {
                throw SourceIssue.invalid(String(localized: "REALITY 需要启用 TLS 并填写公钥。", table: "Subscriptions"))
            }
            let key = text("reality-opts.public-key")
            let base64 = key.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            guard key.utf8.count == 43, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
                  Data(base64Encoded: base64 + "=")?.count == 32 else {
                throw SourceIssue.invalid(String(localized: "REALITY 公钥应为 32 字节的无填充 Base64URL 编码。", table: "Subscriptions"))
            }
            let shortID = text("reality-opts.short-id")
            guard shortID.count <= 16, shortID.count.isMultiple(of: 2), shortID.allSatisfy(\.isHexDigit) else {
                throw SourceIssue.invalid(String(localized: "REALITY Short ID 应为不超过 16 位的偶数位十六进制值。", table: "Subscriptions"))
            }
        }
    }
}

/// Header pairs use the existing string draft interface. Only YAML mappings go to disk.
public struct NodeHeader: Codable, Sendable, Identifiable {
    // UI identity never becomes part of the draft or the YAML.
    public let id = UUID()
    private enum CodingKeys: CodingKey { case name, value }
    public var name: String
    public var value: String
    public init(name: String = "", value: String = "") { self.name = name; self.value = value }

    public static func rows(_ value: String) -> [Self] {
        (try? JSONDecoder().decode([Self].self, from: Data(value.utf8))) ?? []
    }

    public static func field(_ rows: [Self]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard !rows.isEmpty, let data = try? encoder.encode(rows) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

public enum SSHKey {
    // Mihomo also accepts a file name in this field. Only pass key material.
    // Decoding and unlocking the key remain the SSH adapter's responsibility.
    public static func isInline(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let header = text.split(whereSeparator: \.isNewline).first,
              header.hasPrefix("-----BEGIN "), header.hasSuffix("PRIVATE KEY-----") else { return false }
        return text.hasSuffix("-----END " + header.dropFirst("-----BEGIN ".count))
    }

    // OpenSSH fingerprints cover the wire blob, excluding the type label and optional comment.
    public static func fingerprint(_ line: String) -> String? {
        let parts = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])),
              blob.count > 4 else { return nil }
        let size = blob.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard size == parts[0].utf8.count, blob.count > size + 4,
              blob.dropFirst(4).prefix(size).elementsEqual(parts[0].utf8) else { return nil }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.dropLast()
    }
}
