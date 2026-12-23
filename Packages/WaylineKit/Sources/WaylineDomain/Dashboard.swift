public enum RoutingMode: String, Sendable, CaseIterable {
    case rule = "规则", global = "全局", direct = "直连"
}

public enum CaptureMode: String, Sendable, CaseIterable {
    case system = "系统代理", tun = "TUN"
}

public enum Policy: String, Sendable, CaseIterable {
    case primary = "默认代理", developer = "开发服务"
}

public struct AppRoute: Identifiable, Sendable {
    public let id: String
    public let app: String
    public let host: String
    public let policy: Policy?

    public init(id: String, app: String, host: String, policy: Policy?) {
        self.id = id
        self.app = app
        self.host = host
        self.policy = policy
    }

    public func target(for mode: RoutingMode) -> Policy? {
        switch mode {
        case .rule: policy
        case .global: .primary
        case .direct: nil
        }
    }
}

public struct DashboardData: Sendable {
    public let routes: [AppRoute]
    public let profiles: [String: [Policy: String]]
    public let groups: [String: [ProxyGroup]]
    public let address: String
    public let connections: Int
    public let traffic: @Sendable (Int) -> (down: Double, up: Double)

    public init(routes: [AppRoute], profiles: [String: [Policy: String]], address: String,
                groups: [String: [ProxyGroup]] = [:], connections: Int, traffic: @escaping @Sendable (Int) -> (Double, Double)) {
        self.groups = groups
        self.routes = routes
        self.profiles = profiles
        self.address = address
        self.connections = connections
        self.traffic = traffic
    }
}
