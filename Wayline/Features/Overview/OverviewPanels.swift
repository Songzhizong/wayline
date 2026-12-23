import SwiftUI
import WaylineApplication
import WaylineDomain

struct OverviewProfile: View {
    @Environment(\.wayline) private var theme
    @Bindable var model: OverviewModel
    let store: SubscriptionStore
    let open: () -> Void

    var body: some View {
        let item = store.items.first { $0.id == model.current?.id }
        VStack(alignment: .leading, spacing: 9) {
            WaylineCardHeader(String(localized: "当前配置"), size: .compact) {
                if let item, !item.isLocal {
                    Button("更新订阅", systemImage: "arrow.clockwise") { store.refresh(item.id) }
                        .buttonStyle(.waylineIcon).controlSize(.small).waylineLoading(store.busy.contains(item.id)).help("更新订阅")
                }
                Button(String(localized: "管理 ›", table: "Overview"), action: open).buttonStyle(.waylineGhost).controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    WaylinePickerMenu(style: .inline) {
                        ConfigurationOptions(title: String(localized: "当前配置"), choices: model.choices, selection: $model.profile,
                                             reset: "", label: { model.label($0) })
                    } label: {
                        if let item {
                            ProfileArtwork(local: item.isLocal, size: 32)
                        } else {
                            Image(systemName: "square.3.layers.3d").foregroundStyle(theme.colors.accent)
                        }
                        Text(verbatim: model.label(model.profile)).font(theme.fonts.label)
                    }.accessibilityLabel("当前配置").accessibilityValue(model.label(model.profile))
                        .help(model.label(model.profile))
                    Spacer(minLength: 0)
                    if let remaining = item?.usage?.remaining {
                        Text("剩余 \(remaining.formatted(.number.precision(.fractionLength(0...1)))) GiB", tableName: "Overview")
                            .font(theme.fonts.caption).foregroundStyle(theme.colors.muted).fixedSize()
                    }
                }
                if let item, let usage = item.usage, usage.remaining != nil {
                    UsageBar(usage: usage, failed: item.failed).font(theme.fonts.compactBody)
                } else if let current = model.current {
                    Text("\(current.nodes.count) 个节点 · \(current.ruleSets.count) 个规则集", tableName: "Overview")
                } else {
                    Button(model.profile.isEmpty ? String(localized: "选择或导入配置…", table: "Overview") : String(localized: "查看配置"), action: open)
                        .buttonStyle(.waylineGhost).controlSize(.small)
                }
                if let item {
                    HStack {
                        if let expiry = item.expiresAt?.formatted(date: .numeric, time: .omitted) ?? item.expiry {
                            Text(expiry + String(localized: " 到期", table: "Overview"))
                        }
                        Spacer(minLength: 0)
                        if let status = item.updateStatus(busy: store.busy.contains(item.id)),
                           status.tone == .progress || item.failed {
                            WaylineStatusBadge(status, style: .text, size: .compact)
                        } else if let last = item.history.first {
                            Text(subscriptionTime(last.date) + item.updateTimeSuffix)
                        }
                    }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
            }.lineLimit(1).frame(maxHeight: .infinity)
        }.buttonStyle(.plain)
    }
}

struct DistributionSummary: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let open: (UUID?) -> Void
    let openProxies: () -> Void
    @ViewState private var showingGroups = false

    private struct Counts {
        var rows = 0
        var proxy = 0
        var direct = 0
        var personal = 0
        var rejected = 0
        var total: Int { max(1, proxy + direct + personal) }

        @MainActor init(_ store: ConnectionStore, since cutoff: Date) {
            for batch in [store.active, store.recent] {
                for row in batch where row.started >= cutoff {
                    rows += 1
                    if row.origin == .personal { personal += 1 }
                    switch row.exit.result {
                    case .proxy where row.origin != .personal: proxy += 1
                    case .direct: direct += 1
                    case .reject: rejected += 1
                    default: break
                    }
                }
            }
        }
    }

    var body: some View {
        let counts = Counts(model.connections, since: .now.addingTimeInterval(-300))
        return VStack(alignment: .leading, spacing: 8) {
            WaylineCardHeader(String(localized: "分流概况", table: "Overview"), size: .compact) {
                Button("常用策略组") { showingGroups = true }
                    .buttonStyle(.waylineGhost).controlSize(.small)
                    .popover(isPresented: $showingGroups) {
                        GroupControls(model: model, openProxies: {
                            showingGroups = false
                            openProxies()
                        }, compact: false)
                        .padding(theme.metrics.large).frame(width: 440)
                        .onExitCommand { showingGroups = false }
                    }
                Button(String(localized: "查看连接 ›", table: "Overview")) { open(nil) }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            }
            Text("最近 5 分钟").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            HStack(spacing: 0) {
                metric(Connection.Result.proxy.localizedTitle, counts.proxy)
                metric(String(localized: "直连"), counts.direct)
                metric(String(localized: "个人规则"), counts.personal)
            }
            GeometryReader { geometry in
                Group {
                    if counts.rows == 0 {
                        Rectangle().fill(theme.colors.field)
                    } else {
                        HStack(spacing: 0) {
                            Rectangle().fill(theme.colors.accent)
                                .frame(width: geometry.size.width * CGFloat(counts.proxy) / CGFloat(counts.total))
                            Rectangle().fill(theme.colors.field)
                                .frame(width: geometry.size.width * CGFloat(counts.direct) / CGFloat(counts.total))
                            Rectangle().fill(theme.colors.mint)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
                .clipShape(Capsule())
            }.frame(height: 7)
            HStack {
                Text("拒绝 \(counts.rejected)", tableName: "Overview")
                Spacer()
                Text("个人规则命中率 \(counts.rows == 0 ? 0 : Int((Double(counts.personal) / Double(counts.rows) * 100).rounded()))%", tableName: "Overview")
            }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
        }
    }

    private func metric(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            Text(String(value)).font(theme.fonts.label).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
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
            let rows = (model.connections.active + model.connections.recent).sorted { $0.started > $1.started }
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
