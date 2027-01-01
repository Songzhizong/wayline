import Foundation

public struct AppSettings: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public var general = General()
    public var proxy = ProxySettings()
    public var bypass = BypassSettings()
    public var systemProxy = SystemProxySettings()
    public var tun = TUNSettings()
    public var kernel = KernelSettings()
    public var advanced = AdvancedSettings()
    public var services: [ServiceTarget]?
    public var serviceInterval: Int?
    public var checkOnRouteChange: Bool?
    public var appearance = Appearance()
    public var captureMode = CaptureMode.system.rawValue

    public mutating func migrateCapture() {
        // A legacy listener-only launch must never opt the user into automatic capture.
        if captureMode == "本地端口" {
            captureMode = CaptureMode.system.rawValue
            general.proxyStartup = .stopped
        }
    }

    public var requiresMixedPort: Bool {
        ((systemProxy.http || systemProxy.https) && proxy.httpAddress == nil)
            || (systemProxy.socks && proxy.socksAddress == nil)
    }

    public var suggestedMixedPort: Int {
        let occupied = [proxy.httpPort, proxy.socksPort].filter(\.enabled).map(\.port)
        if !occupied.contains(proxy.mixedPort.port) { return proxy.mixedPort.port }
        return (7890...7892).first { !occupied.contains($0) } ?? 7890
    }
    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        general = try values.decode(General.self, forKey: .general)
        proxy = try values.decode(ProxySettings.self, forKey: .proxy)
        systemProxy = try values.decode(SystemProxySettings.self, forKey: .systemProxy)
        // Previous settings and encrypted backups stored both fields under systemProxy.
        bypass = try values.decode(BypassSettings.self, forKey: values.contains(.bypass) ? .bypass : .systemProxy)
        // Prefer an explicit shared preference, including false, over the old TUN flag.
        enum LANKey: String, CodingKey { case bypassLAN }
        let shared = try values.nestedContainer(keyedBy: LANKey.self, forKey: values.contains(.bypass) ? .bypass : .systemProxy)
        if !shared.contains(.bypassLAN) {
            let legacy = try values.nestedContainer(keyedBy: LANKey.self, forKey: .tun)
            if legacy.contains(.bypassLAN) { bypass.bypassLAN = try legacy.decode(Bool.self, forKey: .bypassLAN) }
        }
        tun = try values.decode(TUNSettings.self, forKey: .tun)
        kernel = try values.decode(KernelSettings.self, forKey: .kernel)
        advanced = try values.decode(AdvancedSettings.self, forKey: .advanced)
        services = try values.decodeIfPresent([ServiceTarget].self, forKey: .services)
        serviceInterval = try values.decodeIfPresent(Int.self, forKey: .serviceInterval)
        checkOnRouteChange = try values.decodeIfPresent(Bool.self, forKey: .checkOnRouteChange)
        appearance = try values.decode(Appearance.self, forKey: .appearance)
        captureMode = try values.decode(String.self, forKey: .captureMode)
    }

    public struct General: Codable, Equatable, Sendable {
        public var launchAtLogin = false
        public var silentLaunch = false
        public var confirmQuit = true
        public enum DockIcon: String, Codable, CaseIterable, Sendable {
            case always, whenWindowOpen, never
        }

        public var dockIcon: DockIcon = .whenWindowOpen
        public enum ProxyStartup: String, Codable, CaseIterable, Sendable {
            case stopped, automatic, localOnly, restorePrevious
        }

        public var proxyStartup: ProxyStartup = .restorePrevious

        // Preserve source compatibility with the original two-state preference.
        public var autoStartProxy: Bool {
            get { proxyStartup == .automatic }
            set { proxyStartup = newValue ? .automatic : .stopped }
        }

        private enum Legacy: CodingKey { case autoStartProxy }

        public init() {}

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            launchAtLogin = try fields.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
            silentLaunch = try fields.decodeIfPresent(Bool.self, forKey: .silentLaunch) ?? false
            confirmQuit = try fields.decodeIfPresent(Bool.self, forKey: .confirmQuit) ?? true
            if fields.contains(.dockIcon) {
                dockIcon = (try? fields.decode(DockIcon.self, forKey: .dockIcon)) ?? .always
            }
            if fields.contains(.proxyStartup) {
                proxyStartup = try fields.decode(ProxyStartup.self, forKey: .proxyStartup)
            } else {
                let legacy = try decoder.container(keyedBy: Legacy.self)
                if let automatic = try legacy.decodeIfPresent(Bool.self, forKey: .autoStartProxy) {
                    autoStartProxy = automatic
                }
            }
        }
    }


}

