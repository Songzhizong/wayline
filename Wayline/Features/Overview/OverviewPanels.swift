import SwiftUI
import WaylineApplication
import WaylineDomain

struct DistributionSummary: View {
    @Environment(\.wayline) private var theme
    @Bindable var model: OverviewModel
    let open: (UUID?) -> Void
    let openProxies: () -> Void
    let openRules: () -> Void
    let paused: Bool
    @ViewState private var showingGroups = false

    struct Counts {
        var rows = 0
        var personal = 0
        var results: [Connection.Result: Int] = [:]
        var hitRate: Int { rows == 0 ? 0 : Int((Double(personal) / Double(rows) * 100).rounded()) }

        init(_ connections: [Connection], since cutoff: Date) {
            for row in connections where row.started >= cutoff {
                rows += 1
                if row.origin == .personal { personal += 1 }
                results[row.exit.result, default: 0] += 1
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            WaylineCardHeader(String(localized: "流量分流", table: "Overview"), size: .compact) {
                Button { showingGroups = true } label: {
                    HStack(spacing: 4) {
                        Text("常用策略组")
                        Image(systemName: "chevron.down").imageScale(.small)
                    }
                }
                .buttonStyle(.waylineGhost)
                .popover(isPresented: $showingGroups) {
                    GroupControls(model: model, openProxies: {
                        showingGroups = false
                        openProxies()
                    }, compact: false)
                    .padding(theme.metrics.large).frame(width: 440)
                    .onExitCommand { showingGroups = false }
                }
            }
            Spacer(minLength: 0)
            Button(action: openRules) {
                HStack {
                    Text("个人规则")
                    Spacer(minLength: 0)
                    Text(model.ruleStatus).foregroundStyle(theme.colors.accent)
                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(theme.colors.accent)
                }.frame(minHeight: 28).contentShape(Rectangle())
            }.buttonStyle(.waylineRow)
            HStack(spacing: 8) {
                Text("其他流量").fixedSize()
                WaylineSegments(title: String(localized: "其他流量"), values: RoutingMode.allCases, selection: $model.mode,
                                disabledValue: model.profile.isEmpty ? .rule : nil) { $0.localizedTitle }
                    .controlSize(.small)
            }
            if model.mode == .global { GlobalExitMenu(model: model).frame(height: 26) }
            Spacer(minLength: 0)
            Divider()
            TimelineView(.animation(minimumInterval: 5, paused: paused)) { context in
                statistics(Counts(model.connections.overviewConnections, since: context.date.addingTimeInterval(-300)))
            }
        }
        .font(theme.fonts.compactBody).lineLimit(1)
    }

    private func statistics(_ counts: Counts) -> some View {
        let results = Connection.Result.allCases.filter { $0 != .unknown || counts.results[$0] != nil }
        return VStack(spacing: 6) {
            HStack {
                Text("最近 5 分钟").foregroundStyle(theme.colors.muted)
                Spacer()
                Button { open(nil) } label: { Text("\(counts.rows) 个连接 ›", tableName: "Overview") }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            }
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(results, id: \.self) { result in
                        color(result).frame(width: geometry.size.width * CGFloat(counts.results[result, default: 0]) / CGFloat(max(1, counts.rows)))
                    }
                }
            }.frame(height: 8).background(theme.colors.field).clipShape(Capsule())
            HStack(spacing: 3) {
                ForEach(results, id: \.self) { result in
                    if result != .proxy { Spacer(minLength: 0) }
                    HStack(spacing: 3) {
                        Circle().fill(color(result)).frame(width: 8, height: 8)
                        Text(result.localizedTitle)
                        Text(counts.results[result, default: 0].formatted()).monospacedDigit()
                    }.accessibilityElement(children: .combine)
                }
            }.minimumScaleFactor(0.8).frame(minHeight: 22)
            Divider()
            HStack {
                Text("个人规则命中", tableName: "Overview")
                Spacer(minLength: 0)
                Text("\(counts.personal) 次 · \(counts.hitRate)%", tableName: "Overview").monospacedDigit()
            }.foregroundStyle(theme.colors.muted).frame(minHeight: 22)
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
            let gap: CGFloat = 4
            let height = theme.metrics.list.compact
            let count = max(1, Int((geo.size.height - 2 * height - gap) / (height + gap)))
            let rows = model.connections.overviewConnections.sorted { $0.started > $1.started }
            VStack(spacing: gap) {
                WaylineCardHeader(String(localized: "最近连接", table: "Overview"), size: .compact) {
                    Button(String(localized: "全部 ›", table: "Overview")) { open(nil) }.buttonStyle(.waylineGhost).controlSize(.small)
                }
                WaylineTableHeader(density: .compact, embedded: true) {
                    columns(nil, width: width)
                }
                if rows.isEmpty {
                    WaylineEmptyState(title: String(localized: "暂无连接", table: "Overview"), size: .compact).frame(maxHeight: .infinity)
                }
                ForEach(rows.prefix(count)) { row in
                    connectionRow(row, width: width)
                }
            }.font(theme.fonts.compactBody).buttonStyle(.plain)
        }
    }

    private func connectionRow(_ row: WaylineDomain.Connection, width: CGFloat) -> some View {
        Button { open(row.id) } label: {
            columns(row, width: width)
                .frame(minHeight: theme.metrics.list.compact)
        }.buttonStyle(.waylineRow)
            .waylineListRow(.compact, radius: theme.metrics.iconRadius)
            .help(row.process.label + " · " + row.target + " · " + row.rule + " → " + row.exit.name)
    }

    private func columns(_ row: WaylineDomain.Connection?, width: CGFloat) -> some View {
        HStack {
            HStack(spacing: 4) {
                if let row { ConnectionIcon(process: row.process, size: 17) }
                Text(verbatim: row?.process.label ?? String(localized: "应用"))
            }.waylineColumn(.init(width * 0.2))
            Text(verbatim: row?.hostName ?? String(localized: "目标")).waylineColumn(.init())
            if width > 380 {
                Text(row?.origin.localizedTitle ?? String(localized: "命中规则"))
                    .foregroundStyle(row?.origin == .personal ? theme.colors.accent : theme.colors.muted)
                    .waylineColumn(.init(88))
            }
            MemberLabel(row?.exit.name ?? String(localized: "实际出口", table: "Overview"), region: row?.exit.region, size: 15)
                .waylineColumn(.init(width * 0.21))
        }.lineLimit(1).truncationMode(.middle).padding(.horizontal, 5)
    }
}
