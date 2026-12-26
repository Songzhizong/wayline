import Foundation

/// The part of a proxy draft relevant to binding sockets. Never includes authentication.
public struct ListenerPorts: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case mixed = "混合代理端口", http = "HTTP 独立端口", socks = "SOCKS5 独立端口"
    }

    public let allowLan: Bool
    public let ports: [Kind: ProxyPort]

    public init(_ settings: ProxySettings) {
        allowLan = settings.allowLan
        ports = [.mixed: settings.mixedPort, .http: settings.httpPort, .socks: settings.socksPort]
    }

    public var enabled: [Kind] { Kind.allCases.filter { ports[$0]?.enabled == true } }

    public func differsFrom(_ saved: Self) -> Bool {
        enabled != saved.enabled || (!enabled.isEmpty && allowLan != saved.allowLan)
            || enabled.contains { ports[$0] != saved.ports[$0] }
    }
}

public enum PortAvailability: Sendable, Equatable {
    case available, occupied, denied, unknown

    public var title: String {
        switch self {
        case .available: String(localized: "可用")
        case .occupied: String(localized: "已占用", table: "Settings")
        case .denied: String(localized: "不可用")
        case .unknown: String(localized: "未知")
        }
    }
}

/// Only emitted for EADDRINUSE from a real TCP or UDP listener.
public struct ListenerConflict: Error, Sendable {
    public let port: Int
    public init(port: Int) { self.port = port }
}

public struct PortReport: Sendable, Equatable {
    public let listeners: ListenerPorts
    public let results: [ListenerPorts.Kind: PortAvailability]
    public let suggestions: [ListenerPorts.Kind: Int]
    public let checkedAt: Date

    public init(listeners: ListenerPorts, results: [ListenerPorts.Kind: PortAvailability],
                suggestions: [ListenerPorts.Kind: Int], checkedAt: Date = .now) {
        self.checkedAt = checkedAt
        self.listeners = listeners
        self.results = results
        failedListener = nil
        self.suggestions = suggestions
    }

    // Core stops at the first bind failure. Other ports have no result.
    public let failedListener: ListenerPorts.Kind?

    public init?(listeners: ListenerPorts, conflict: ListenerConflict) {
        guard let kind = listeners.enabled.first(where: { listeners.ports[$0]?.port == conflict.port }) else { return nil }
        self.listeners = listeners
        failedListener = kind
        results = [kind: .occupied]
        suggestions = [:]
        checkedAt = .now
    }

    public var issues: [String] {
        (failedListener.map { [$0] } ?? listeners.enabled).compactMap { kind in
            guard let port = listeners.ports[kind] else { return nil }
            let label = NSLocalizedString(kind.rawValue, comment: "")
            switch results[kind] ?? .unknown {
            case .available: return nil
            case .occupied: return String(localized: "\(label) \(Int(port.port)) 已被占用", table: "Settings")
            case .denied: return String(localized: "\(label) \(Int(port.port)) 无法绑定，请检查系统权限", table: "Settings")
            case .unknown: return String(localized: "\(label) \(Int(port.port)) 检测失败，请重试", table: "Settings")
            }
        }
    }
}
