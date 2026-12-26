import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionHistory: View {
    @Environment(\.wayline) private var theme
    let store: SubscriptionStore
    var source: Subscription?
    @ViewState private var showingAll = false
    private var showSource: Bool { source == nil && store.items.count > 1 }

    private var title: String {
        guard let source else { return String(localized: "最近更新", table: "Subscriptions") }
        return source.isLocal ? String(localized: "导入记录", table: "Subscriptions") : String(localized: "更新记录")
    }

    var body: some View {
        WaylineCard {
            WaylineCardHeader(title) {
                Button { showingAll = true } label: {
                    HStack(spacing: 4) {
                        Text("查看全部")
                        Image(systemName: "chevron.right").font(theme.fonts.caption.bold())
                    }
                }.buttonStyle(.waylineGhost).controlSize(.small)
            }
            rows(store.updateHistory(limit: showSource ? 3 : 5))
        }
        .sheet(isPresented: $showingAll) { historyDialog { showingAll = false } }
    }

    func historyDialog(close: @escaping () -> Void) -> some View {
        FrostDialog(size: source == nil ? .editor : .standard, title: title,
                    subtitle: source == nil ? "" : String(localized: "按时间从新到旧排列，最多保留 100 条", table: "Subscriptions"),
                    symbol: "clock.arrow.circlepath", source: source.map { store.displayLabel(for: $0) },
                    primary: String(localized: "完成"), submit: close) {
            DialogSection { rows(store.updateHistory(source: source?.id)) }
        }
    }

    @ViewBuilder private func rows(_ entries: [SubscriptionStore.HistoryEntry]) -> some View {
        if entries.isEmpty {
            WaylineEmptyState(title: String(localized: "暂无更新记录", table: "Subscriptions"), size: .compact)
        } else {
            LazyVStack(spacing: 0) {
                WaylineTableHeader(density: .compact) {
                    HStack {
                        Text("时间").waylineColumn(.init())
                        if showSource { Text(Destination.subscriptions.localizedTitle).waylineColumn(.init()) }
                        Text("方式", tableName: "Subscriptions").waylineColumn(.init())
                        Text("结果", tableName: "Subscriptions").waylineColumn(.init())
                        Text("大小", tableName: "Subscriptions").waylineNumberColumn(74)
                    }.padding(.horizontal, 8)
                }
                ForEach(entries) { entry in
                    let event = entry.event
                    HStack {
                        Text(subscriptionTime(event.date)).monospacedDigit().waylineColumn(.init())
                        if showSource {
                            Text(entry.name).truncationMode(.middle).help(entry.name).waylineColumn(.init())
                        }
                        Text(entry.local ? String(localized: "文件导入", table: "Subscriptions") : event.automatic ? String(localized: "自动更新") : String(localized: "手动更新", table: "Subscriptions")).waylineColumn(.init())
                        result(event.result).waylineColumn(.init())
                        Text(verbatim: event.sizeKB.map { "\($0) KB" } ?? "—").waylineNumberColumn(74)
                    }
                    .padding(.horizontal, 8).lineLimit(1).minimumScaleFactor(0.8)
                    .waylineListRow(separator: event.id != entries.last?.id, interactive: false)
                }
            }
        }
    }

    @ViewBuilder private func result(_ result: Subscription.Update.Result) -> some View {
        switch result {
        case .downloaded: WaylineStatusBadge(.init(String(localized: "成功"), .success), style: .inline, marker: .symbol)
        case .failed(let reason): WaylineStatusBadge(.init(String(localized: "失败"), .error), style: .inline, marker: .symbol).help(reason.message)
        case .timeout: WaylineStatusBadge(.init(String(localized: "超时"), .error), style: .inline, marker: .symbol)
        case .unchanged: WaylineStatusBadge(.init(String(localized: "无变化"), .neutral), style: .inline, marker: .symbol)
        }
    }
}
