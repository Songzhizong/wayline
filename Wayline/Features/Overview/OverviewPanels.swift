import SwiftUI
import WaylineApplication
import WaylineDomain

struct DistributionSummary: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let open: (UUID?) -> Void
    let openRules: () -> Void
    let paused: Bool

    struct Counts {
        var rows = 0
        var personal = 0
        var results: [Connection.Result: Int] = [:]
        var hitRate: Int { rows == 0 ? 0 : Int((Double(personal) / Double(rows) * 100).rounded()) }

        init(_ active: [Connection], recent: [Connection] = [], since cutoff: Date) {
            for batch in [active, recent] {
                for row in batch where row.started >= cutoff && !row.isInternal {
                    rows += 1
                    if row.origin == .personal { personal += 1 }
                    results[row.exit.result, default: 0] += 1
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            WaylineCardHeader(String(localized: "流量分流", table: "Overview"), size: .compact)
                .frame(minHeight: theme.metrics.button(.small, fonts: theme.fonts).height)
            Spacer(minLength: 0)
            Button(action: openRules) {
                HStack(spacing: theme.metrics.small) {
                    WaylineSymbolTile(symbol: Destination.rules.icon, color: .purple, compact: true)
                    Text("分流规则")
                    Spacer(minLength: 0)
                    Text(model.ruleStatus).foregroundStyle(theme.colors.accent)
                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(theme.colors.accent)
                }.frame(minHeight: 28).contentShape(Rectangle())
            }.buttonStyle(.waylineRow)
            HStack(spacing: theme.metrics.small) {
                WaylineSymbolTile(symbol: "arrow.triangle.branch", color: .blue, compact: true)
                Text("默认代理模式")
                Spacer(minLength: 0)
                RoutingModeMenu(model: model)
            }
            if model.mode == .global {
                HStack(spacing: theme.metrics.small) {
                    WaylineSymbolTile(symbol: "rectangle.portrait.and.arrow.right", color: .green, compact: true)
                    Text("全局出口").fixedSize()
                    Spacer(minLength: 0)
                    GlobalExitMenu(model: model, style: .compact)
                }
            }
            Spacer(minLength: 0)
            Divider()
            TimelineView(.animation(minimumInterval: 5, paused: paused)) { context in
                statistics(Counts(model.connections.active, recent: model.connections.recent,
                                  since: context.date.addingTimeInterval(-300)))
            }
        }
        .font(theme.fonts.compactBody).lineLimit(1)
    }

    private func statistics(_ counts: Counts) -> some View {
        let results = Connection.Result.allCases.filter { $0 != .unknown || counts.results[$0] != nil }
        return VStack(spacing: theme.metrics.titleGap) {
            HStack {
                Text("最近 5 分钟").foregroundStyle(theme.colors.muted)
                Spacer()
                Button { open(nil) } label: { Text("\(counts.rows) 个连接 ›", tableName: "Overview") }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            }
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(results, id: \.self) { result in
                        let share = Double(counts.results[result, default: 0]) / Double(max(1, counts.rows))
                        let width = geometry.size.width * share
                        color(result)
                            .overlay(Color.black.opacity(theme.increasedContrast ? 0.40 : 0.18))
                            .frame(width: width)
                            .overlay {
                                if width >= 36 {
                                    Text(share, format: .percent.precision(.fractionLength(0)))
                                        .font(.caption2.weight(.regular)).monospacedDigit().foregroundStyle(.white)
                                        .accessibilityHidden(true)
                                }
                            }
                    }
                }
            }.frame(height: 14).background(theme.colors.field).clipShape(RoundedRectangle(cornerRadius: 4))
            HStack(spacing: 3) {
                ForEach(results, id: \.self) { result in
                    if result != .proxy { Spacer(minLength: 0) }
                    HStack(spacing: 3) {
                        Circle().fill(color(result)).frame(width: 8, height: 8)
                        Text(result.localizedTitle)
                        Text(counts.results[result, default: 0].formatted()).monospacedDigit()
                    }.accessibilityElement(children: .combine)
                }
            }.minimumScaleFactor(0.8).frame(minHeight: 20)
            Divider()
            HStack {
                Text("分流规则命中", tableName: "Overview")
                Spacer(minLength: 0)
                Text("\(counts.personal) 次 · \(counts.hitRate)%", tableName: "Overview").monospacedDigit()
            }.foregroundStyle(theme.colors.muted).frame(minHeight: 20)
        }.font(theme.fonts.caption)
    }

    private func color(_ result: Connection.Result) -> Color {
        switch result {
        case .proxy: theme.colors.accent
        case .direct: theme.colors.mint
        case .reject: theme.colors.error
        case .unknown: theme.colors.muted
        }
    }
}

struct RecentConnections: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let open: (UUID?) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let height = theme.metrics.list.compact
            let titleHeight = theme.metrics.button(.small, fonts: theme.fonts).height
            let available = max(height, geo.size.height - titleHeight - height)
            let count = max(1, Int(available / height))
            let rowHeight = min(32, available / CGFloat(count))
            let rows = model.connections.latestConnections(limit: count)
            VStack(spacing: 0) {
                WaylineCardHeader(String(localized: "最近连接", table: "Overview"), size: .compact) {
                    Button(String(localized: "全部 ›", table: "Overview")) { open(nil) }.buttonStyle(.waylineGhost).controlSize(.small)
                }.frame(height: titleHeight)
                WaylineTableHeader(density: .compact, embedded: true) {
                    columns(nil, width: width)
                }
                if rows.isEmpty {
                    WaylineEmptyState(title: String(localized: "暂无连接", table: "Overview"), size: .compact).frame(maxHeight: .infinity)
                }
                ForEach(rows) { row in
                    Button { open(row.id) } label: {
                        columns(row, width: width).frame(height: rowHeight)
                    }.buttonStyle(.waylineRow)
                        .waylineListRow(.compact, separator: row.id != rows.last?.id, radius: theme.metrics.iconRadius)
                        .help(String("\(row.sourceLabel) · \(row.target) · \(row.rule) → \(row.exit.name)"))
                }
            }.font(theme.fonts.compactBody).buttonStyle(.plain)
        }
    }

    private func columns(_ row: WaylineDomain.Connection?, width: CGFloat) -> some View {
        HStack {
            // Leave room for the icon and a full IPv4 address, even in a narrow card.
            HStack(spacing: 4) {
                if let row { ConnectionSourceIcon(item: row, size: 17) }
                Text(verbatim: row?.sourceLabel ?? String(localized: "来源"))
            }.waylineColumn(.init(max(128, width * 0.2)))
            Text(verbatim: row?.hostName ?? String(localized: "目标")).waylineColumn(.init())
            if width > 380 {
                Text(row?.origin.localizedTitle ?? String(localized: "命中规则"))
                    .foregroundStyle(row?.origin == .personal ? theme.colors.accent : theme.colors.muted)
                    .waylineColumn(.init(88))
            }
            HStack(spacing: 5) {
                if let exit = row?.exit, exit.region == nil {
                    Circle().fill(exit.result.color(theme)).frame(width: 7, height: 7).accessibilityHidden(true)
                }
                MemberLabel(row?.exit.name ?? String(localized: "实际出口", table: "Overview"), region: row?.exit.region, size: 15)
            }.waylineColumn(.init(width * 0.23))
        }.lineLimit(1).truncationMode(.middle).padding(.horizontal, 5)
    }
}
