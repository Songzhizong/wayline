import SwiftUI
import WaylineDomain

struct GroupExitSummary: View {
    @Environment(\.wayline) private var theme
    @ViewState private var showing = false
    let model: OverviewModel
    let group: PersonalRule
    var previous: PersonalRule.Exit?

    var body: some View {
        let count = group.followingMembers.count
        let active = group.enabled ? group.followingMembers.count(where: \.enabled) : 0
        let changed = previous != nil && previous != group.exit
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                if changed {
                    Text("仅更改跟随规则组的成员出口。", tableName: "Rules").foregroundStyle(theme.colors.warning)
                }
                Text("\(count) 条规则共用此出口，当前启用 \(active) 条。", tableName: "Rules").foregroundStyle(theme.colors.muted)
            }.font(theme.fonts.compactBody).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if count > 0 {
                Button(String(localized: "查看成员", table: "Rules")) { showing = true }
                    .buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
                    .popover(isPresented: $showing) {
                        WaylineHelpPopover(title: group.name, width: 420) {
                            GroupExitImpact(model: model, group: group, previous: previous)
                        }
                    }
            }
        }
    }
}

struct GroupExitImpact: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let group: PersonalRule
    var previous: PersonalRule.Exit?

    var body: some View {
        if let previous, previous != group.exit {
            LabeledContent(String(localized: "修改前", table: "Rules"), value: model.outlet(previous).identifiedTitle)
            LabeledContent(String(localized: "修改后", table: "Rules"), value: model.outlet(group.exit).identifiedTitle)
        } else {
            LabeledContent(String(localized: "组出口", table: "Rules"), value: model.outlet(group.exit).identifiedTitle)
        }
        Divider()
        if !group.enabled { Text("整组已停用，成员均不参与分流。", tableName: "Rules").foregroundStyle(theme.colors.warning) }
        ForEach(group.followingMembers) { member in
            HStack {
                RuleIdentityIcon(rule: member, library: model.personal.value.services, size: 20)
                Text(verbatim: member.name).lineLimit(2).help(member.name)
                Spacer()
                Text(member.memberStatus(in: group)).foregroundStyle(theme.colors.muted)
            }
        }
        if !group.enabled || group.followingMembers.contains(where: { !$0.enabled }) {
            Text("已停用的跟随成员重新启用后也将使用此出口。", tableName: "Rules")
                .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
        }
    }
}

extension RuleOutlet {
    var identifiedTitle: String {
        detail.isEmpty ? displayTitle : displayTitle + " · " + detail
    }
}

extension PersonalRule {
    func memberStatus(in group: PersonalRule) -> String {
        if group.enabled { return enabled ? String(localized: "已启用") : String(localized: "已停用") }
        return enabled ? String(localized: "自身开启", table: "Rules") : String(localized: "自身关闭", table: "Rules")
    }
}

struct RuleIdentityIcon: View {
    @Environment(\.wayline) private var theme
    let rule: PersonalRule
    let library: RoutingServices
    let size: CGFloat

    var body: some View {
        if rule.isGroup {
            Image(systemName: "folder.fill").resizable().scaledToFit().foregroundStyle(theme.colors.accent.gradient)
                .frame(width: size, height: size).accessibilityHidden(true)
        } else if rule.applications.isEmpty, let id = rule.serviceIDs?.first {
            RoutingLogo(service: library.service(id), size: size)
        } else {
            RuleGlyph(rule).icon(size: size)
        }
    }
}

