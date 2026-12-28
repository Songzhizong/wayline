import SwiftUI
import WaylineDomain
import WaylineApplication

struct SubscriptionBreakdown: View {
    @Environment(\.wayline) private var theme
    let event: Subscription.Update
    let change: SubscriptionChange
    let index: SubscriptionImpactIndex?
    let review: (SubscriptionReview) -> Void
    @ViewState private var expanded = Set<ResourceKind>()
    @ViewState private var folded = Set<SubscriptionImpact.Severity>()

    var body: some View {
        if change.unverified { WaylineNotice(String(localized: "部分明细不可用，请核对当前配置。", table: "Subscriptions")) }
        if !change.impacts.isEmpty {
            header(String(localized: "个人配置影响", table: "Subscriptions"), change.impacts.count, impacts: true)
            ForEach(SubscriptionImpact.Severity.allCases, id: \.self) { level in
                let examples = change.impacts.prefix(6).filter { $0.severity == level }
                if !examples.isEmpty {
                    Button {
                        if !folded.insert(level).inserted { folded.remove(level) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: level.symbol)
                            Text(level.title)
                            Text(change.impacts.filter { $0.severity == level }.count.formatted())
                            Image(systemName: folded.contains(level) ? "chevron.right" : "chevron.down")
                        }.font(theme.fonts.label).foregroundStyle(level.color)
                    }.buttonStyle(.plain)
                    if !folded.contains(level) {
                        ForEach(examples) { impact in impactButton(impact) }
                    }
                }
            }
            theme.listDivider
        }
        header(String(localized: "资源变更", table: "Subscriptions"), change.count, impacts: false)
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text("资源类型", tableName: "Subscriptions")
                Text("数量变化", tableName: "Subscriptions")
                ForEach(SubscriptionChange.Action.allCases, id: \.self) { action in
                    Text(action.title).frame(maxWidth: .infinity)
                }
            }.foregroundStyle(theme.colors.muted).font(theme.fonts.caption)
            ForEach(change.sections) { part in
                GridRow {
                    Button {
                        if !expanded.insert(part.kind).inserted { expanded.remove(part.kind) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: expanded.contains(part.kind) ? "chevron.down" : "chevron.right").frame(width: 10)
                            Image(systemName: part.kind.symbol).foregroundStyle(part.kind.tint)
                            Text(part.kind.itemTitle)
                        }
                    }.buttonStyle(.plain).disabled(part.total == 0)
                    Text(part.before.formatted() + " → " + part.after.formatted()).monospacedDigit()
                    ForEach(SubscriptionChange.Action.allCases, id: \.self) { action in
                        let value = part.counts[action, default: 0]
                        Button(action.amount(value)) { review(.init(event: event, kind: part.kind, action: action)) }
                            .buttonStyle(.plain).foregroundStyle(value == 0 ? theme.colors.muted : action.color)
                            .frame(maxWidth: .infinity).disabled(value == 0)
                    }
                }
                if expanded.contains(part.kind) {
                    VStack(spacing: 6) {
                        ForEach(part.items.prefix(10)) { item in
                            Button { review(.init(event: event, kind: part.kind, selected: item.id)) } label: {
                                HStack {
                                    Text(item.name).truncationMode(.middle)
                                    Spacer()
                                    ForEach(item.actions, id: \.self) { action in Text(action.title).foregroundStyle(action.color) }
                                    Image(systemName: "chevron.right")
                                }.padding(.leading, 22).contentShape(Rectangle())
                            }.buttonStyle(.waylineRow)
                        }
                        if part.total > 10 {
                            Button(String(localized: "查看全部", table: "Subscriptions")) { review(.init(event: event, kind: part.kind)) }
                                .buttonStyle(.waylineGhost)
                        }
                    }.gridCellColumns(6)
                }
            }
        }.font(theme.fonts.compactBody).lineLimit(1).minimumScaleFactor(0.78)
        if change.otherChanged { Text(change.settingsSummary).foregroundStyle(theme.colors.muted) }
    }

    private func impactButton(_ impact: SubscriptionImpact) -> some View {
        Button { review(.init(event: event, impacts: true, selected: impact.id)) } label: {
            HStack {
                Image(systemName: impact.subject.kind?.symbol ?? "link").foregroundStyle(theme.colors.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(impact.title).font(theme.fonts.label)
                    Text(impact.message).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }.lineLimit(1)
                Spacer()
                let status = index?.status(impact) ?? .unknown
                Text(status.title).foregroundStyle(status.color)
                Image(systemName: "chevron.right")
            }.contentShape(Rectangle())
        }.buttonStyle(.waylineRow)
    }

    private func header(_ text: String, _ count: Int, impacts: Bool) -> some View {
        HStack {
            Text(text).font(theme.fonts.cardTitle)
            WaylineCountBadge(count)
            Spacer()
            if count > 0 {
                Button(String(localized: "查看全部", table: "Subscriptions")) { review(.init(event: event, impacts: impacts)) }
                    .buttonStyle(.waylineGhost)
            }
        }
    }
}

