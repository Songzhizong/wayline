import Foundation

public struct ParameterIssue: LocalizedError, Equatable, Sendable, Identifiable {
    public enum Scope: Sendable { case all, system, tun, capture, preferences }
    public let id: SettingID
    public let message: String
    public let scope: Scope
    public var errorDescription: String? { message }

    public init(_ id: SettingID, _ message: String, _ scope: Scope) {
        self.id = id
        self.message = message
        self.scope = scope
    }

    public func blocks(_ target: CaptureMode?) -> Bool {
        switch scope {
        case .all: true
        case .system: target == .system
        case .tun: target == .tun
        case .capture: target != nil
        case .preferences: false
        }
    }
}

extension ProxySettings {
    public func problems(preserving saved: Self?) -> [(SettingID, ProxyError)] {
        var errors = [(SettingID, ProxyError)]()
        var used = [Int: Bool]()
        for (field, port, old) in [(SettingID.mixed, mixedPort, saved?.mixedPort),
                                   (.http, httpPort, saved?.httpPort), (.socks, socksPort, saved?.socksPort)] {
            if !(1...65535).contains(port.port), port != old {
                errors.append((field, .range))
            }
            if port.enabled {
                if let unchanged = used[port.port] {
                    if !unchanged || port != old { errors.append((field, .duplicate)) }
                } else { used[port.port] = port == old }
            }
        }
        if used.isEmpty {
            if allowLan && (saved?.hasListener != false || saved?.allowLan != true) {
                errors.append((.lan, .noListener))
            }
            if keepRunningWhenDisabled && (saved?.hasListener != false || saved?.keepRunningWhenDisabled != true) {
                errors.append((.keepLocal, .noRetainedPort))
            }
        }
        return errors
    }
}

extension AppSettings {
    /// Disk validity is independent of this machine's services, credentials and socket availability.
    /// A partial save may preserve an existing defect, never introduce or edit one.
    public func parameterIssues(preserving old: Self? = nil) -> [ParameterIssue] {
        var issues = proxy.problems(preserving: old?.proxy).map { ParameterIssue($0.0, $0.1.localizedDescription, .all) }
        if CaptureMode(rawValue: captureMode) == nil, old?.captureMode != captureMode {
            issues.append(.init(.capture, String(localized: "请选择有效的接管方式。", table: "Settings"), .capture))
        }
        let system = systemProxy
        if !system.http && !system.https && !system.socks,
           old?.systemProxy.http != false || old?.systemProxy.https != false || old?.systemProxy.socks != false {
            issues.append(.init(.system, String(localized: "请至少启用一种系统代理协议。", table: "Settings"), .system))
        }
        if !system.automatic && system.serviceIDs.isEmpty,
           old?.systemProxy.automatic != false || old?.systemProxy.serviceIDs.isEmpty != true {
            issues.append(.init(.services, String(localized: "请至少选择一项网络服务。", table: "Settings"), .system))
        }
        if bypass.bypassList != old?.bypass.bypassList {
            do { _ = try BypassSettings.parse(bypass.bypassList.joined(separator: "\n")) }
            catch { issues.append(.init(.bypass, error.localizedDescription, .capture)) }
        }
        if tun != old?.tun {
            let check = tun.checked(mtuText: String(tun.mtu), included: tun.routeAddress.joined(separator: "\n"),
                                    excluded: tun.routeExcludeAddress.joined(separator: "\n"), preserving: old?.tun)
            issues += check.issues.map { .init($0.field, $0.localizedDescription, .tun) }
        }
        if kernel != old?.kernel {
            let check = kernel.checked(force: kernel.sniffer.forceDomains.joined(separator: "\n"),
                                       skip: kernel.sniffer.skipDomains.joined(separator: "\n"), preserving: old?.kernel)
            issues += check.issues.map {
                let optional = $0.section == .testing || $0.section == .geography
                return .init($0.field, $0.localizedDescription, optional ? .preferences : .all)
            }
        }
        if !(1...365).contains(advanced.retentionDays), advanced.retentionDays != old?.advanced.retentionDays {
            issues.append(.init(.retention, String(localized: "日志保留时间应为 1 至 365 天。", table: "Settings"), .preferences))
        }
        if !(1...2048).contains(advanced.maxSizeMB), advanced.maxSizeMB != old?.advanced.maxSizeMB {
            issues.append(.init(.limit, String(localized: "日志大小上限应为 1 至 2048 MB。", table: "Settings"), .preferences))
        }
        return issues
    }
}
