import SwiftUI
import WaylineDomain

struct RuleWelcome: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let create: () -> Void
    let browse: () -> Void

    var body: some View {
        WaylineEmptyState(title: String(localized: "开始使用分流规则", table: "Rules"), symbol: "point.3.connected.trianglepath.dotted",
                          artwork: RoutingGlyph.rule.image,
                          detail: String(localized: "选择应用、网站或服务，为它们指定出口。", table: "Rules"), tone: .success) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: theme.metrics.medium) { actions }
                VStack { actions }
            }.controlSize(.large).padding(.top, theme.metrics.small)
            if model.personal.value.rules.contains(where: \.isGroup) {
                Divider().frame(width: 50).padding(.vertical, theme.metrics.large)
                Label(String(localized: "使用预置规则组", table: "Rules"), systemImage: "folder").font(theme.fonts.section)
                Text("预置组默认关闭。启用后跟随其他流量，当前为「\(model.otherTrafficLabel)」。", tableName: "Rules")
                Text("要使用个人代理，选择左侧规则组，点「更换出口」后选择代理。", tableName: "Rules")
            }
        }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
    }

    @ViewBuilder private var actions: some View {
        Button(String(localized: "新建独立规则", table: "Rules"), systemImage: "plus", action: create)
            .buttonStyle(.waylinePrimary).fixedSize()
        Button(String(localized: "浏览服务库", table: "Rules"), systemImage: "square.stack.3d.up", action: browse)
            .buttonStyle(.waylineSecondary).fixedSize()
    }
}

extension RuleSearch {
    func listSubtitle(_ row: PersonalRule, library: RoutingServices, member: Bool, outlet: RuleOutlet) -> String {
        if row.supportsQuickBlock { return subtitle ?? row.addressCountTitle }
        let scope: String
        if row.isGroup {
            let n = row.memberCount
            scope = row.enabled ? String(localized: "\(row.members.count(where: \.enabled))/\(n) 启用", table: "Rules")
                : String(localized: "\(n) 条规则", table: "Rules")
        } else if let subtitle, !(applications.isEmpty && addresses.count == 1 && row.addresses.count == 1
                                    && row.applications.isEmpty && !row.hasServices && row.addresses[0].localizedCaseInsensitiveContains(query)) {
            scope = subtitle
        } else {
            let summary = RuleMatchSummary(row)
            var parts = [String]()
            let app = summary.applications
            if member || !summary.apps.isEmpty && app != row.name { parts.append(app) }
            if !summary.services.isEmpty {
                parts.append(row.serviceSummary(library))
            } else if !row.addresses.isEmpty { parts.append(row.addresses.count == 1 ? row.addresses[0] : row.addressCountTitle) }
            if !summary.network.isEmpty { parts.append(summary.network) }
            scope = parts.isEmpty ? String(localized: "所有连接", table: "Rules") : parts.joined(separator: " · ")
        }
        return member && !row.hasCustomExit ? scope : scope + " → " + outlet.displayTitle
    }
}

struct RuleDragPreview: View {
    @Environment(\.wayline) private var theme
    let rule: PersonalRule
    let library: RoutingServices

    var body: some View {
        HStack {
            RuleIdentityIcon(rule: rule, library: library, size: 24)
            VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                Text(rule.name).font(theme.fonts.label).lineLimit(1).truncationMode(.middle)
                if rule.isGroup { Text(rule.dragSummary).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted) }
            }
        }.padding(theme.metrics.medium).frame(maxWidth: 340, alignment: .leading).fixedSize()
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: theme.metrics.fieldRadius))
    }
}

struct RuleSwitch: View {
    let rule: PersonalRule
    var owner: PersonalRule?
    let change: (PersonalRule, Bool) -> Void

    var body: some View {
        let hint = owner.map { rule.memberStatus(in: $0) } ?? rule.name
        Toggle(String(localized: "启用 ") + rule.name, isOn: Binding(get: { rule.enabled }, set: { change(rule, $0) }))
            .waylineSwitch(.compact).labelsHidden().opacity(owner?.enabled == false ? 0.55 : 1)
            .help(hint).accessibilityHint(owner?.enabled == false ? String(localized: "规则组已停用", table: "Rules") : "")
    }
}

struct RuleDetailHeader<Actions: View>: View {
    @Environment(\.wayline) private var theme
    let library: RoutingServices
    let rule: PersonalRule
    var owner: PersonalRule?
    let search: RuleSearch
    let priority: Int
    let hits: RuleHitSummary
    let verify: () -> Void
    let edit: () -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: theme.metrics.medium) {
            RuleIdentityIcon(rule: rule, library: library, size: theme.metrics.detailIcon)
            VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                search.text(rule.name).font(theme.fonts.contentTitle)
                    .lineLimit(1).truncationMode(.middle).help(rule.name)
                HStack(spacing: theme.metrics.small) {
                    let enabled = rule.participates(in: owner)
                    WaylineStatusBadge(enabled ? .init(String(localized: "已启用"), .success) : .init(String(localized: "已停用"), .neutral),
                                       style: .inline, marker: .dot).fixedSize()
                    Divider().frame(height: 14)
                    if let owner, let index = owner.members.firstIndex(where: { $0.id == rule.id }) {
                        Text("组内第 \(index + 1) 条", tableName: "Rules").monospacedDigit().fixedSize()
                            .help(String(localized: "组优先级 \(priority)", table: "Rules"))
                    } else if rule.supportsQuickBlock {
                        Text("最高优先级", tableName: "Rules").fixedSize()
                        Divider().frame(height: 14)
                        search.text(RuleSearch.blockAction)
                    } else {
                        Text("优先级 \(priority)", tableName: "Rules").monospacedDigit().fixedSize()
                    }
                    Divider().frame(height: 14)
                    hits
                }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VerificationButton(perform: verify)
            if !rule.supportsQuickBlock {
                let editTitle = rule.isGroup ? String(localized: "编辑规则组", table: "Rules") : String(localized: "编辑规则", table: "Rules")
                Button(action: edit) {
                    ViewThatFits(in: .horizontal) {
                        Label(editTitle, systemImage: "pencil").fixedSize()
                        Image(systemName: "pencil")
                    }
                }
                .buttonStyle(.waylineSecondary).controlSize(.regular)
                .accessibilityLabel(editTitle).help(editTitle)
            }
            Menu(content: actions) { Image(systemName: "ellipsis") }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.waylineIcon).controlSize(.small)
                .accessibilityLabel(String(localized: "更多规则操作", table: "Rules")).help(String(localized: "更多规则操作", table: "Rules"))
        }
    }
}
