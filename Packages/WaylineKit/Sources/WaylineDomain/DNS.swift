import Foundation
import Darwin

public struct DNSServer: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name, address, bootstrap: String
    public var transport = "DoH", route = "direct"
    public var enabled = true
    public init(_ id: String = UUID().uuidString, _ name: String = "", _ address: String = "", _ bootstrap: String = "") {
        self.id = id; self.name = name; self.address = address; self.bootstrap = bootstrap
    }
    private static var cloudflare: Self {
        var server = Self("cloudflare","Cloudflare","https://cloudflare-dns.com/dns-query","1.1.1.1 1.0.0.1")
        server.route = "main"
        return server
    }
    public static let presets = [
        cloudflare,
        Self("google","Google","https://dns.google/dns-query","8.8.8.8 8.8.4.4"),
        Self("ali","阿里 DNS","https://dns.alidns.com/dns-query","223.5.5.5 223.6.6.6"),
        Self("tencent","腾讯 DNS","https://doh.pub/dns-query","1.12.12.12 120.53.53.53")
    ]
}

public struct DNSRule: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var name = "", kind = "suffix", domains = "", server = "cloudflare", route = "", backup = ""
    public var enabled = true
    public init() {}
    public func matches(_ domain: String) -> Bool {
        let host = DNSSettings.clean(domain)
        return enabled && domains.dnsWords.contains { key in
            switch kind {
            case "exact": host == key
            case "glob": fnmatch(key, host, 0) == 0
            default: DNSSettings.contains(key, host)
            }
        }
    }
}

public struct DNSHost: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var name = "", addresses = "", note = ""
    public var enabled = true
    public var expiry: Double = 0
    public init() {}
    public var expired: Bool { expiry > 0 && expiry <= Date.now.timeIntervalSince1970 }
    public var active: Bool { enabled && !expired }
}

public extension String {
    var dnsWords: [String] {
        lowercased().split { $0.isWhitespace || $0 == "," || $0 == "，" }.map(String.init)
    }
}

public struct DNSNetwork: Codable, Equatable, Sendable {
    public var zones: [String:[String]] = [:]
    public var lan: [String] = []
    public var service = ""
    public var conflict = false
    public var tunnels = [String]()
    public var protected: [String] = []
    public init() {}
}

