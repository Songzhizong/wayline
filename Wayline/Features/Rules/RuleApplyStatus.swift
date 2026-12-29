import Foundation
import WaylineDomain

/// Saving a rule, installing the configuration and observing connections are separate events.
enum RuleApplyStatus: Equatable {
    case saved, applying, applied, stopped, paused, unknown
    case failed(String)

    var title: String {
        switch self {
        case .saved: String(localized: "修改已保存", table: "Rules")
        case .applying: String(localized: "修改已保存，正在应用配置", table: "Rules")
        case .applied: String(localized: "修改已应用", table: "Rules")
        case .stopped: String(localized: "修改已保存，本地代理未运行", table: "Rules")
        case .paused: String(localized: "修改已保存，分流规则已暂停", table: "Rules")
        case .unknown: String(localized: "修改已保存，无法确认配置是否已应用", table: "Rules")
        case .failed: String(localized: "修改已保存，最新配置未应用", table: "Rules")
        }
    }

    var temporary: Bool {
        switch self {
        case .applying, .failed, .unknown: false
        default: true
        }
    }

    func detail(for rule: PersonalRule?, group: PersonalRule?) -> String {
        switch self {
        case .failed(let reason): return reason
        case .paused: return String(localized: "恢复分流规则并应用配置后，新连接才会按规则匹配。", table: "Rules")
        case .stopped: return String(localized: "启动本地代理并应用配置后即可验证分流。", table: "Rules")
        case .unknown: return String(localized: "请在概览检查运行状态，再用新连接验证。", table: "Rules")
        case .applying: return String(localized: "配置应用后，新连接将按最新顺序匹配。", table: "Rules")
        case .saved, .applied:
            if let group, !group.enabled {
                return String(localized: "「\(group.name)」已停用，组内规则暂不参与分流。", table: "Rules")
            }
            if let rule, !rule.enabled {
                return String(localized: "「\(rule.name)」已停用，不参与新连接的分流。", table: "Rules")
            }
            return self == .saved ? String(localized: "当前为模拟预览，未接管网络。", table: "Rules") : Self.retryHint(for: rule)
        }
    }

    static func retryHint(for rule: PersonalRule?) -> String {
        if let rule, !rule.isGroup, !rule.supportsQuickBlock, rule.applications.count == 1,
           case .bundle(let path) = rule.applications[0], !rule.hasServices, rule.addresses.count == 1,
           let host = rule.addresses.first, !host.contains("*"), !host.hasPrefix("+."), !host.contains("/") {
            let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            return String(localized: "请回到 \(name) 重新访问 \(host)。已有连接可能继续使用原出口。", table: "Rules")
        }
        return String(localized: "新连接将按最新顺序匹配，已有连接可能继续使用原出口。", table: "Rules")
    }
}

extension OverviewModel {
    var ruleApplyStatus: RuleApplyStatus {
        if let issue = compositionIssue {
            return .failed(local?.configurationFailure ?? issue.message)
        }
        if let failure = local?.configurationFailure { return .failed(failure) }
        if personal.paused { return .paused }
        // A preview or a stopped proxy has no runtime acknowledgement.
        guard let local else { return .saved }
        if power.stopping { return .unknown }
        if local.applying { return .applying }
        if local.verifiedRevision != nil { return .applied }
        if local.status == nil, started == nil { return .stopped }
        return .unknown
    }
}
