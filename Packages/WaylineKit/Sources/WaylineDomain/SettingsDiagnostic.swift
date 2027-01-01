import Foundation

public struct SettingsDiagnostic: Identifiable, Equatable, Sendable {
    public enum Level: Int, Sendable, CaseIterable {
        case error, warning, info, passed
        public var title: String {
            switch self {
            case .error: String(localized: "错误")
            case .warning: String(localized: "警告")
            case .info: String(localized: "提示")
            case .passed: String(localized: "正常")
            }
        }
    }

    public enum Target: String, Sendable {
        case startup = "启动策略", ports = "本地端口", lan = "局域网访问"
        case system = "系统代理", services = "网络服务", bypass = "绕过列表"
        case routing = "TUN 路由", ipv6 = "TUN IPv6", tun = "TUN 高级设置"
        case connection = "内核连接", interface = "出口网卡", sniffing = "流量识别"
        case testing = "测速", geography = "地理数据库", recovery = "设置恢复"

        public var field: SettingID {
            switch self {
            case .startup: .startup
            case .ports: .ports
            case .lan: .auth
            case .system: .system
            case .services: .services
            case .bypass: .bypass
            case .routing: .detect
            case .ipv6: .ipv6
            case .tun: .included
            case .connection: .connection
            case .interface: .interface
            case .sniffing: .sniffer
            case .testing: .url
            case .geography: .geoUpdate
            case .recovery: .restore
            }
        }

        public var category: String {
            switch self {
            case .startup: "通用"
            case .ports, .lan: "本地代理"
            case .system, .services, .bypass, .routing, .ipv6, .tun: "网络接管"
            case .connection, .interface, .sniffing, .geography: "内核设置"
            case .testing: "测速与检测"
            case .recovery: "高级"
            }
        }
    }

    public enum Rule: String, Sendable {
        case storage = "设置文件", ports = "本地端口配置", binding = "TCP 端口占用", authentication = "局域网认证"
        case credentials = "局域网认证凭据"
        case protocols = "系统代理协议", listeners = "系统代理所需端口", services = "指定网络服务"
        case startup = "本地代理启动条件", bypass = "代理绕过列表", tun = "TUN 参数"
        case ipv6 = "IPv6 接管与内核", routes = "自动路由参数", ranges = "IPv6 接管网段"
        case excludedBypass = "TUN 路由排除与绕过列表"
        case detection = "出口网卡选择方式", interface = "指定出口网卡", kernel = "内核参数", global = "全局设置格式"
    }

    public let id: Rule
    public let level: Level
    public let detail: String
    public let targets: [Target]

    public let fields: [Target: SettingID]

    public func field(for target: Target) -> SettingID { fields[target] ?? target.field }

    public init(_ id: Rule, _ level: Level, _ detail: String, _ targets: [Target], fields: [Target: SettingID] = [:]) {
        self.fields = fields
        self.id = id
        self.level = level
        self.detail = detail
        self.targets = targets
    }
}
