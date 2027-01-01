import SwiftUI
import WaylineApplication
import WaylineDomain

enum SearchTarget: Hashable {
    case page(Destination), setting(SettingID), subscription(UUID)
    case resource(UUID, String), group(String), node(String)
    case rule(UUID), service(String), guide

    var page: Destination {
        switch self {
        case .page(let page): page
        case .setting, .guide: .settings
        case .subscription, .resource: .subscriptions
        case .group, .node: .proxies
        case .rule, .service: .rules
        }
    }
}

struct SearchResult: Identifiable {
    enum Section: Int {
        case pages, settings, subscriptions, resources, services, relatedSettings
    }

    let id: SearchTarget
    let title: String
    let detail: String
    let section: Section
    let rank: GlobalSearchQuery.Match
    var node: ProxyNode?

    @MainActor static func results(_ text: String, session: AppSession) -> [Self] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let query = GlobalSearchQuery(term)
        let model = session.overview
        let store = session.subscriptions
        var rows = [Self]()
        func add(_ section: Section, _ target: SearchTarget, _ name: String, _ detail: String,
                 node: ProxyNode? = nil, fallback: @autoclosure () -> GlobalSearchQuery.Match? = nil) {
            let rank: GlobalSearchQuery.Match
            if let match = query.match(name) {
                rank = match
            } else if let match = fallback() {
                rank = match
            } else {
                return
            }
            rows.append(Self(id: target, title: name, detail: detail, section: section, rank: rank, node: node))
        }
        let aliases: [Destination: [String]] = [
            .overview: ["Overview"], .proxies: ["Proxies", "Proxy"], .subscriptions: ["Subscriptions", "订阅"],
            .rules: ["Routing Rules"], .connections: ["Connections"], .analysis: ["Network Analytics", "流量", "应用档案", "来源档案", "来源 IP", "Source Profile"], .logs: ["Logs"], .settings: ["Settings"]
        ]
        for page in Destination.allCases {
            let names = [page.rawValue] + aliases[page, default: []]
            add(.pages, .page(page), page.localizedTitle, String(localized: "页面", table: "Navigation"),
                fallback: names.compactMap(query.match).min { $0.rawValue < $1.rawValue })
        }
        let guideNames = ["使用引导", "首次设置", "欢迎使用", "新手引导", "Setup Guide", "Getting Started", "Welcome", "Onboarding"]
        add(.settings, .guide, String(localized: "使用引导", table: "Settings"), String(localized: "通用"),
            fallback: guideNames.compactMap(query.match).min { $0.rawValue < $1.rawValue })
        let shortcuts: [(SettingID, String, String, String)] = [
            (.capture, String(localized: "系统代理"), "系统代理", "System Proxy"),
            (.ports, String(localized: "本地代理"), "本地代理", "Local Proxy")
        ]
        var shortcutsShown = Set<SettingID>()
        for (id, title, zh, en) in shortcuts {
            guard let rank = query.match(zh) ?? query.match(en), rank != .fuzzy else { continue }
            shortcutsShown.insert(id)
            add(.settings, .setting(id), title, String(localized: "网络接入", table: "Overview"), fallback: rank)
        }
        for item in SettingItem.all where !shortcutsShown.contains(item.id) {
            guard let rank = item.globalMatch(query) else { continue }
            let section: Section = shortcutsShown.isEmpty || rank == .exact ? .settings : .relatedSettings
            rows.append(Self(id: .setting(item.id), title: item.title, detail: item.category.localizedTitle,
                             section: section, rank: rank))
        }
        var seen = Set<String>()
        for item in store.items {
            let label = store.displayLabel(for: item)
            add(.subscriptions, .subscription(item.id), label, Destination.subscriptions.localizedTitle)
            guard let source = model.configurations.first(where: {
                $0.id == item.id && $0.version == item.cacheID && $0.revision == store.revisions[item.id, default: 0]
            }) else { continue }
            for node in source.subscriptionNodes where seen.insert(node.id).inserted {
                add(.resources, .resource(item.id, node.id), node.name, label)
            }
            for group in source.definitions {
                guard let id = group.values["id"], seen.insert(id).inserted else { continue }
                add(.resources, .resource(item.id, "group:" + id), group.title, label)
            }
        }
        let personal = model.personal
        func appendNode(_ node: ProxyNode, _ label: String) {
            if seen.insert(node.id).inserted { add(.resources, .node(node.id), node.name, label, node: node) }
        }
        if let catalog = personal.catalog {
            for node in catalog.servers { appendNode(node, PersonalPage.servers.localizedTitle) }
            for node in catalog.chains { appendNode(node, PersonalPage.chains.localizedTitle) }
        }
        for group in model.proxies.groups {
            if seen.insert(group.id).inserted {
                add(.resources, .group(group.id), group.name, String(localized: "个人策略组"))
            }
            for member in group.members {
                if let node = member.node { appendNode(node, group.name) }
            }
        }
        if personal.document != nil {
            let library = personal.value
            for owner in library.editableRules {
                for rule in [owner] + owner.members {
                    add(.resources, .rule(rule.id), rule.name, rule.id == owner.id ? Destination.rules.localizedTitle : owner.name,
                        fallback: RuleSearch(rule: rule, query: term, services: library.services,
                                             outlet: model.outlet(owner.exit)) == nil ? nil : .contains)
                }
            }
            for service in library.services.catalog where !library.services.retired.contains(service.id) {
                add(.services, .service(service.id), service.name, service.category.title,
                    fallback: service.matches(term) ? .contains : nil)
            }
        }
        // Keep groups together, but never put a fuzzy page match before an exact resource.
        var best = [Section: Int]()
        for row in rows where row.section != .relatedSettings {
            best[row.section] = min(best[row.section] ?? Int.max, row.rank.rawValue)
        }
        func order(_ row: Self) -> (Int, Int, Int) {
            (best[row.section] ?? Int.max, row.section.rawValue, row.rank.rawValue)
        }
        return rows.sorted { order($0) < order($1) }
    }
}
