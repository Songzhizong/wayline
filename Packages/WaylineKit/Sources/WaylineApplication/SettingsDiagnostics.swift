import Foundation
import WaylineDomain

/// Snapshot the relevant drafts independently. One malformed field must not suppress unrelated checks.
public struct DiagnosticInput: Equatable, Sendable {
    public enum Scope: Hashable, Sendable {
        case saved, page(SettingsDrafts.Page), combined
        func uses(_ page: SettingsDrafts.Page) -> Bool { self == .combined || self == .page(page) }
    }

    public let scope: Scope
    public let settings: AppSettings
    public let listeners: ListenerPorts?
    public let credentialStatus: CredentialStatus
    public let pendingLogin: Bool
    public let unavailable: Bool
    public let requiresSystem: Bool
    public let serviceIDs: Set<String>?
    public let interfaces: Set<String>?
    // Keep the committed baseline separate, even when a draft temporarily masks a saved change.
    fileprivate let baseline: AppSettings
    fileprivate let draftPages: [SettingsDrafts.Page]
    fileprivate let proxyIssue: String?
    fileprivate let bypassIssue: String?
    fileprivate let tunIssue: String?
    fileprivate let kernelIssue: String?
    fileprivate let kernelTarget: SettingsDiagnostic.Target
    fileprivate let invalidFields: [SettingsDiagnostic.Rule: SettingID]
    fileprivate let editingSystem: Bool

    public var ipv6Enabled: Bool {
        settings.tun.ipv6 == .enabled || (settings.tun.ipv6 == .inherit && settings.kernel.ipv6)
    }

    /// Address data stays local to the settings inspector, outside diagnostic rows.
    public func bypassCoverageDetails() -> BypassCoverage? {
        coverage(includeMatches: true)
    }

    private func coverage(includeMatches: Bool) -> BypassCoverage? {
        let tun = settings.tun
        guard !unavailable, tunIssue == nil, bypassIssue == nil, tun.autoRoute,
              !tun.routeExcludeAddress.isEmpty else { return nil }
        let result = BypassCoverage(entries: settings.bypass.bypassList, excluded: tun.routeExcludeAddress,
                                    ipv6Enabled: ipv6Enabled, includeMatches: includeMatches)
        return result.detail == nil ? nil : result
    }

