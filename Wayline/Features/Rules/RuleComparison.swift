import SwiftUI
import WaylineDomain

/// Describes an established relationship. Recorded hits never imply static coverage.
struct RuleComparison: View {
    enum Evidence { case complete, partial, recorded }
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    let model: OverviewModel
    let rows: [PersonalRule]
    let earlier: PersonalRule
    let current: PersonalRule
    let evidence: Evidence
    var observed: Int?
    var embedded = false
    var locate: (() -> Void)?
    var edit: (() -> Void)?
    var clearFilter: (() -> Void)?
    var promote: ((RulePromotion) -> Void)?

    private var relationship: String {
        switch evidence {
        case .complete: String(localized: "完全覆盖", table: "Rules")
        case .partial: String(localized: "部分重叠", table: "Rules")
        case .recorded: String(localized: "新连接实际命中前序规则", table: "Rules")
        }
    }

    var body: some View {
        if embedded {
            content
        } else {
            WaylineHelpPopover(title: String(localized: "规则对照", table: "Rules"), width: 482) { content }
        }
    }

    @ViewBuilder private var content: some View {
        let left = RuleMatchSummary(earlier)
        let right = RuleMatchSummary(current)
        let library = model.personal.value.services
        let move = RulePromotion(current.id, before: earlier.id, in: rows)
        VStack(alignment: .leading, spacing: theme.metrics.medium) {
            VStack(alignment: .leading, spacing: 4) {
                Text(relationship).font(theme.fonts.label).foregroundStyle(evidence == .partial ? theme.colors.muted : theme.colors.warning)
                if observed == 1 {
                    Text("1 条新连接命中「\(earlier.name)」。", tableName: "Rules")
                } else if let observed {
                    Text("\(observed) 条新连接命中「\(earlier.name)」。", tableName: "Rules")
                } else if evidence != .recorded {
                    Text("按当前条件和顺序判断，不代表实际命中。", tableName: "Rules").foregroundStyle(theme.colors.muted)
                }
            }
            VStack(spacing: 0) {
                comparison("", String(localized: "前序规则", table: "Rules"), String(localized: "当前规则", table: "Rules"), heading: true)
                comparison(String(localized: "名称"), earlier.name, current.name)
                comparison(String(localized: "优先级", table: "Rules"), priority(earlier), priority(current))
                comparison(String(localized: "应用程序"), left.applications, right.applications)
                comparison(String(localized: "访问目标", table: "Rules"), left.targets(library), right.targets(library))
                let any = String(localized: "不限", table: "Rules")
                comparison(String(localized: "端口与协议", table: "Rules"), left.network.isEmpty ? any : left.network, right.network.isEmpty ? any : right.network)
                comparison(String(localized: "流量出口", table: "Rules"), model.outlet(earlier.exit).identifiedTitle, model.outlet(current.exit).identifiedTitle)
            }.waylineCardSurface(.compact)
            if earlier.exit == current.exit {
                Text("两条规则出口相同，顺序仍会影响命中统计。", tableName: "Rules").foregroundStyle(theme.colors.muted)
            }
            if earlier.supportsQuickBlock {
                Text("拦截名单始终优先，请检查拦截地址。", tableName: "Rules").foregroundStyle(theme.colors.muted)
            } else if let move, promote != nil, clearFilter == nil {
                impact(move)
            }
            if locate != nil || edit != nil || clearFilter != nil || promote != nil {
                ViewThatFits(in: .horizontal) {
                    HStack { navigation; Spacer(minLength: 0); adjustment(move) }
                    VStack(alignment: .trailing) { HStack { navigation }; adjustment(move) }
                }.controlSize(.regular)
            }
            if complex(earlier) || complex(current) {
                DisclosureGroup(String(localized: "完整匹配条件", table: "Rules")) {
                    Text(earlier.name).font(theme.fonts.section)
                    RuleMatchDetails(match: left, services: library)
                    Divider()
                    Text(current.name).font(theme.fonts.section)
                    RuleMatchDetails(match: right, services: library)
                }.disclosureGroupStyle(WaylineDisclosureStyle())
            }
        }
    }

    private func close() { if !embedded { dismiss() } }

    private func complex(_ row: PersonalRule) -> Bool {
        row.hasServices || row.applications.count > 1 || row.addresses.count > 1 || row.bundlePaths != nil
    }

    private func priority(_ row: PersonalRule) -> String {
        if row.supportsQuickBlock { return String(localized: "最高优先级", table: "Rules") }
        guard let index = rows.topLevelIndex(of: row.id) else { return "—" }
        let parent = rows[index]
        guard let child = parent.members.firstIndex(where: { $0.id == row.id }) else { return String(index) }
        return "\(index) · \(parent.name) · " + String(localized: "组内第 \(child + 1) 条", table: "Rules")
    }

    private func comparison(_ title: String, _ left: String, _ right: String, heading: Bool = false) -> some View {
        let highlight = !heading && left != right
        return VStack(spacing: 0) {
            if !heading { theme.listDivider }
            HStack(alignment: .firstTextBaseline, spacing: theme.metrics.small) {
                Text(title).font(theme.fonts.label).frame(width: 106, alignment: .leading)
                Text(verbatim: left).frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: right).frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(heading ? theme.fonts.label : theme.fonts.compactBody)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, theme.metrics.medium).padding(.vertical, 7)
            .background(theme.colors.accent.opacity(highlight ? 0.08 : 0))
        }
    }

    private func impact(_ move: RulePromotion) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("将「\(move.moving.name)」移到「\(move.before.name)」之前", tableName: "Rules")
            if move.moving.isGroup {
                Text(move.moving.dragSummary).foregroundStyle(theme.colors.warning)
            } else if move.withinGroup {
                Text("只调整组内顺序，各自出口不变。", tableName: "Rules").foregroundStyle(theme.colors.muted)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var navigation: some View {
        if let locate {
            Button(String(localized: "定位前序规则", table: "Rules")) { close(); locate() }.buttonStyle(.waylineGhost).fixedSize()
        }
        if let edit {
            Button(String(localized: "编辑当前规则", table: "Rules")) { close(); edit() }.buttonStyle(.waylineSecondary).fixedSize()
        }
    }

    @ViewBuilder private func adjustment(_ move: RulePromotion?) -> some View {
        if let move {
            if let clearFilter {
                Button(String(localized: "清除筛选并定位", table: "Rules")) { close(); clearFilter() }
                    .buttonStyle(.waylineSecondary).fixedSize()
            } else if let promote {
                Button(move.moving.isGroup ? String(localized: "移动整组", table: "Rules") : String(localized: "调整顺序", table: "Rules")) {
                    close()
                    promote(move)
                }.buttonStyle(.waylinePrimary).fixedSize()
            }
        }
    }
}

extension PersonalRule {
    var dragSummary: String {
        let count = enabled ? members.count(where: \.enabled) : 0
        return String(localized: "\(memberCount) 条规则一起移动，\(count) 条已启用", table: "Rules")
    }
}
