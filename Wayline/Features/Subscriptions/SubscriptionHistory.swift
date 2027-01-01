import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionHistory: View {
    @Environment(\.wayline) private var theme
    let source: Subscription
    let index: SubscriptionImpactIndex?
    var focus: UUID?
    var restore: (() -> Void)?
    @ViewState private var filter = Filter.all
    @ViewState private var query = ""
    @ViewState private var method: Subscription.Update.Method?
    @ViewState private var outcome: Subscription.Update.Outcome?
    @ViewState private var since = 0
    @ViewState private var expanded: UUID?
    @ViewState private var review: SubscriptionReview?
    @FocusState private var searching: Bool

    private enum Filter: CaseIterable {
        case all, changes, impacts, failures
        var title: String {
            switch self {
            case .all: String(localized: "全部")
            case .changes: String(localized: "有变更", table: "Subscriptions")
            case .impacts: String(localized: "有影响", table: "Subscriptions")
            case .failures: String(localized: "失败")
            }
        }
        func accepts(_ event: Subscription.Update) -> Bool {
            switch self {
            case .all: true
            case .changes: event.hasChanges == true
            case .impacts: event.change?.impacts.isEmpty == false
            case .failures: event.result.problem != nil
            }
        }
    }

    private struct Row: Identifiable {
        let event: Subscription.Update
        var id: UUID { event.id }
        var times: [Date]
        var hit: String?
    }

    private func match(_ event: Subscription.Update, _ search: SubscriptionSearch) -> String? {
        if let change = event.change {
            for section in change.sections {
                for item in section.items {
                    if let hit = item.match(search, kind: section.kind) { return hit }
                }
            }
            if let impact = change.impacts.first(where: { search.matches($0.searchText) }) { return impact.title + " · " + impact.message }
        }
        let label = [event.resultLabel, event.method(local: source.isLocal), event.result.problem ?? ""].joined(separator: " ")
        return search.matches(label) ? label : nil
    }

    private var rows: [Row] {
        let search = SubscriptionSearch(query)
        var result = [Row]()
        var join = false
        let start = Calendar.current.date(byAdding: .day, value: -since, to: .now)
        for event in source.history {
            guard filter.accepts(event), method == nil || event.method(isLocal: source.isLocal) == method,
                  outcome == nil || event.outcome == outcome,
                  since == 0 || event.date >= (start ?? .distantPast) else { join = false; continue }
            let hit = search.words.isEmpty ? nil : match(event, search)
            if hit == nil && !search.words.isEmpty { join = false; continue }
            let auto = event.method(isLocal: source.isLocal) == .automatic && event.result == .unchanged
            if auto && join, let last = result.last, Calendar.current.isDate(last.event.date, inSameDayAs: event.date) {
                result[result.count - 1].times.append(event.date)
            } else {
                result.append(.init(event: event, times: [event.date], hit: hit))
            }
            join = auto
        }
        return result
    }

    var body: some View {
        let days = Dictionary(grouping: rows) { Calendar.current.startOfDay(for: $0.event.date) }
        VStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { tabs.fixedSize(); tools.frame(minWidth: 210) }
                VStack(spacing: 8) { tabs; tools }
            }
            if let previous = source.previousVersion, let restore,
               !source.history.contains(where: { $0.id == previous.eventID }) {
                DisclosureGroup(String(localized: "可恢复版本", table: "Subscriptions")) {
                    HStack {
                        if let date = previous.date { Text(date, format: .dateTime.year().month().day().hour().minute()) }
                        Spacer()
                        restoreButton(restore)
                    }
                }
            }
            if days.isEmpty {
                WaylineEmptyState(title: source.history.isEmpty ? String(localized: "暂无更新记录", table: "Subscriptions") :
                                    String(localized: "没有匹配项"), symbol: "magnifyingglass", artwork: source.history.isEmpty ? RoutingGlyph.history.image : nil,
                                  reset: source.history.isEmpty ? nil : .init { clear() })
            } else {
                ScrollViewReader { proxy in
                    WaylineScrollView(parentInset: 16) {
                        LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                                let events = days[day] ?? []
                                Section {
                                    ForEach(events) { row in
                                        entry(row, proxy: proxy)
                                            .padding(.top, 32)
                                            .id("update-" + row.id.uuidString)
                                            .padding(.top, -32)
                                        theme.listDivider
                                    }
                                } header: {
                                    HStack {
                                        if Calendar.current.isDateInToday(day) { Text("今天") }
                                        else if Calendar.current.isDateInYesterday(day) { Text("昨天") }
                                        else { Text(day, format: .dateTime.year().month().day().weekday()) }
                                        Spacer()
                                        Text("\(events.reduce(0) { $0 + $1.times.count }) 次更新", tableName: "Subscriptions")
                                    }.font(theme.fonts.label).padding(.horizontal, 10).padding(.vertical, 6)
                                        .background(theme.colors.page).background(.thickMaterial)
                                }
                            }
                        }
                    }
                    .task(id: focus) {
                        guard let focus else { return }
                        expanded = focus
                        guard source.history.first?.id != focus else { return }
                        await Task.yield()
                        proxy.scrollTo("update-" + focus.uuidString, anchor: .top)
                    }
                }
            }
        }
        .sheet(item: $review) { request in
            if let change = request.event.change {
                SubscriptionReviewDialog(source: source, request: request, change: change, index: index)
            }
        }
    }

    private var tabs: some View {
        HStack(spacing: 12) {
            ForEach(Filter.allCases, id: \.self) { value in
                Button { filter = value } label: {
                    HStack(spacing: 4) {
                        Text(value.title).font(theme.fonts.secondaryNavigation)
                        WaylineCountBadge(source.history.filter(value.accepts).count, size: .compact)
                    }.fixedSize().padding(.vertical, 6)
                        .foregroundStyle(filter == value ? theme.colors.accent : theme.colors.ink)
                        .overlay(alignment: .bottom) { if filter == value { Rectangle().fill(theme.colors.accent).frame(height: 2) } }
                }.buttonStyle(.plain)
            }
        }
    }

    private var tools: some View {
        HStack {
            WaylineSearchField(title: String(localized: "搜索更新记录", table: "Subscriptions"), query: $query, focus: $searching)
                .background { Button("查找") { searching = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true) }
            WaylineFilterMenu(title: String(localized: "筛选", table: "Subscriptions"), style: .standard) {
                Picker(String(localized: "方式", table: "Subscriptions"), selection: $method) {
                    Text("全部").tag(Subscription.Update.Method?.none)
                    ForEach(methods, id: \.self) { value in Text(value.title).tag(Optional(value)) }
                }.pickerStyle(.inline)
                Divider()
                Picker(String(localized: "更新结果", table: "Subscriptions"), selection: $outcome) {
                    Text("全部").tag(Subscription.Update.Outcome?.none)
                    ForEach(Subscription.Update.Outcome.allCases, id: \.self) { value in Text(value.title).tag(Optional(value)) }
                }.pickerStyle(.inline)
                Divider()
                Picker("时间", selection: $since) {
                    Text("全部").tag(0)
                    ForEach([1, 7, 30], id: \.self) { days in Text("近 \(days) 天", tableName: "Subscriptions").tag(days) }
                }.pickerStyle(.inline)
            }.fixedSize()
            if method != nil || outcome != nil || since > 0 { WaylineClearFilters { clear() } }
        }
    }

    private var methods: [Subscription.Update.Method] {
        source.isLocal ? [.file, .restoration] : [.automatic, .manual, .replacement, .restoration]
    }

    private func clear() { method = nil; outcome = nil; filter = .all; query = ""; since = 0 }

    private func restoreButton(_ action: @escaping () -> Void) -> some View {
        Button(String(localized: "恢复上一版本", table: "Subscriptions"), systemImage: "clock.arrow.circlepath", action: action)
            .buttonStyle(.waylineSecondary).controlSize(.regular)
    }

    private func entry(_ row: Row, proxy: ScrollViewProxy) -> some View {
        let event = row.event
        let change = event.change
        let failed = event.result.problem != nil
        let open = expanded == row.id
        let alert = change?.impacts.contains { $0.severity != .information } == true
        let noChange = event.result == .unchanged
        return VStack(spacing: 0) {
            Button {
                let switching = expanded != nil && !open
                expanded = open ? nil : row.id
                if switching {
                    Task { @MainActor in
                        await Task.yield()
                        if expanded == row.id { proxy.scrollTo("update-" + row.id.uuidString, anchor: .top) }
                    }
                }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: failed ? "xmark.circle.fill" : alert ? "exclamationmark.triangle.fill" :
                            noChange ? "minus.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(failed ? theme.colors.error : alert ? theme.colors.warning :
                            noChange ? theme.colors.muted : theme.colors.success).font(theme.fonts.section)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            if row.times.count > 1 {
                                Text("连续 \(row.times.count) 次自动更新无变化", tableName: "Subscriptions")
                            } else {
                                Text(event.resultLabel).font(theme.fonts.label)
                                Text(event.method(local: source.isLocal)).foregroundStyle(theme.colors.muted)
                            }
                            if row.id == source.previousVersion?.eventID {
                                WaylineTag(String(localized: "可恢复版本", table: "Subscriptions"))
                            } else if row.id == source.currentEvent?.id {
                                WaylineTag(String(localized: "当前版本", table: "Subscriptions"), kind: .highlighted)
                            }
                        }
                        if let hit = row.hit ?? event.result.problem { Text(hit).font(theme.fonts.caption).help(hit) }
                        else if let change {
                            Text(change.summary).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        }
                    }.lineLimit(1)
                    Spacer(minLength: 4)
                    if row.times.count > 1, let last = row.times.last {
                        Text(last, style: .time)
                        Text(verbatim: "–")
                    }
                    Text(event.date, style: .time).monospacedDigit()
                    Image(systemName: open ? "chevron.down" : "chevron.right").foregroundStyle(theme.colors.muted)
                }.padding(.horizontal, 9).frame(minHeight: 38).padding(.vertical, 3)
                    .contentShape(Rectangle()).waylineListRow(selected: open, separator: false, radius: 7)
            }.buttonStyle(.waylineRow)
            if open {
                VStack(alignment: .leading, spacing: 9) {
                    if event.id == source.previousVersion?.eventID, let restore { restoreButton(restore) }
                    if let change {
                        SubscriptionBreakdown(event: event, change: change, index: index) { review = $0 }
                    } else if event.hasChanges == true || (event.hasChanges == nil && !failed && !noChange) {
                        Text("此记录没有保留变更明细。", tableName: "Subscriptions")
                    }
                    if let problem = event.result.problem {
                        WaylineNotice(problem, kind: .error)
                    }
                    if row.times.count > 1 {
                        Text(row.times.map { $0.formatted(date: .omitted, time: .standard) }.joined(separator: "  ·  "))
                    }
                    DisclosureGroup(String(localized: "更新信息", table: "Subscriptions")) {
                        WaylineInfoRow(String(localized: "方式", table: "Subscriptions"), value: event.method(local: source.isLocal))
                        WaylineInfoRow(String(localized: "更新时间", table: "Subscriptions"),
                                       value: event.date.formatted(date: .abbreviated, time: .standard))
                        if let size = event.sizeKB {
                            WaylineInfoRow(String(localized: "文件大小", table: "Subscriptions"), value: "\(size) KB")
                        }
                    }.disclosureGroupStyle(WaylineDisclosureStyle())
                }.padding(10)
            }
        }
    }
}

extension SubscriptionChange {
    var settingsSummary: String {
        let title = String(localized: "其他配置变化", table: "Subscriptions")
        guard let changedSettings, changedSettings != ["…"] else { return title }
        return title + " · " + changedSettings.joined(separator: ", ")
    }

    var summary: String {
        if !impacts.isEmpty {
            return SubscriptionImpact.Severity.allCases.compactMap { level -> String? in
                let count = impacts.filter { $0.severity == level }.count
                return count == 0 ? nil : level.title + " " + count.formatted()
            }.joined(separator: " · ")
        }
        let list = sections.filter { $0.total > 0 }.map { $0.kind.itemTitle + " " + $0.total.formatted() }
        return list.isEmpty ? settingsSummary : list.joined(separator: " · ")
    }
}
