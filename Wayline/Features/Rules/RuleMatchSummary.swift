import SwiftUI
import WaylineDomain

struct RuleMatchSummary {
    let apps: [PersonalRule.ApplicationInput]
    let services: [String]
    let addresses: [String]
    let excluded: [String]
    let ports: String
    let transport: PersonalRule.Transport

    init(_ rule: PersonalRule, applications: [PersonalRule.ApplicationInput]? = nil) {
        apps = applications ?? rule.applications.map(PersonalRule.ApplicationInput.condition)
        services = rule.serviceIDs ?? []
        addresses = rule.addresses
        excluded = rule.excludedAddresses ?? []
        ports = rule.ports
        transport = rule.transport
    }

    var empty: Bool { apps.isEmpty && !hasTarget && ports.isEmpty && transport == .any }
    private var hasTarget: Bool { !services.isEmpty || !addresses.isEmpty }
    private var or: String { String(localized: " 或 ", table: "Rules") }

    var applications: String {
        if apps.isEmpty { return String(localized: "任意应用", table: "Rules") }
        if apps.count > 2 { return String(localized: "\(apps.count) 个应用条件", table: "Rules") }
        return apps.map(\.displayValue).joined(separator: or)
    }

    var network: String {
        [transport == .any ? "" : transport.localizedTitle, ports].filter { !$0.isEmpty }.joined(separator: " ")
    }

    func targets(_ library: RoutingServices) -> String {
        var result = [String]()
        if !services.isEmpty {
            var label = services.count > 2 ? String(localized: "\(services.count) 个服务", table: "Rules")
                : services.map(library.name).joined(separator: or)
            if !excluded.isEmpty { label += String(localized: "（排除 \(excluded.count) 项）", table: "Rules") }
            result.append(label)
        }
        if addresses.count > 1 { result.append(String(localized: "\(addresses.count) 个自定义地址", table: "Rules")) }
        else if let address = addresses.first {
            if address.hasPrefix("+.") { result.append(String(localized: "\(String(address.dropFirst(2))) 及子域名", table: "Rules")) }
            else if address.hasPrefix("*.") { result.append(String(localized: "仅 \(String(address.dropFirst(2))) 的子域名", table: "Rules")) }
            else { result.append(address) }
        }
        return result.isEmpty ? String(localized: "任意目标", table: "Rules") : result.joined(separator: or)
    }

    func summary(_ library: RoutingServices) -> String {
        let target = targets(library)
        let text = String(localized: "\(applications) 访问 \(target)", table: "Rules")
        return network.isEmpty ? text : text + " · " + network
    }

    func removesRestriction(from old: RuleMatchSummary) -> Bool {
        (apps.isEmpty && !old.apps.isEmpty) || (!hasTarget && old.hasTarget)
            || (ports.isEmpty && !old.ports.isEmpty) || (transport == .any && old.transport != .any)
            || (!services.isEmpty && excluded.isEmpty && !old.excluded.isEmpty)
    }

    func change(from old: RuleMatchSummary) -> String? {
        let appChanged = apps != old.apps
        let servicesChanged = Set(services) != Set(old.services)
        let previousExclusions = Set(old.excluded)
        let exclusions = Set(excluded)
        let excludedChanged = previousExclusions != exclusions
        let before = Set(old.addresses)
        let after = Set(addresses)
        let targetEdits = [servicesChanged, excludedChanged, before != after].count(where: { $0 })
        if [appChanged, targetEdits > 0, ports != old.ports, transport != old.transport].count(where: { $0 }) > 1
            || (hasTarget && old.hasTarget && targetEdits > 1) {
            return String(localized: "多项匹配条件已变化，请核对范围", table: "Rules")
        }
        if apps.isEmpty != old.apps.isEmpty {
            return apps.isEmpty ? String(localized: "应用范围扩大，从 \(old.applications) 变为所有应用", table: "Rules")
                : String(localized: "应用范围缩小，仅限 \(applications)", table: "Rules")
        }
        if hasTarget != old.hasTarget {
            return hasTarget ? String(localized: "目标范围缩小，仅限所选目标", table: "Rules")
                : String(localized: "目标范围扩大，现匹配任意目标", table: "Rules")
        }
        if ports.isEmpty != old.ports.isEmpty {
            return ports.isEmpty ? String(localized: "端口范围扩大，现匹配任意端口", table: "Rules")
                : String(localized: "端口范围缩小，仅限所选端口", table: "Rules")
        }
        if (transport == .any) != (old.transport == .any) {
            return transport == .any ? String(localized: "协议范围扩大，现匹配任意协议", table: "Rules")
                : String(localized: "协议范围缩小，仅限 \(transport.localizedTitle)", table: "Rules")
        }
        if appChanged {
            return String(localized: "应用条件已变化", table: "Rules")
        }
        if servicesChanged {
            return String(localized: "关联服务已变化", table: "Rules")
        }
        if before != after {
            let removed = before.subtracting(after)
            let added = after.subtracting(before)
            // Other addresses or services can already cover either side of the edit.
            if services.isEmpty, before.count == 1, after.count == 1, let a = before.first, let b = after.first {
                if RuleCoverage.includes(a, in: [b]) && !RuleCoverage.includes(b, in: [a]) {
                    return String(localized: "地址范围扩大，\(a) → \(b)", table: "Rules")
                }
                if RuleCoverage.includes(b, in: [a]) && !RuleCoverage.includes(a, in: [b]) {
                    return String(localized: "地址范围缩小，\(a) → \(b)", table: "Rules")
                }
            }
            return String(localized: "自定义地址已变化，新增 \(added.count) 项，移除 \(removed.count) 项", table: "Rules")
        }
        if excludedChanged {
            let removed = previousExclusions.subtracting(exclusions)
            if removed.count == 1, let address = removed.first, exclusions.isSubset(of: previousExclusions) {
                return String(localized: "已从服务排除列表中移除 \(address)", table: "Rules")
            }
            return String(localized: "服务排除范围已变化", table: "Rules")
        }
        return network == old.network ? nil : String(localized: "端口或协议已变化", table: "Rules")
    }
}

