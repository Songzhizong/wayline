import Foundation
import WaylineRuntimeAPI

extension CoreChecker.Report {
    /// Treat the wire response as untrusted. A missing or stale ordinal can
    /// identify a section, never a guessed row in another revision.
    func failure(for candidate: MihomoCompilation) -> CompilationDiagnostic {
        let generic = CompilationDiagnostic("invalid_configuration", RuntimeFailure.invalid.localizedDescription)
        guard !valid, let issue = diagnostics.first else { return generic }
        let location: RuleLocation
        switch (issue.section, issue.code) {
        case ("rules", "invalid_rule"), ("rules", "invalid_fallback"), ("rules", "offline_unsupported"):
            location = candidate.ruleLocation(issue)
        case ("sub-rules", "invalid_rule"), ("sub-rules", "subrule_cycle"), ("sub-rules", "offline_unsupported"):
            location = candidate.groupLocation(issue, groups: candidate.subrulePositions, kind: .subRule)
        case ("rule-providers", "provider_content"), ("rule-providers", "offline_unsupported"):
            location = candidate.groupLocation(issue, groups: candidate.providerPositions, kind: .ruleProvider)
        case ("proxies", "invalid_proxy"), ("proxies", "offline_unsupported"):
            guard let index = issue.index, candidate.proxyOrigins.indices.contains(index) else { return generic }
            return CompilationDiagnostic(issue.code, String(localized: "节点协议、参数或嵌套字段不受支持。", table: "Runtime"),
                                         resource: candidate.proxyOrigins[index], section: issue.section)
        case ("proxy-groups", _):
            return CompilationDiagnostic(issue.code, String(localized: "策略组类型、测速地址或参数不受支持。", table: "Runtime"),
                                         section: issue.section)
        case ("proxy-providers", _):
            return CompilationDiagnostic(issue.code, String(localized: "请检查代理集合的地址、文件路径和加载选项。", table: "Runtime"),
                                         section: issue.section)
        case (_, "invalid_country"):
            return CompilationDiagnostic("invalid_country", String(localized: "GeoIP 数据库未通过离线校验。", table: "Runtime"))
        default:
            return generic
        }
        let label = location.label
        let message = location.protection
            ? String(localized: "\(label)的拒绝保护未通过内核校验。", table: "Runtime")
            : String(localized: "\(label)未通过内核校验。", table: "Runtime")
        return CompilationDiagnostic(issue.code, message, index: location.index, location: location, section: issue.section)
    }
}

extension MihomoCompilation {
    func loadFailure(_ failure: RuleLoadError) -> CompilationDiagnostic {
        let issue = CoreChecker.Report.Issue(code: "rule_provider", section: "rule-providers", group: failure.group, index: nil)
        let location = groupLocation(issue, groups: providerPositions, kind: .ruleProvider)
        return CompilationDiagnostic(issue.code, location.label + " · " + Self.reason(failure.reason), location: location)
    }

    private static func reason(_ code: String) -> String {
        switch code {
        case "timeout": return String(localized: "规则集下载超时。", table: "Runtime")
        case "content": return String(localized: "内核无法解析规则集内容。", table: "Runtime")
        default:
            if let status = Int(code), (100...599).contains(status) { return "HTTP \(status)" }
            return String(localized: "无法加载配置所需的集合或规则集，请检查来源、权限和格式。", table: "Runtime")
        }
    }

