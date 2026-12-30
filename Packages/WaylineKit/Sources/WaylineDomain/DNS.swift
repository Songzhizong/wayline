import WaylineNetworkValues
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
    private static func viaMain(_ id: String, _ name: String, _ address: String, _ bootstrap: String) -> Self {
        var server = Self(id, name, address, bootstrap)
        server.route = "main"
        return server
    }
    public static let presets = [
        viaMain("cloudflare","Cloudflare","https://cloudflare-dns.com/dns-query","1.1.1.1 1.0.0.1"),
        viaMain("google","Google","https://dns.google/dns-query","8.8.8.8 8.8.4.4"),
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

public typealias DNSNetwork = WaylineNetworkValues.DNSNetwork
public typealias DNSIssue = WaylineNetworkValues.DNSIssue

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
    public static func clean(_ domain: String) -> String { DNSName.clean(domain) }
    public static func contains(_ zone: String, _ name: String) -> Bool { DNSName.contains(zone, name) }
    public static func ip(_ value: String) -> Bool { DNSName.ip(value) }
    public static func domain(_ value: String) -> Bool { DNSName.domain(value) }
    public func server(_ id: String) -> DNSServer? { servers.first { $0.id == id } }
    public func isProtected(_ value: String, network: DNSNetwork) -> Bool {
        let name = Self.clean(value)
        return !name.contains(".") || (protected.dnsWords + learned + network.protected + Array(network.zones.keys)
            + local.dnsWords + ["local","localhost","lan","home.arpa","internal","invalid","onion","in-addr.arpa","ip6.arpa"]).contains { Self.contains($0, name) }
    }
    public func validate() throws {
        try validate(stored: false)
    }

    package enum LegacyAddress: Hashable {
        case server(id: String, transport: String, address: String)
        case pins(id: String, value: String)
        case bootstrap(String)
    }

    @discardableResult
    package func validate(stored: Bool) throws -> Set<LegacyAddress> {
        func require(_ ok: Bool, _ msg: String) throws { if !ok { throw DNSIssue(msg) } }
        try require(["system","core","off"].contains(scope) && ["smart","secure","custom"].contains(strategy), String(localized: "请选择有效的保护范围和策略。", table: "DNS"))
        try require((32...65536).contains(capacity) && (0...604800).contains(ttl) && (0...86400).contains(retention), String(localized: "缓存上限需在 32 到 65536 之间。", table: "DNS"))
        let bootstrapIPs = bootstrap.dnsWords
        // Older settings required global bootstrap. Keep them readable for repair,
        // without rewriting addresses or treating them as new input.
        var incompatible = Set<LegacyAddress>()
        func compatible(_ valid: Bool, _ field: LegacyAddress) -> Bool {
            if valid { return true }
            guard stored && !bootstrapIPs.isEmpty else { return false }
            incompatible.insert(field)
            return true
        }
        func coreLiteral(_ value: String) -> Bool {
            // Darwin accepts padded IPv4 octets (also in IPv6) and long IPv6
            // groups. Core dials the original literal with Go's net.ParseIP.
            return value.split(separator: ":").allSatisfy { group in
                if group.contains(".") {
                    return group.split(separator: ".").allSatisfy { octet in
                        octet == "0" || (octet.first != "0" && octet.allSatisfy(\.isNumber))
                    }
                }
                return group.count <= 4 && group.allSatisfy(\.isHexDigit)
            }
        }
        var needsBootstrap = false
        try require(vpnDNS.dnsWords.allSatisfy(Self.ip), String(localized: "VPN DNS 需要有效 IP。", table: "DNS"))
        try require((protected.dnsWords + learned + local.dnsWords).allSatisfy(Self.domain), String(localized: "请检查内网域名后缀。", table: "DNS"))
        try require(Set(servers.map(\.id)).count == servers.count && servers.count <= 128, String(localized: "服务器重复或过多。", table: "DNS"))
        for s in servers {
            try require(!s.name.trimmingCharacters(in: .whitespaces).isEmpty && !s.id.isEmpty && ["DoH","DoT","DoQ","TCP","UDP"].contains(s.transport), String(localized: "请检查服务器名称和协议。", table: "DNS"))
            let doh = s.transport == "DoH"
            let pins = s.bootstrap.dnsWords
            let formatted = Self.ip(s.address) && s.address.contains(":") ? "[\(s.address)]" : s.address
            guard let u = URLComponents(string: doh ? s.address : "dns://" + formatted),
                  let host = u.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
                  Self.ip(host) || Self.domain(host) && host.contains("."),
                  u.scheme == (doh ? "https" : "dns"), u.user == nil, u.password == nil,
                  u.query == nil, u.fragment == nil, (1...65535).contains(u.port ?? 53),
                  doh || u.path.isEmpty, pins.allSatisfy(Self.ip),
                  compatible(u.percentEncodedHost == u.host && (!Self.ip(host) || coreLiteral(host)),
                             .server(id: s.id, transport: s.transport, address: s.address)),
                  compatible(pins.allSatisfy(coreLiteral), .pins(id: s.id, value: s.bootstrap)) else {
                throw DNSIssue(String(localized: "请检查 \(s.name) 的服务地址和引导 IP。DoH 使用 HTTPS 地址，其他协议使用主机或 IP 和可选端口。", table: "DNS"))
            }
            if s.enabled && pins.isEmpty && !Self.ip(host) { needsBootstrap = true }
            try require(s.route == "direct" || !["UDP","DoQ"].contains(s.transport), String(localized: "UDP 与 DoQ 目前仅支持直连。", table: "DNS"))
        }
        try require((!needsBootstrap || !bootstrapIPs.isEmpty) && bootstrapIPs.allSatisfy(Self.ip) &&
            compatible(bootstrapIPs.allSatisfy(coreLiteral), .bootstrap(bootstrap)), String(localized: "引导 DNS 需要有效 IP。", table: "DNS"))
        let ids = primary + domestic + [node, direct, foreign, fallback] + rules.flatMap { [$0.server,$0.backup] }
        try require(ids.allSatisfy { $0.isEmpty || server($0) != nil }, String(localized: "服务器仍被策略或规则引用，请先调整引用。", table: "DNS"))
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
        return incompatible
    }
}