struct RuleMatchPreview: View {
    let match: RuleMatchSummary
    let services: RoutingServices
    let outlet: RuleOutlet
    var previous: RuleMatchSummary?
    let expression: () -> String?
    @Environment(\.wayline) private var theme

    var body: some View {
        WaylineHelpPopover(title: String(localized: "匹配预览"), width: 440) {
            if let previous {
                DisclosureGroup(String(localized: "修改前", table: "Rules")) { RuleMatchDetails(match: previous, services: services) }
                    .disclosureGroupStyle(WaylineDisclosureStyle())
                Text(previous.summary(services)).foregroundStyle(theme.colors.muted)
                Divider()
                Text("修改后", tableName: "Rules").font(theme.fonts.section)
            }
            Text("同栏匹配任一项，各栏同时满足", tableName: "Rules").foregroundStyle(theme.colors.muted)
            RuleMatchDetails(match: match, services: services)
            LabeledContent(String(localized: "流量出口", table: "Rules"), value: outlet.displayTitle)
            if !outlet.detail.isEmpty { Text(outlet.detail).foregroundStyle(theme.colors.muted) }
            Divider()
            DisclosureGroup(String(localized: "Mihomo 规则表达式", table: "Rules")) {
                RulePreview(text: expression() ?? String(localized: "请先检查匹配条件并选择出口。", table: "Rules"))
            }.disclosureGroupStyle(WaylineDisclosureStyle())
        }
    }
}

struct RuleMatchDetails: View {
    @Environment(\.wayline) private var theme
    let match: RuleMatchSummary
    let services: RoutingServices

    var body: some View {
        RuleFieldLabel(field: .apps)
        if match.apps.isEmpty { Text(match.applications) }
        else {
            ForEach(match.apps.indices, id: \.self) { i in
                let item = match.apps[i]
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.displayValue).textSelection(.enabled)
                        if case .condition(.bundle(let path)) = item {
                            Text(verbatim: path).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                                .lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
                        }
                    }
                    Spacer()
                    Text(item.kind).foregroundStyle(theme.colors.muted)
                }
            }
        }
        Divider()
        Label(String(localized: "访问目标", table: "Rules"), systemImage: "globe").font(theme.fonts.label)
        if !match.services.isEmpty {
            Text(match.services.map(services.name).joined(separator: String(localized: " 或 ", table: "Rules")))
            if !match.excluded.isEmpty {
                addresses(String(localized: "从服务中排除", table: "Rules"), match.excluded).padding(.leading, 16)
            }
            if !match.addresses.isEmpty { Text("或", tableName: "Rules").foregroundStyle(theme.colors.muted) }
        }
        if !match.addresses.isEmpty { addresses(String(localized: "自定义地址", table: "Rules"), match.addresses) }
        else if match.services.isEmpty { Text(match.targets(services)) }
        Divider()
        LabeledContent(String(localized: "端口与协议", table: "Rules"), value: match.network.isEmpty ? String(localized: "不限", table: "Rules") : match.network)
    }

    @ViewBuilder private func addresses(_ title: String, _ values: [String]) -> some View {
        if values.count == 1 {
            LabeledContent(title) { Text(verbatim: values[0]).textSelection(.enabled) }
        } else {
            DisclosureGroup {
                Text(verbatim: values.joined(separator: "\n")).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } label: {
                Text(title)
                WaylineCountBadge(values.count, inline: true)
            }.disclosureGroupStyle(WaylineDisclosureStyle())
        }
    }
}
