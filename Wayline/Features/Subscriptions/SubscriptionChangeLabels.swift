import SwiftUI
import WaylineDomain
import WaylineApplication

extension SubscriptionChange.Action {
    var title: String {
        switch self {
        case .added: String(localized: "新增", table: "Subscriptions")
        case .removed: String(localized: "移除", table: "Subscriptions")
        case .modified: String(localized: "修改", table: "Subscriptions")
        case .moved: String(localized: "顺序调整", table: "Subscriptions")
        }
    }
    var color: Color {
        switch self {
        case .added: .green
        case .removed: .red
        case .modified: .orange
        case .moved: .blue
        }
    }
    func amount(_ number: Int) -> String {
        guard number > 0 else { return "—" }
        return (self == .added ? "+" : self == .removed ? "−" : "") + number.formatted()
    }
}

extension SubscriptionImpact.Severity {
    var title: String {
        switch self {
        case .action: String(localized: "需要处理", table: "Subscriptions")
        case .attention: String(localized: "需要关注", table: "Subscriptions")
        case .information: String(localized: "信息变化", table: "Subscriptions")
        }
    }
    var color: Color {
        switch self {
        case .action: .red
        case .attention: .orange
        case .information: .blue
        }
    }
    var symbol: String {
        switch self {
        case .action: "exclamationmark.circle.fill"
        case .attention: "exclamationmark.triangle.fill"
        case .information: "info.circle.fill"
        }
    }
}

extension SubscriptionImpact.Kind {
    var title: String {
        switch self {
        case .rule: String(localized: "分流规则", table: "Subscriptions")
        case .ruleGroup: String(localized: "规则组", table: "Subscriptions")
        case .chain: String(localized: "代理链", table: "Subscriptions")
        case .link: String(localized: "个人代理", table: "Subscriptions")
        case .group: String(localized: "个人策略组", table: "Subscriptions")
        case .membership: String(localized: "成员调整", table: "Subscriptions")
        case .favorite: String(localized: "收藏节点", table: "Subscriptions")
        case .source: String(localized: "配置来源", table: "Subscriptions")
        case .global: String(localized: "全局出口", table: "Subscriptions")
        }
    }
    // Keep compact impact summaries quiet. Dependency paths use the full object artwork.
    var symbol: String {
        switch self {
        case .rule: "list.bullet"
        case .ruleGroup: "folder"
        case .chain: "link"
        case .link: "server.rack"
        case .group, .membership: "square.3.layers.3d"
        case .favorite: "star.fill"
        case .source: "tray.full"
        case .global: "globe"
        }
    }

    var glyph: RoutingGlyph {
        switch self {
        case .rule: .rule
        case .ruleGroup: .ruleGroup
        case .chain, .link, .favorite: .system(symbol)
        case .group, .membership: .group
        case .source: .sources
        case .global: .globe
        }
    }
}

extension SubscriptionImpact.Status {
    var title: String {
        switch self {
        case .broken: String(localized: "仍需处理", table: "Subscriptions")
        case .attention: SubscriptionImpact.Severity.attention.title
        case .inactive: String(localized: "当前未参与使用", table: "Subscriptions")
        case .resolved: String(localized: "已解决", table: "Subscriptions")
        case .restored: String(localized: "已恢复", table: "Subscriptions")
        case .unknown: String(localized: "待验证", table: "Subscriptions")
        case .information: SubscriptionImpact.Severity.information.title
        }
    }
    var color: Color {
        switch self {
        case .broken: .red
        case .attention: .orange
        case .resolved, .restored: .green
        default: .secondary
        }
    }
}

extension SubscriptionImpact {
    var title: String { subject.name.isEmpty ? subject.kind?.title ?? "—" : subject.name }
    var message: String {
        switch reason {
        case .missing:
            if let activeRules { return String(localized: "共享出口失效，影响 \(activeRules) 条启用的规则", table: "Subscriptions") }
            return String(localized: "固定引用已失效", table: "Subscriptions")
        case .empty: return String(localized: "策略组或成员不可用", table: "Subscriptions")
        case .favorite: return String(localized: "收藏节点已被移除", table: "Subscriptions")
        case .fewer:
            if let remaining { return String(localized: "成员减少，剩余 \(remaining) 个", table: "Subscriptions") }
            return String(localized: "部分引用已移除", table: "Subscriptions")
        case .blocked: return String(localized: "合并已暂停", table: "Subscriptions")
        case .changed: return String(localized: "引用的资源发生变化", table: "Subscriptions")
        case .unverified: return String(localized: "集合或筛选条件待验证", table: "Subscriptions")
        case .restored: return Status.restored.title
        case .inactive: return String(localized: "引用有变化，更新时未启用", table: "Subscriptions")
        }
    }
    var searchText: String {
        ([title, message, severity.title, subject.kind?.title ?? ""] + path.map(\.name)).joined(separator: " ")
    }
}

