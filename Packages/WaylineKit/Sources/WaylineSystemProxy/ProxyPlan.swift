import Foundation
import WaylineDomain

/// The daemon accepts port numbers and scoped proxy preferences, never a host or credentials.
public struct ProxyPlan: Codable, Equatable, Sendable {
    public let http, https, socks: Int?
    public let services: [String]?
    public let exceptions: [String]
    public let simple, reapply: Bool

    public init(http: Int?, https: Int?, socks: Int?, services: [String]?, exceptions: [String], simple: Bool, reapply: Bool = true) {
        self.reapply = reapply
        self.http = http
        self.https = https
        self.socks = socks
        self.services = services
        self.exceptions = exceptions
        self.simple = simple
    }

    public enum Issue: LocalizedError {
        case authentication, listeners, invalid
        public var errorDescription: String? {
            switch self {
            case .authentication: String(localized: "系统代理无法自动提供本地认证信息。已保留认证，请使用仅本地代理。", table: "Runtime")
            case .listeners: String(localized: "实际监听端口与设置不符，请检查本地代理。", table: "Runtime")
            case .invalid: String(localized: "请检查系统代理协议、网络服务和绕过列表。", table: "Runtime")
            }
        }
    }

    public init(settings: AppSettings, live: ProxySettings) throws {
        guard live.credentialID == nil, settings.proxy.credentialID == nil else { throw Issue.authentication }
        let policy = settings.systemProxy
        guard !live.allowLan, !ListenerPorts(live).differsFrom(ListenerPorts(settings.proxy)),
              policy.issue(ports: live) == nil else { throw Issue.listeners }
        let web = live.listener(for: .http)?.port
        let socks = live.listener(for: .socks)?.port
        var entries = settings.bypass.bypassList
        if settings.bypass.bypassLAN {
            entries += ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "fc00::/7", "fe80::/10"]
        }
        self.init(http: policy.http ? web : nil, https: policy.https ? web : nil,
                  socks: policy.socks ? socks : nil, services: policy.automatic ? nil : policy.serviceIDs,
                  exceptions: try BypassSettings.parse(entries.joined(separator: "\n")),
                  simple: settings.bypass.excludeSimpleHostnames, reapply: policy.reapplyOnChange)
        try validate()
    }

    public func validate() throws {
        let ports = [http, https, socks].compactMap { $0 }
        guard !ports.isEmpty, ports.allSatisfy({ (1...65535).contains($0) }),
              exceptions.count <= 512, exceptions.allSatisfy({ $0.utf8.count <= 254 }),
              (try? BypassSettings.parse(exceptions.joined(separator: "\n"))) == exceptions else { throw Issue.invalid }
        if let services {
            guard (1...64).contains(services.count), Set(services).count == services.count,
                  services.allSatisfy({ UUID(uuidString: $0) != nil }) else { throw Issue.invalid }
        }
    }
}