    public func evaluate(ports: PortReport? = nil) -> [SettingsDiagnostic] {
        typealias Item = SettingsDiagnostic
        var rows = [Item]()
        func check(_ rule: Item.Rule, _ targets: [Item.Target], _ detail: String? = nil,
                   _ level: Item.Level = .error) {
            var fields = [Item.Target: SettingID]()
            if let first = targets.first, let field = invalidFields[rule] { fields[first] = field }
            if rule == .excludedBypass { fields[.tun] = .excluded }
            if rule == .routes { fields[.routing] = .autoRoute }
            if rule == .binding, let ports,
               let kind = ports.listeners.enabled.first(where: { ports.results[$0] != .available }) {
                fields[.ports] = switch kind {
                case .mixed: .mixed
                case .http: .http
                case .socks: .socks
                }
            }
            rows.append(Item(rule, detail == nil ? .passed : level, detail ?? "", targets, fields: fields))
        }
        if unavailable {
            return [Item(.storage, .error, String(localized: "设置文件读取失败，已跳过其余检查。", table: "Settings"), [.recovery])]
        }
        check(.storage, [.recovery])
        let system = settings.systemProxy
        let kernel = settings.kernel
        let tun = settings.tun
        let policy = settings.general.proxyStartup
        let startsSystem = policy == .automatic && settings.captureMode == CaptureMode.system.rawValue
        check(.ports, [.ports], proxyIssue)
        if listeners == nil {
            check(.binding, [.ports], String(localized: "端口参数无效，无法判断 TCP 占用。", table: "Settings"), .info)
        } else if let ports, ports.listeners == listeners, !ports.listeners.enabled.isEmpty {
            check(.binding, [.ports, .system], ports.issues.isEmpty ? nil :
                    ports.issues.joined(separator: "、") + String(localized: "。处理后才能启动。", table: "Settings"))
        }
        if settings.proxy.allowLan && pendingLogin {
            check(.credentials, [.lan], String(localized: "草稿中的代理凭据尚未保存到本机，保存后才能验证。", table: "Settings"), .info)
        } else if settings.proxy.allowLan && credentialStatus != .disabled {
            let level: Item.Level = switch credentialStatus {
            case .unchecked: .info
            case .failed(.unavailable): .warning
            default: .error
            }
            check(.credentials, [.lan], credentialStatus.problem, level)
        }
        if settings.proxy.allowLan && !pendingLogin && credentialStatus == .disabled {
            check(.authentication, [.lan], String(localized: "未设置局域网认证，请仅在可信网络中共享。", table: "Settings"), .warning)
        }
        if policy == .localOnly {
            check(.startup, [.startup, .ports], listeners == nil ? String(localized: "端口参数无效，无法判断启动条件。", table: "Settings") :
                settings.proxy.hasListener ? nil : String(localized: "没有已启用的端口，下次无法启动本地代理。", table: "Settings"), listeners == nil ? .info : .warning)
        }
        let protocols = system.http || system.https || system.socks
        check(.protocols, [.system], protocols ? nil : String(localized: "请至少启用一种系统代理协议。", table: "Settings"))
        if protocols {
            let targets: [Item.Target] = startsSystem ? [.ports, .system, .startup] : [.ports, .system]
            if listeners == nil {
                check(.listeners, targets, String(localized: "本地端口参数无效，无法检查协议依赖。", table: "Settings"), .info)
            } else {
                var missing = [String]()
                if (system.http || system.https) && settings.proxy.httpAddress == nil { missing.append("HTTP") }
                if system.socks && settings.proxy.socksAddress == nil { missing.append("SOCKS5") }
                let reason = String(localized: "系统代理缺少 \(missing.formatted(.list(type: .and))) 对应的独立端口或混合端口。", table: "Settings")
                let impact = requiresSystem ? String(localized: "当前接管期间无法保存此组合。", table: "Settings") :
                    startsSystem ? String(localized: "下次自动启动时需要先处理端口。", table: "Settings") : String(localized: "启动系统代理前需补齐。", table: "Settings")
                check(.listeners, targets, missing.isEmpty ? nil : reason + impact,
                      requiresSystem || editingSystem ? .error : .warning)
            }
        }
        if !system.automatic {
            let ids = Set(system.serviceIDs)
            if ids.isEmpty { check(.services, [.services], String(localized: "请至少选择一项网络服务。", table: "Settings")) }
            else if let serviceIDs {
                let missing = ids.subtracting(serviceIDs).count
                let all = missing == ids.count
                check(.services, [.services], missing == 0 ? nil : all ? String(localized: "所有已选网络服务均未找到，请刷新或重新选择。", table: "Settings") :
                        String(localized: "有 \(missing) 项已选网络服务未找到，已保留原选择。", table: "Settings"), all ? .error : .warning)
            } else {
                check(.services, [.services], String(localized: "无法读取网络服务，暂时无法确认已选服务。", table: "Settings"), .warning)
            }
        }
        check(.bypass, [.bypass], bypassIssue)
        check(.tun, [.tun], tunIssue)
        check(.kernel, [kernelTarget], kernelIssue)
        check(.ipv6, [.ipv6, .connection], tun.ipv6 == .enabled && !kernel.ipv6 ?
              String(localized: "TUN 已明确开启 IPv6 接管，内核 IPv6 已关闭，可能影响 IPv6 流量处理。", table: "Settings") : nil, .warning)
        if tunIssue == nil {
            if !tun.autoRoute && (tun.strictRoute || !tun.routeAddress.isEmpty || !tun.routeExcludeAddress.isEmpty) {
                check(.routes, [.routing, .tun], String(localized: "自动路由已关闭。包含、排除网段和严格路由偏好已保留，开启后才用于自动路由。", table: "Settings"), .info)
            }
            if let detail = coverage(includeMatches: false)?.detail {
                check(.excludedBypass, [.tun, .bypass], detail, .info)
            }
            if !ipv6Enabled && tun.routeAddress.contains(where: { $0.contains(":") }) {
                check(.ranges, [.tun, .ipv6], String(localized: "IPv6 接管已关闭，包含接管网段中仍有 IPv6 网段。请确认是否需要保留。", table: "Settings"), .info)
            }
        } else {
            check(.ranges, [.tun], String(localized: "TUN 参数无效，暂时无法检查网段关系。", table: "Settings"), .info)
        }
        let fixed = !kernel.interfaceName.isEmpty
        if fixed {
            check(.detection, [.routing, .interface], String(localized: "已固定出口网卡 \(kernel.interfaceName)。启动 TUN 前，请将出口网卡改为「自动选择」。", table: "Settings"), .info)
        } else if !tun.autoDetectInterface {
            check(.detection, [.routing, .interface], String(localized: "TUN 自动检测已关闭，内核也未指定固定出口网卡。", table: "Settings"), .info)
        }
        if fixed {
            if let interfaces {
                check(.interface, [.interface], interfaces.contains(kernel.interfaceName) ? nil :
                      String(localized: "当前未找到出口网卡 \(kernel.interfaceName)，请检查连接或改为自动。", table: "Settings"), .warning)
            } else {
                check(.interface, [.interface], String(localized: "无法读取网卡列表，请刷新后重试。", table: "Settings"), .warning)
            }
        }
        check(.global, [.recovery], settings.schemaVersion == 1 && settings.advanced.isValid &&
              CaptureMode(rawValue: settings.captureMode) != nil ? nil : String(localized: "设置版本、日志或接管方式参数无效。", table: "Settings"))
        return rows.sorted { $0.level.rawValue < $1.level.rawValue }
    }
}