struct RuleTransferPopover: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    let model: OverviewModel
    @FocusState private var focused: Bool
    @ViewState var change: RuleTransfer
    let submit: ([PersonalRule]) -> Void

    private var rows: [PersonalRule] { model.personal.value.editableRules }
    private var rule: PersonalRule { change.rule }
    private var owner: PersonalRule? { rows.parent(of: rule.id) }
    private var leaving: Bool { !rule.isGroup && change.destination == nil }

    private var title: String {
        if rule.isGroup { return String(localized: "更换「\(rule.name)」组出口", table: "Rules") }
        if leaving { return String(localized: "将「\(rule.name)」移出规则组", table: "Rules") }
        return String(localized: "将「\(rule.name)」移入规则组", table: "Rules")
    }

    private var primary: String {
        if rule.isGroup { return String(localized: "更换组出口", table: "Rules") }
        if leaving {
            return owner?.enabled == false || !rule.enabled ? String(localized: "移出并保持停用", table: "Rules") : String(localized: "移出规则组", table: "Rules")
        }
        return String(localized: "移入规则组", table: "Rules")
    }

    var body: some View {
        let current = model.personal.value.ruleSet.revision == change.revision
        let projected = current ? try? change.applying(to: rows) : nil
        let updated = projected?.rule(id: rule.id)
        let invalid = updated.map { $0.participates(in: projected?.parent(of: $0.id)) && model.outlet($0.exit).invalid } ?? false
        let confirm = {
            guard let projected, !invalid, !model.personal.busy,
                  model.personal.value.ruleSet.revision == change.revision else { return }
            dismiss()
            submit(projected)
        }
        VStack(alignment: .leading, spacing: theme.metrics.medium) {
            HStack {
                RuleIdentityIcon(rule: rule, library: model.personal.value.services, size: 26)
                Text(title).font(theme.fonts.section).lineLimit(2).help(title)
            }
            Divider()
            if let projected, let updated {
                if rule.isGroup {
                    WaylineScrollView(parentInset: theme.metrics.large) {
                        VStack(alignment: .leading, spacing: theme.metrics.medium) {
                            GroupExitImpact(model: model, group: updated, previous: rule.exit)
                        }
                    }.frame(height: min(310, CGFloat(updated.memberCount) * 34 + 125))
                } else {
                    movement(updated, in: projected)
                }
                if invalid { WaylineNotice(String(localized: "请先修复失效出口。", table: "Rules"), kind: .error) }
            } else { WaylineNotice(sourceMessage(SourceIssue.stale), kind: .error) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(.waylineSecondary).keyboardShortcut(.cancelAction)
                Button(primary, action: confirm).buttonStyle(.waylinePrimary)
                    .disabled(projected == nil || invalid || model.personal.busy)
            }
        }.padding(theme.metrics.large).frame(width: 430)
        .focusable().focusEffectDisabled().focused($focused)
        .onAppear { focused = true }
        .onExitCommand { dismiss() }
        .onKeyPress(.return) { confirm(); return .handled }
    }

    @ViewBuilder private func movement(_ updated: PersonalRule, in projected: [PersonalRule]) -> some View {
        let target = projected.parent(of: rule.id)
        if let target {
            let groups = rows.filter { $0.isGroup && $0.id != owner?.id }
            WaylinePicker(title: String(localized: "目标组", table: "Rules"), selection: $change.destination, choices: groups.map {
                (Optional($0.id), $0.name + ($0.enabled ? "" : " · " + String(localized: "已停用")))
            }, showsTitle: true)
            Text("将添加到「\(target.name)」末尾。", tableName: "Rules").foregroundStyle(theme.colors.muted)
        } else if let owner {
            Text("从「\(owner.name)」移出，紧跟在原组之后，成为独立规则。", tableName: "Rules")
        }
        LabeledContent(String(localized: "流量出口", table: "Rules")) {
            let before = model.outlet(rule.exit).identifiedTitle
            let after = model.outlet(updated.exit).identifiedTitle
            Text(verbatim: rule.exit == updated.exit ? before : before + " → " + after).multilineTextAlignment(.trailing)
        }
        LabeledContent(String(localized: "匹配顺序", table: "Rules"), value: position(rows) + " → " + position(projected))
        let active = rule.participates(in: owner)
        let next = updated.participates(in: target)
        LabeledContent(String(localized: "有效状态", table: "Rules"), value: state(active) + " → " + state(next))
        if !next && updated.enabled {
            WaylineNotice(String(localized: "目标组已停用。保留成员开关，启用组后参与分流。", table: "Rules"))
        } else if leaving && owner?.enabled == false {
            WaylineNotice(String(localized: "原组已停用，移出后需要单独开启此规则。", table: "Rules"))
        } else if !active && next {
            WaylineNotice(String(localized: "成员自身开关已打开，移入后将参与分流。", table: "Rules"))
        }
        if model.personal.paused { Text("全部个人规则已暂停。", tableName: "Rules").foregroundStyle(theme.colors.warning) }
    }

    private func state(_ enabled: Bool) -> String {
        enabled ? String(localized: "已启用") : String(localized: "已停用")
    }

    private func position(_ rows: [PersonalRule]) -> String {
        guard let index = rows.topLevelIndex(of: rule.id) else { return "—" }
        let number = index + (rows.first?.supportsQuickBlock == true ? 0 : 1)
        if let i = rows[index].members.firstIndex(where: { $0.id == rule.id }) {
            return String(localized: "优先级 \(number) · 组内第 \(i + 1) 条", table: "Rules")
        }
        return String(localized: "独立第 \(number) 条", table: "Rules")
    }
}
