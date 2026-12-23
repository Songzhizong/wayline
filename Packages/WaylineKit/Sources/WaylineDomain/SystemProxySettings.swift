import Foundation

public struct SystemProxySettings: Codable, Equatable, Sendable {
    public enum ConflictPolicy: String, Codable, Sendable { case notify, relinquish }
    public var http = true
    public var https = true
    public var socks = false
    public var automatic = true
    public var serviceIDs: [String] = []
    public var reapplyOnChange = true
    public var conflictPolicy = ConflictPolicy.notify

    public init() {}

    public func protocolIssue(ports: ProxySettings) -> String? {
        if !http && !https && !socks { return String(localized: "请至少启用一种代理协议。", table: "Settings") }
        if (http || https) && ports.httpAddress == nil { return String(localized: "请先在本地代理中启用 HTTP 或混合端口。", table: "Settings") }
        if socks && ports.socksAddress == nil { return String(localized: "请先在本地代理中启用 SOCKS5 或混合端口。", table: "Settings") }
        return nil
    }

    public func issue(ports: ProxySettings) -> String? {
        if let issue = protocolIssue(ports: ports) { return issue }
        if !automatic && serviceIDs.isEmpty { return String(localized: "请选择至少一项网络服务。", table: "Settings") }
        return nil
    }
}