extension SettingsDrafts {
    public func diagnosticInput(_ scope: DiagnosticInput.Scope) -> DiagnosticInput {
        diagnosticInput(scope, captureSource: nil, kernelSource: nil)
    }

    // Display scopes may share already checked lists. Explicit checks always parse fresh.
    func diagnosticInput(_ scope: DiagnosticInput.Scope, captureSource: DiagnosticInput?,
                         kernelSource: DiagnosticInput?) -> DiagnosticInput {
        var value = store.settings
        var invalidFields = [SettingsDiagnostic.Rule: SettingID]()
        if let global = store.issues.first(where: { [.capture, .retention, .limit].contains($0.id) }) {
            invalidFields[.global] = global.id
        }
        var proxyIssue: String?
        var bypassIssue: String?
        var tunIssue: String?
        var kernelIssue: String?
        var kernelTarget = SettingsDiagnostic.Target.connection
        if scope.uses(.proxy) {
            value.proxy.allowLan = proxy.allowLan
            do { value.proxy = try proxy.candidate() } catch {
                proxyIssue = error.localizedDescription
                invalidFields[.ports] = proxy.invalidPort()
            }
        } else {
            do { try value.proxy.validate() } catch {
                proxyIssue = error.localizedDescription
                invalidFields[.ports] = store.issues.first { [.mixed, .http, .socks, .lan, .keepLocal].contains($0.id) }?.id
            }
        }
        let editing = scope.uses(.capture)
        if editing {
            value.systemProxy = capture.system.draft
            value.tun = capture.tun.draft
            value.bypass.bypassLAN = capture.bypassLAN
            value.bypass.excludeSimpleHostnames = capture.excludeSimpleHostnames
        }
        if let source = captureSource,
           source.baseline.bypass == store.settings.bypass && source.baseline.tun == store.settings.tun {
            value.bypass = source.settings.bypass
            value.tun = source.settings.tun
            bypassIssue = source.bypassIssue
            tunIssue = source.tunIssue
            invalidFields[.tun] = source.invalidFields[.tun]
        } else {
            let list = editing ? capture.text : value.bypass.bypassList.joined(separator: "\n")
            do { value.bypass.bypassList = try BypassSettings.parse(list) }
            catch { bypassIssue = error.localizedDescription }
            do {
                let tun = value.tun
                value.tun = try editing ? capture.tun.validated() :
                    tun.validated(mtuText: String(tun.mtu), included: tun.routeAddress.joined(separator: "\n"),
                                  excluded: tun.routeExcludeAddress.joined(separator: "\n"))
            } catch {
                tunIssue = error.localizedDescription
                invalidFields[.tun] = (error as? TUNSettings.Issue)?.field
            }
        }
        if !scope.uses(.testing), let source = kernelSource, source.baseline.kernel == store.settings.kernel {
            value.kernel = source.settings.kernel
            kernelIssue = source.kernelIssue
            kernelTarget = source.kernelTarget
            invalidFields[.kernel] = source.invalidFields[.kernel]
        } else {
            if scope.uses(.core) { value.kernel = kernel.coreDraft() }
            if scope.uses(.testing) { value.kernel.speedTest = kernel.draft.speedTest }
            do {
                let k = value.kernel
                value.kernel = try scope.uses(.core) ? k.validated(force: kernel.force, skip: kernel.skip) :
                    k.validated(force: k.sniffer.forceDomains.joined(separator: "\n"),
                                skip: k.sniffer.skipDomains.joined(separator: "\n"))
            } catch {
                kernelIssue = error.localizedDescription
                invalidFields[.kernel] = (error as? KernelSettings.Issue)?.field
                switch (error as? KernelSettings.Issue)?.section {
                case .sniffing: kernelTarget = .sniffing
                case .testing: kernelTarget = .testing
                case .geography: kernelTarget = .geography
                default: break
                }
            }
        }
        return DiagnosticInput(scope: scope, settings: value, listeners: proxyIssue == nil ? ListenerPorts(value.proxy) : nil,
            credentialStatus: scope.uses(.proxy) && !proxy.hasLogin ? .disabled : store.credentialStatus,
            pendingLogin: scope.uses(.proxy) && proxy.newLogin != nil,
            unavailable: store.loadError != nil, requiresSystem: store.needsSystemListeners,
            serviceIDs: capture.system.serviceIDs, interfaces: kernel.interfaceNames,
            baseline: store.settings, draftPages: scope == .combined ? changed : [], proxyIssue: proxyIssue,
            bypassIssue: bypassIssue, tunIssue: tunIssue, kernelIssue: kernelIssue, kernelTarget: kernelTarget,
            invalidFields: invalidFields, editingSystem: editing && capture.system.changed)
    }
}