struct SubscriptionRecent: View {
    @Environment(\.wayline) private var theme
    let item: Subscription
    let index: SubscriptionImpactIndex?
    let show: (UUID) -> Void

    var body: some View {
        if let event = item.history.first(where: { $0.change?.changed == true }), let change = event.change {
            WaylineCard {
                WaylineCardHeader(String(localized: "最近变更", table: "Subscriptions")) {
                    Text(subscriptionTime(event.date)).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
                let visible = change.impacts.compactMap { impact -> (String, SubscriptionImpact.Status)? in
                    let status = index?.status(impact) ?? .unknown
                    if impact.severity == .attention, event.mutedWarnings?.contains(impact.id) == true,
                       status != .broken { return nil }
                    return (impact.title, status)
                }
                if let first = visible.first {
                    let grouped = Dictionary(grouping: visible, by: { $0.1 })
                    let levels = SubscriptionImpact.Status.allCases.filter { grouped[$0] != nil }
                    let counts = levels.map { $0.title + " " + (grouped[$0]?.count ?? 0).formatted() }
                    row(visible.count == 1 ? first.0 + " · " + first.1.title : counts.joined(separator: " · "), event, levels.first)
                }
                if change.count > 0 || change.otherChanged {
                    let parts = change.sections.filter { $0.total > 0 }.map { section in
                        section.kind.itemTitle + " " + SubscriptionChange.Action.allCases.compactMap { action in
                            section.counts[action].map { action == .added || action == .removed ? action.amount($0) : action.title + " " + $0.formatted() }
                        }.joined(separator: " ")
                    }
                    row(parts.isEmpty ? change.settingsSummary : parts.joined(separator: "   "), event, nil)
                }
            }
        }
    }

    private func row(_ text: String, _ event: Subscription.Update, _ status: SubscriptionImpact.Status?) -> some View {
        HStack {
            if let status { Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(status.color) }
            Text(text).lineLimit(2)
            Spacer()
            Button(status != nil ? String(localized: "查看影响", table: "Subscriptions") : String(localized: "查看变更", table: "Subscriptions")) {
                show(event.id)
            }.buttonStyle(.waylineGhost).fixedSize()
        }
    }
}

/// The same dependency may have changed in several retained versions.
struct SubscriptionOutstanding: View {
    let item: Subscription
    let index: SubscriptionImpactIndex
    let show: (UUID) -> Void

    private var issues: [(event: UUID, impact: SubscriptionImpact)] {
        var seen = Set<String>()
        var result = [(UUID, SubscriptionImpact)]()
        for event in item.history {
            guard let change = event.change else { continue }
            for impact in change.impacts where seen.insert(impact.id).inserted && index.status(impact) == .broken {
                result.append((event.id, impact))
            }
        }
        return result
    }

    var body: some View {
        let rows = issues
        if let first = rows.first {
            let title = String(localized: "仍有 \(rows.count) 项个人配置需要处理", table: "Subscriptions")
            WaylineNotice(first.impact.title + " · " + first.impact.message, title: title) {
                if rows.count == 1 {
                    Button(String(localized: "查看影响", table: "Subscriptions")) { show(first.event) }.buttonStyle(.waylineGhost)
                } else {
                    Menu(String(localized: "查看影响", table: "Subscriptions")) {
                        ForEach(rows, id: \.impact.id) { row in
                            Button(row.impact.title + " · " + row.impact.message) { show(row.event) }
                        }
                    }.menuStyle(.button).buttonStyle(.waylineGhost).menuIndicator(.visible)
                }
            }
        }
    }
}