    func ruleEvent(_ item: MihomoController.Event) -> CoreEvent? {
        guard item.code.hasPrefix("rule_"), let message = item.message else { return nil }
        let parts = message.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let group = Int(parts[0]), providerPositions.indices.contains(group) else { return nil }
        let issue = CoreChecker.Report.Issue(code: item.code, section: "rule-providers", group: group, index: nil)
        let label = groupLocation(issue, groups: providerPositions, kind: .ruleProvider).label
        let detail: String
        switch item.code {
        case "rule_fallback", "rule_failed":
            let state = item.code == "rule_fallback"
                ? String(localized: "已使用备用规则。", table: "Runtime")
                : String(localized: "更新失败，保留原有规则。", table: "Runtime")
            return CoreEvent(id: item.id, kind: .warning, message: label + " · " + state + " " + Self.reason(String(parts[1])))
        case "rule_cache": detail = String(localized: "已加载缓存", table: "Runtime")
        case "rule_http": detail = String(localized: "已加载下载内容", table: "Runtime")
        case "rule_file": detail = String(localized: "已加载本地文件", table: "Runtime")
        default: return nil
        }
        guard let count = Int(parts[1]), count >= 0 else { return nil }
        return CoreEvent(id: item.id, kind: .info, message: label + " · " + detail + " · " + String(localized: "\(count) 条规则", table: "Runtime"))
    }
}

private extension MihomoCompilation {
    func groupLocation(_ issue: CoreChecker.Report.Issue, groups: [RuleGroup], kind: RuleLocation.Kind) -> RuleLocation {
        guard let group = issue.group, groups.indices.contains(group) else { return .init(kind) }
        let origin = groups[group]
        guard let stamp = revision.sources[origin.source] else { return .init(kind) }
        let index = issue.index.flatMap { (0..<origin.count).contains($0) ? $0 : nil }
        return .init(kind, source: origin.source, version: stamp.version, revision: stamp.revision,
                     group: origin.index, index: index)
    }

    func ruleLocation(_ issue: CoreChecker.Report.Issue) -> RuleLocation {
        guard issue.group == nil, let index = issue.index, rules.indices.contains(index) else { return .init(.rules) }
        let origin = rules[index]
        switch origin {
        case .configuration(let id, let row), .configurationProtection(let id, let row):
            guard let stamp = revision.sources[id], sourcePositions.indices.contains(row) else { return .init(.rules) }
            let position = sourcePositions[row]
            let kind: RuleLocation.Kind
            switch position.origin {
            case .original, .fallback: kind = .original
            case .prepend: kind = .prepend
            case .append: kind = .append
            default: return .init(.rules)
            }
            return .init(kind, source: id, version: stamp.version, revision: stamp.revision,
                         index: position.offset, protection: origin == .configurationProtection(id, row))
        case .personal(let id), .otherTraffic(let id), .personalProtection(let id):
            return .init(.personal(id), version: revision.rules, protection: origin == .personalProtection(id))
        case .tunPreference(let setting, let row):
            return .init(.preference(setting), index: row)
        case .fallback, .fallbackProtection:
            return .init(.fallback, protection: origin == .fallbackProtection)
        case .subRule: return .init(.rules)
        }
    }
}

private extension RuleLocation {
    var label: String {
        switch kind {
        case .personal: return String(localized: "分流规则", table: "Runtime")
        case .preference: return String(localized: "TUN 直连偏好", table: "Runtime")
        case .fallback: return String(localized: "默认兜底规则", table: "Runtime")
        case .subRule, .ruleProvider:
            let section = kind == .subRule
                ? String(localized: "子规则", table: "Runtime")
                : String(localized: "规则集", table: "Runtime")
            guard let group else { return section }
            guard let index else { return String(localized: "\(section) #\(group + 1)", table: "Runtime") }
            return String(localized: "\(section) #\(group + 1) 第 \(index + 1) 条", table: "Runtime")
        case .prepend, .append, .original, .rules:
            let section = switch kind {
            case .prepend: String(localized: "前置规则", table: "Runtime")
            case .append: String(localized: "后置规则", table: "Runtime")
            case .original: String(localized: "原始规则", table: "Runtime")
            default: String(localized: "分流规则", table: "Runtime")
            }
            guard let index else { return section }
            return String(localized: "\(section)第 \(index + 1) 条", table: "Runtime")
        }
    }
}