/// Mock choices remain separate from real runtime snapshots.
public struct SessionState: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public enum ProxyState: String, Codable, Sendable { case stopped, localOnly, running, tun, systemAndTUN }
    // Absent on first launch and in portable backups.
    public var lastProxyState: ProxyState?
    public var dnsProtectionScope: String?
    public var cleanExit: Bool?
    public var mockProfile = "日常方案"
    public var mockMode = "规则"
    // Missing entry follows the primary outlet. Persist opaque IDs only.
    public var globalExits: [String: String]?
    // Preserve legacy favorites when reading and rewriting older sessions.
    public var mockGroupFavorites: [String: [String]]?
    public struct RecentChoice: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public let selectedAt: Date

        public init(id: String, selectedAt: Date) {
            self.id = id
            self.selectedAt = selectedAt
        }
    }
    public var recentChoices: [String: [String: [RecentChoice]]]?
    public var proxyListLayout: Bool?
    public var detectExitIP, hideExitIP: Bool?
    public var mockSelections: [String: [String: String]] = [:]
    public init() {}
}

public struct ProxyPort: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var port: Int
    public init(enabled: Bool, port: Int) {
        self.enabled = enabled
        self.port = port
    }
}

public struct ProxySettings: Codable, Equatable, Sendable {
    public var mixedPort = ProxyPort(enabled: true, port: 7890)
    public var httpPort = ProxyPort(enabled: false, port: 7891)
    public var socksPort = ProxyPort(enabled: false, port: 7892)
    public var allowLan = false
    public var keepRunningWhenDisabled = true
    /// Retain the saved login across LAN toggles, but never require it for local use.
    public var lanCredentialID: UUID? { allowLan ? credentialID : nil }
    public var hasListener: Bool { mixedPort.enabled || httpPort.enabled || socksPort.enabled }
    public var credentialID: UUID?
    public init() {}

    public func validate(preserving saved: Self? = nil) throws {
        if let error = problems(preserving: saved).first { throw error.1 }
    }

    public var httpAddress: String? { listener(for: .http).map { "127.0.0.1:\($0.port)" } }
    public var socksAddress: String? { listener(for: .socks).map { "127.0.0.1:\($0.port)" } }

    public static let unsetTerminalCommand = "unset http_proxy https_proxy all_proxy"

    public var terminalCommand: String? {
        var variables: [String] = []
        if let httpAddress {
            variables.append("http_proxy=http://\(httpAddress) https_proxy=http://\(httpAddress)")
        }
        if let socksAddress { variables.append("all_proxy=socks5h://\(socksAddress)") }
        return variables.isEmpty ? nil : "export " + variables.joined(separator: " ")
    }
}

public enum ProxyError: LocalizedError {
    case range, duplicate, noListener, noRetainedPort, invalidLogin, loginTooLong, unavailable
    public var errorDescription: String? {
        switch self {
        case .range: String(localized: "端口须为 1 至 65535 之间的整数。", table: "Settings")
        case .duplicate: String(localized: "已启用的端口不能重复。", table: "Settings")
        case .noRetainedPort: String(localized: "要在关闭后保留本地代理，请至少开启一个端口。", table: "Settings")
        case .noListener: String(localized: "允许局域网连接前，请先开启一个代理端口。", table: "Settings")
        case .loginTooLong: String(localized: "用户名和密码各自不能超过 255 个 UTF-8 字节。", table: "Settings")
        case .invalidLogin: String(localized: "请输入用户名和密码，用户名不能含冒号，凭据不能含换行。", table: "Settings")
        case .unavailable: String(localized: "无法访问局域网认证信息，请检查凭据文件权限。", table: "Settings")
        }
    }
}

public struct ProxyLogin: Codable, Equatable, Sendable {
    public let username: String
    public let password: String

    public static func exceedsLimit(username: String, password: String) -> Bool {
        username.trimmingCharacters(in: .whitespaces).utf8.count > 255 || password.utf8.count > 255
    }

    public init(username: String, password: String) throws {
        let name = username.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains(":"), !password.isEmpty,
              (name + password).rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ProxyError.invalidLogin
        }
        guard !Self.exceedsLimit(username: name, password: password) else { throw ProxyError.loginTooLong }
        self.username = name
        self.password = password
    }
}
