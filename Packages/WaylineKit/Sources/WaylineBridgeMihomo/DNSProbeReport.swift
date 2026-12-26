import Foundation

public struct DNSProbeReport: Decodable, Sendable {
    public let policy: Bool
    public let attempts: [DNSProbeAttempt]?
    public let https: DNSProbeAttempt?

    enum CodingKeys: String, CodingKey {
        case policy = "Policy", attempts = "Attempts", https = "HTTPS"
    }

    // Snapshot the applied labels before the probe. A later group selection or
    // profile change must not rename a connection that was already tested.
    public static func labels(routes: [String:String], outlets: [String:String],
                              chainHops: [String:[String]]) -> [String:String] {
        var result = [String:String]()
        for id in outlets.keys.sorted() {
            guard let runtime = routes[id], let title = outlets[id], result[runtime] == nil else { continue }
            let hops = chainHops[id]?.compactMap { outlets[$0] } ?? []
            result[runtime] = hops.count == 2 ? title + " (" + hops.joined(separator: " → ") + ")" : title
        }
        return result
    }
}

public struct DNSProbeAttempt: Decodable, Sendable {
    public let server, stage, failure: String
    public let code, ms: Int
    private let route: String
    private let chain: [String]?
    private let connected: Bool?

    enum CodingKeys: String, CodingKey {
        case server = "Server", route = "Route", chain = "Chain", stage = "Stage"
        case failure = "Failure", code = "Code", ms = "MS", connected = "Connected"
    }

    public var confirmed: Bool {
        if failure == "bootstrap" || failure == "route" || failure == "private" { return false }
        if failure == "unobserved" || connected == false { return false }
        if route == "direct" || route == "system" { return connected ?? failure.isEmpty }
        return chain?.isEmpty == false
    }

    public func path(labels: [String:String]) -> String {
        if route == "main" { return String(localized: "跟随主要出口") }
        if route == "direct" { return String(localized: "直连") }
        if route == "system" { return String(localized: "系统网络") }
        guard let chain, !chain.isEmpty else { return labels[route] ?? String(localized: "出口不可用") }
        // Mihomo reports the actual exit first, followed by the enclosing groups.
        return chain.reversed().map { key in
            if key == "DIRECT" { return String(localized: "直连") }
            return labels[key] ?? String(localized: "未知出口", table: "DNS")
        }.joined(separator: " → ")
    }

    public var failureTitle: String {
        Self.failureTitle(failure, code: code, stage: stage)
    }

    static func failureTitle(_ failure: String, code: Int, stage: String) -> String {
        let step = switch stage {
        case "query": String(localized: "DNS 查询", table: "DNS")
        case "tcp": String(localized: "TCP 连接", table: "DNS")
        case "proxy": String(localized: "代理拨号", table: "DNS")
        case "tls": String(localized: "TLS 握手", table: "DNS")
        case "quic": String(localized: "QUIC 握手", table: "DNS")
        case "body": String(localized: "读取响应", table: "DNS")
        case "vpn": String(localized: "VPN DNS 查询", table: "DNS")
        default: String(localized: "等待响应", table: "DNS")
        }
        switch failure {
        case "": return ""
        case "core": return String(localized: "无法连接本地代理内核", table: "DNS")
        case "route": return String(localized: "出口或服务器不可用", table: "DNS")
        case "bootstrap": return String(localized: "无法解析 DNS 服务器地址", table: "DNS")
        case "private": return String(localized: "没有可用的本地或专用 DNS", table: "DNS")
        case "cancelled": return String(localized: "本次查询已取消", table: "DNS")
        case "unobserved": return String(localized: "返回时尚无结果", table: "DNS")
        case "budget": return String(localized: "本轮 DNS 查询超时", table: "DNS")
        case "http": return "HTTP \(code)"
        case "content": return String(localized: "服务器未返回 DNS 格式的响应", table: "DNS")
        case "invalid": return String(localized: "DNS 响应无效或与查询不匹配", table: "DNS")
        case "truncated": return String(localized: "DNS 响应被截断", table: "DNS")
        case "rcode": return [1:"FORMERR", 2:"SERVFAIL", 4:"NOTIMP", 5:"REFUSED"][code] ?? "DNS RCODE \(code)"
        case "certificate": return String(localized: "TLS 证书验证失败", table: "DNS")
        case "timeout": return String(localized: "\(step)超时", table: "DNS")
        case "refused": return String(localized: "\(step)时连接被拒绝", table: "DNS")
        case "closed": return String(localized: "\(step)时连接中断", table: "DNS")
        case "unreachable": return String(localized: "\(step)时网络不可达", table: "DNS")
        default: return String(localized: "\(step)失败", table: "DNS")
        }
    }
}