public struct SettingsReport: Sendable {
    public let date: Date
    public let input: DiagnosticInput
    public let ports: PortReport?

    public func portsChanged(comparedWith latest: PortReport?) -> Bool {
        guard let ports, let latest, ports.listeners == latest.listeners else { return false }
        return ports.results != latest.results
    }

    public let rows: [SettingsDiagnostic]
    public let parameterIssues: [ParameterIssue]
    public let engine: String

    public init(input: DiagnosticInput, ports: PortReport?, engine: String, date: Date = .now) {
        self.input = input
        self.ports = ports
        self.date = date
        self.engine = engine
        rows = input.evaluate(ports: ports)
        parameterIssues = input.unavailable ? [] : input.settings.parameterIssues()
    }

    public var summary: String {
        SettingsDiagnostic.Level.allCases.map { level in
            String(localized: "\(rows.filter { $0.level == level }.count) 项\(level.title)", table: "Settings")
        }.joined(separator: "    ")
    }

    public static let limitations = String(localized: "端口状态仅反映检查时的情况，启动前会重新检测。未执行内核校验、DNS 解析或实际网络连通性测试。", table: "Settings")

    // Only export known labels and safe suggestions. Validator messages can contain user input.
    public var redacted: String {
        let mode = CaptureMode(rawValue: input.settings.captureMode).map { NSLocalizedString($0.rawValue, comment: "") } ?? String(localized: "未知")
        var lines = [String(localized: "Wayline · 设置诊断", table: "Settings"), date.formatted(), engine + " · " + mode,
                     input.scope == .combined ? String(localized: "包含未保存更改") : String(localized: "已保存设置"), summary]
        for row in rows {
            var line = "\(row.level.title) · \(NSLocalizedString(row.id.rawValue, comment: ""))"
            if row.level != .passed {
                switch row.id {
                case .kernel, .bypass, .tun, .interface, .detection, .binding:
                    let targets = row.targets.map { NSLocalizedString($0.rawValue, comment: "") }.formatted(.list(type: .and))
                    line += "  " + String(localized: "请检查\(targets)", table: "Settings")
                default: line += "　" + row.detail
                }
            }
            lines.append(line)
        }
        return (lines + [Self.limitations]).joined(separator: "\n")
    }
}