extension SubscriptionChange.Field {
    var label: String {
        let key = name.prefix { $0 != " " }
        let title = switch key {
        case "type": String(localized: "类型", table: "Subscriptions")
        case "match": String(localized: "匹配条件", table: "Subscriptions")
        case "target": String(localized: "规则目标", table: "Subscriptions")
        case "proxies": String(localized: "成员", table: "Subscriptions")
        case "use": String(localized: "引用的节点集合", table: "Subscriptions")
        case "payload": String(localized: "集合内容", table: "Subscriptions")
        case "port": String(localized: "端口", table: "Subscriptions")
        case "interval": String(localized: "更新间隔", table: "Subscriptions")
        case "server": String(localized: "服务器", table: "Subscriptions")
        case "password": String(localized: "密码", table: "Subscriptions")
        case "url": String(localized: "地址", table: "Subscriptions")
        case "tolerance": String(localized: "延迟容差", table: "Subscriptions")
        case "lazy": String(localized: "仅在使用时检测", table: "Subscriptions")
        case "timeout": String(localized: "超时时间")
        case "network": String(localized: "传输方式", table: "Subscriptions")
        case "behavior": String(localized: "行为类型", table: "Subscriptions")
        case "format": String(localized: "格式", table: "Subscriptions")
        case "previous": String(localized: "上一条规则", table: "Subscriptions")
        case "next": String(localized: "下一条规则", table: "Subscriptions")
        case "…": String(localized: "其他参数", table: "Subscriptions")
        default: String(key)
        }
        return title + name.dropFirst(key.count)
    }
}

extension SubscriptionChange.Item {
    var summary: String {
        let changes = fields.filter { $0.changed && !$0.name.contains(" ") }
        if let target = changes.first(where: { $0.name == "target" }), let from = target.before, let to = target.after {
            return from + " → " + to
        }
        if before == nil || after == nil {
            let details = changes.compactMap { field -> String? in
                guard ["port", "target", "proxies", "use", "payload", "behavior", "format"].contains(field.name),
                      let value = field.before ?? field.after else { return nil }
                return field.label + " " + value
            }
            return details.isEmpty ? position : details.joined(separator: " · ")
        }
        if let list = memberships?.first, !list.edits.isEmpty {
            let counts = Dictionary(grouping: list.edits, by: \.action)
            let parts = SubscriptionChange.Action.allCases.compactMap { action in
                counts[action].map { action.title + " " + $0.count.formatted() }
            }
            return (list.key == "use" ? ResourceKind.proxyProviders.itemTitle : String(localized: "成员", table: "Subscriptions")) +
                " " + parts.joined(separator: " · ") + (list.total > list.edits.count ? " …" : "")
        }
        if let field = changes.first(where: { $0.name != "type" && $0.before != nil && $0.after != nil }),
           let old = field.before, let new = field.after, old != new {
            return field.label + " " + old + " → " + new + (changes.count > 1 ? "  +\(changes.count - 1)" : "")
        }
        if changes.isEmpty { return position }
        return changes.map(\.label).prefix(4).joined(separator: " · ")
    }
    func match(_ search: SubscriptionSearch, kind: ResourceKind) -> String? {
        var parts = [name, type, kind.itemTitle] + actions.map(\.title)
        for field in fields where field.changed {
            parts += [field.name, field.label, field.before ?? "", field.after ?? ""]
        }
        let base = parts.joined(separator: " ")
        if search.matches(base) { return name + " · " + actions.map(\.title).joined(separator: " · ") }
        // A removed member must not match a different member’s addition in the same group.
        for list in memberships ?? [] {
            for edit in list.edits {
                let member = edit.name + " · " + edit.action.title
                if search.matches([base, member, edit.type ?? ""].joined(separator: " ")) {
                    return name + " · " + member
                }
            }
        }
        return nil
    }
}

extension Subscription.Update.Method {
    var title: String {
        switch self {
        case .restoration: String(localized: "版本恢复", table: "Subscriptions")
        case .replacement: String(localized: "替换订阅地址", table: "Subscriptions")
        case .file: String(localized: "文件导入", table: "Subscriptions")
        case .automatic: String(localized: "自动更新")
        case .manual: String(localized: "手动更新", table: "Subscriptions")
        }
    }
}

extension Subscription.Update.Outcome {
    var title: String {
        switch self {
        case .downloaded: String(localized: "已更新", table: "Subscriptions")
        case .failed: String(localized: "更新失败", table: "Subscriptions")
        case .timeout: String(localized: "超时")
        case .unchanged: String(localized: "无变化")
        }
    }
}

extension Subscription.Update {
    func method(local: Bool) -> String { method(isLocal: local).title }
    var resultLabel: String { outcome.title }
}

struct SubscriptionSearch {
    let words: [String]
    init(_ text: String) { words = text.split(whereSeparator: \.isWhitespace).map(String.init) }
    func matches(_ text: String) -> Bool { words.allSatisfy { text.localizedCaseInsensitiveContains($0) } }
}

struct SubscriptionReview: Identifiable {
    var id: UUID { event.id }
    let event: Subscription.Update
    var impacts = false
    var kind: ResourceKind?
    var action: SubscriptionChange.Action?
    var selected: String?
    var preview = false
}