public struct DNSSettings: Codable, Sendable, Equatable {
    public var scope = "system", strategy = "smart"
    public var servers = DNSServer.presets, rules = [DNSRule](), hosts = [DNSHost]()
    public var primary = ["ali","tencent"], domestic = ["ali","tencent"]
    public var foreignWhenConnected = true
    public var foreign = "cloudflare", direct = "", node = "ali", fallback = ""
    public var bootstrap = "223.5.5.5 119.29.29.29"
    public var parallel = false, plaintext = false, ipv6 = true
    public var cache = true, capacity = 4096, ttl = 0
    public var record = false, retention = 0
    public var vpnDNS = "", protected = "", learned = [String](), local = "home.arpa"
    public var fake = false, pool = "198.18.0.0/16", persist = true, exceptions = "time.apple.com"
    public init() {}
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
    public func server(_ id: String) -> DNSServer? { servers.first { $0.id == id } }
    public func isProtected(_ value: String, network: DNSNetwork) -> Bool {
        let name = Self.clean(value)
        return !name.contains(".") || (protected.dnsWords + learned + network.protected + Array(network.zones.keys)
            + local.dnsWords + ["local","localhost","lan","home.arpa","internal","invalid","onion","in-addr.arpa","ip6.arpa"]).contains { Self.contains($0, name) }
    }
    public func validate() throws {
        func require(_ ok: Bool, _ msg: String) throws { if !ok { throw DNSIssue(msg) } }
        try require(["system","core","off"].contains(scope) && ["smart","secure","custom"].contains(strategy), String(localized: "请选择有效的保护范围和策略。", table: "DNS"))
        try require((32...65536).contains(capacity) && (0...604800).contains(ttl) && (0...86400).contains(retention), String(localized: "缓存上限需在 32 到 65536 之间。", table: "DNS"))
        try require(!bootstrap.dnsWords.isEmpty && bootstrap.dnsWords.allSatisfy(Self.ip), String(localized: "引导 DNS 需要有效 IP。", table: "DNS"))
        try require(vpnDNS.dnsWords.allSatisfy(Self.ip), String(localized: "VPN DNS 需要有效 IP。", table: "DNS"))
        try require((protected.dnsWords + learned + local.dnsWords).allSatisfy(Self.domain), String(localized: "请检查内网域名后缀。", table: "DNS"))
        try require(Set(servers.map(\.id)).count == servers.count && servers.count <= 128, String(localized: "服务器重复或过多。", table: "DNS"))
        for s in servers {
            try require(!s.name.trimmingCharacters(in: .whitespaces).isEmpty && !s.id.isEmpty && ["DoH","DoT","DoQ","TCP","UDP"].contains(s.transport), String(localized: "请检查服务器名称和协议。", table: "DNS"))
            let doh = s.transport == "DoH"
            let formatted = Self.ip(s.address) && s.address.contains(":") ? "[\(s.address)]" : s.address
            guard let u = URLComponents(string: doh ? s.address : "dns://" + formatted),
                  let host = u.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
                  Self.ip(host) || Self.domain(host) && host.contains("."),
                  u.scheme == (doh ? "https" : "dns"), u.user == nil, u.password == nil,
                  u.query == nil, u.fragment == nil, (1...65535).contains(u.port ?? 53),
                  doh || u.path.isEmpty, s.bootstrap.dnsWords.allSatisfy(Self.ip) else {
                throw DNSIssue(String(localized: "请检查 \(s.name) 的服务地址和引导 IP。DoH 使用 HTTPS 地址，其他协议使用主机或 IP 和可选端口。", table: "DNS"))
            }
            try require(s.route == "direct" || !["UDP","DoQ"].contains(s.transport), String(localized: "UDP 与 DoQ 目前仅支持直连。", table: "DNS"))
        }
        let ids = primary + domestic + [node, direct, foreign, fallback] + rules.flatMap { [$0.server,$0.backup] }
        try require(!primary.isEmpty && !domestic.isEmpty && !node.isEmpty && ids.allSatisfy { $0.isEmpty || server($0) != nil }, String(localized: "服务器仍被策略或规则引用，请先调整引用。", table: "DNS"))
        func available(_ id: String) -> Bool {
            guard let s = server(id), s.enabled else { return false }
            return !["UDP","TCP"].contains(s.transport) || plaintext && strategy != "secure"
        }
        try require(primary.contains(where: available) && available(node) &&
            (strategy != "smart" || domestic.contains(where: available)), String(localized: "默认、国内和节点 DNS 需要可用的服务器。请先调整解析策略。", table: "DNS"))
        try require(server(node)?.route == "direct", String(localized: "代理节点域名须使用直连 DNS，避免循环依赖。", table: "DNS"))
        for r in rules {
            try require(["suffix","exact","set","glob"].contains(r.kind) && !r.name.isEmpty && !r.domains.dnsWords.isEmpty && !r.server.isEmpty && r.server != r.backup &&
                r.domains.dnsWords.allSatisfy {
                    Self.domain(r.kind == "glob" ? $0.replacingOccurrences(of: "*", with: "x").replacingOccurrences(of: "?", with: "x") : $0)
                }, String(localized: "请检查规则名称、域名和备用服务器。", table: "DNS"))
        }
        try require(Set(hosts.map { Self.clean($0.name) }).count == hosts.count,String(localized: "同一域名请在一条映射中添加多个 IP。", table: "DNS"))
        for h in hosts {
            try require(Self.domain(h.name) && h.name.contains(".") && !h.addresses.dnsWords.isEmpty &&
                h.addresses.dnsWords.allSatisfy(Self.ip), String(localized: "请填写完整域名和有效的 IPv4 或 IPv6 地址。", table: "DNS"))
        }
        try require(try JSONEncoder().encode(self).count < 512 * 1024, String(localized: "DNS 配置过大。", table: "DNS"))
    }
}

public struct DNSIssue: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
