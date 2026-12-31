import Foundation
import WaylineNetworkValues

/// The daemon accepts port numbers and scoped proxy preferences, never a host or credentials.
public struct ProxyPlan: Codable, Equatable, Sendable {
    public let http, https, socks: Int?
    public let services: [String]?
    public let exceptions: [String]
    public let simple, reapply: Bool
    /// Pin recovery to the original primary when network reapplication is disabled.
    public var requiredPrimary: String?
    /// Request only. Consumed before the plan is persisted or reapplied.
    package var confirmation: UUID?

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

    public func validate() throws {
        let ports = [http, https, socks].compactMap { $0 }
        guard !ports.isEmpty, ports.allSatisfy({ (1...65535).contains($0) }),
              exceptions.count <= 512, exceptions.allSatisfy({ $0.utf8.count <= 254 }),
              (try? ProxyExceptions.parse(exceptions.joined(separator: "\n"))) == exceptions else { throw Issue.invalid }
        if let services {
            guard (1...64).contains(services.count), Set(services).count == services.count,
                  services.allSatisfy({ UUID(uuidString: $0) != nil }) else { throw Issue.invalid }
        }
    }
}
