import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionFilterChoices: View {
    let choices: [String]
    @Binding var selected: Set<String>
    let label: (String) -> String

    var body: some View {
        ForEach(choices, id: \.self) { choice in
            Toggle(label(choice), isOn: Binding(get: { selected.contains(choice) }, set: { enabled in
                if enabled { selected.insert(choice) } else { selected.remove(choice) }
            }))
        }
    }
}

extension SourceRow {
    var includesDynamicMembers: Bool {
        GroupSettings.includes("include-all-proxies", values) || GroupSettings.includes("include-all-providers", values)
    }
    var sourceType: String { ProxyProviderSettings.labels[type] ?? String(localized: "未知") }
    var groupType: String { GroupSettings.labels[type] ?? displayType(.groups) }
    var behavior: String { RuleProviderSettings.labels[values["behavior"] ?? ""] ?? "—" }
    var sourceFormat: String {
        guard type != "inline" else { return "—" }
        let format = values["format"] ?? "yaml"
        return ["yaml","mrs","text"].contains(format) ? format.uppercased() : "—"
    }
    var sourceInterval: String {
        guard type == "http", let raw = values["interval"], let seconds = Int(raw), seconds > 0 else { return "—" }
        return Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated))
    }
    var terminal: Bool { type == "MATCH" || type == "FINAL" }
    var condition: String {
        if terminal { return String(localized: "其他流量") }
        return ruleSummary?.payload ?? title
    }
}

extension SubscriptionResources {
    func composition(_ row: SourceRow) -> String {
        let members = GroupSettings.list(row.values["proxies"])
        let groups = members.filter { outbound($0)?.kind == .groups }.count
        let nodes = members.filter { outbound($0)?.kind == .nodes }.count
        let pools = GroupSettings.list(row.values["use"]).count
        var parts = [String]()
        if nodes > 0 { parts.append(String(localized: "节点 \(nodes)", table: "Subscriptions")) }
        if groups > 0 { parts.append(String(localized: "子组 \(groups)", table: "Subscriptions")) }
        if members.count > nodes + groups { parts.append(String(localized: "其他 \(members.count - nodes - groups)", table: "Subscriptions")) }
        if pools > 0 { parts.append(String(localized: "集合 \(pools)", table: "Subscriptions")) }
        if row.includesDynamicMembers { parts.append(String(localized: "动态来源", table: "Subscriptions")) }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}

struct SubscriptionResourceList: View {
    @Environment(\.wayline) private var theme
    let resources: SubscriptionResources
    let kind: ResourceKind
    let catalog: ConfigurationCatalog?
    @Binding var filter: SubscriptionResources.Filter
    @Binding var locate: SubscriptionResources.Key?
    let open: (Int, [Int]) -> Void
    @ViewState private var selected: Int?
    @ViewState private var descending: Bool?
    @ViewState private var page = 0
    @ViewState private var order = [Int]()
    @ViewState private var loaded: Request?
    @ViewState private var types = [String]()
    @FocusState private var searching: Bool
    @FocusState private var listFocused: Bool

    private struct Request: Equatable {
        let version: UUID
        let filter: SubscriptionResources.Filter
        let descending: Bool?
        let locate: SubscriptionResources.Key?
    }

    private var request: Request {
        Request(version: resources.document.version, filter: filter, descending: descending, locate: locate)
    }
    private var rows: [SourceRow] { resources.document[kind] }
    private var rules: Bool { kind == .rules }
    private var filtered: Bool { filter != .init() }
    private var size: Int { SubscriptionResources.pageSize }
    private var pages: Int { max(1, (order.count + size - 1) / size) }
    private var placeholder: String {
        switch kind {
        case .groups: String(localized: "搜索策略组或成员", table: "Subscriptions")
        case .rules: String(localized: "搜索规则类型、匹配内容或出口", table: "Subscriptions")
        default: String(localized: "搜索集合名称", table: "Subscriptions")
        }
    }

    var body: some View {
        let current = request
        VStack(spacing: 10) {
            HStack {
                WaylineSearchField(title: placeholder, query: $filter.query, focus: $searching)
                filters
                if filtered { WaylineClearFilters { filter = .init() } }
            }
            if rules, let scope = filter.referringRules {
                HStack {
                    Text("引用规则", tableName: "Subscriptions")
                    WaylineCountBadge(scope.count, size: .compact)
                    Button("清除筛选") { filter.referringRules = nil }.buttonStyle(.waylineGhost)
                    Spacer()
                }
            }
            if loaded != current {
                WaylineLoadingState(String(localized: "正在读取资源…", table: "Subscriptions"), style: .local, delayed: true)
            } else if order.isEmpty {
                WaylineEmptyState(title: filtered ? String(localized: "没有匹配项") :
                    String(localized: "暂无\(kind.itemTitle)"), symbol: kind.symbol,
                    reset: filtered ? .init { filter = .init() } : nil)
            } else {
                GeometryReader { frame in
                    let wide = frame.size.width >= 570
                    VStack(spacing: 0) {
                        columns(nil, wide: wide).font(theme.fonts.label).padding(.horizontal, 8).frame(height: 30)
                            .background(theme.colors.muted.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        table(wide: wide)
                    }
                }
                SubscriptionDetailsBar(enabled: selected != nil) {
                    if let selected { open(selected, order) }
                }
                if rules && pages > 1 {
                    HStack(spacing: 14) {
                        Button(String(localized: "上一页"), systemImage: "chevron.left") {
                            selected = nil; page -= 1
                        }.disabled(page == 0)
                        Text("第 \(page + 1) / \(pages) 页", tableName: "Subscriptions").monospacedDigit()
                        Button(String(localized: "下一页"), systemImage: "chevron.right") {
                            selected = nil; page += 1
                        }.disabled(page + 1 == pages)
                    }.buttonStyle(.waylineSecondary)
                }
            }
        }
        .background { Button("查找") { searching = true }.keyboardShortcut("f").hidden() }
        .task(id: current) {
            guard loaded != current else { return }
            do {
                let ids = try await resources.rows(kind, filter: current.filter, byReferences: current.descending)
                try Task.checkCancellation()
                guard current == request else { return }
                types = Set(rows.map { $0.displayType(kind) }).union(filter.types).sorted()
                order = ids
                selected = nil
                page = 0
                if let target = locate, target.kind == kind, let position = ids.firstIndex(of: target.index) {
                    selected = target.index
                    page = rules ? position / size : 0
                }
                locate = nil
                loaded = request
            } catch { /* Only cancellation can interrupt an in-memory search. */ }
        }
    }

    private var filters: some View {
        let count = filter.types.count + filter.behaviors.count + (filter.referenced == nil ? 0 : 1)
        return WaylineFilterMenu(title: count == 0 ? String(localized: "筛选", table: "Subscriptions") :
            String(localized: "筛选 \(count)", table: "Subscriptions"), style: .standard) {
            SubscriptionFilterChoices(choices: types, selected: $filter.types) {
                kind.isProvider ? ProxyProviderSettings.labels[$0] ?? $0 : GroupSettings.labels[$0] ?? $0
            }
            if kind == .ruleProviders {
                Divider()
                SubscriptionFilterChoices(choices: RuleProviderSettings.behaviors, selected: $filter.behaviors) {
                    RuleProviderSettings.labels[$0] ?? $0
                }
            }
            if !rules {
                Divider()
                Picker(String(localized: "引用状态", table: "Subscriptions"), selection: $filter.referenced) {
                    Text("全部类型").tag(nil as Bool?)
                    Text("有引用", tableName: "Subscriptions").tag(true as Bool?)
                    Text("无引用", tableName: "Subscriptions").tag(false as Bool?)
                }.pickerStyle(.inline)
            }
            if filtered { Divider(); Button("清除筛选") { filter = .init() } }
        }
    }

    private func rowMenu(_ id: Int) -> some View {
        Button(String(localized: "查看详情")) { open(id, order) }
    }

    private func table(wide: Bool) -> some View {
        let ids = rules ? Array(order.dropFirst(page * size).prefix(size)) : order
        return ScrollViewReader { proxy in
            List(Array(ids.enumerated()), id: \.element, selection: $selected) { index, id in
                columns(rows[id], wide: wide).frame(minHeight: 28).contentShape(Rectangle())
                    .modifier(WaylineRowSelection(stripedRowIndex: index, selected: selected == id, focused: listFocused) {
                        NSHostingMenu(rootView: rowMenu(id))
                    }).tag(id)
            }
            .focused($listFocused)
            .listStyle(.plain).scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: Int.self) { ids in
                if let row = ids.first { rowMenu(row) }
            } primaryAction: { ids in
                if let row = ids.first { open(row, order) }
            }
            .onKeyPress(.return) {
                guard let selected else { return .ignored }
                open(selected, order)
                return .handled
            }
            .id(page)
            .onAppear { if let selected { proxy.scrollTo(selected, anchor: .center) } }
        }
    }

    private func columns(_ row: SourceRow?, wide: Bool) -> some View {
        HStack(spacing: 8) {
            if rules {
                Text(row.map { String($0.id + 1) } ?? String(localized: "序号"))
                    .monospacedDigit().frame(width: 46, alignment: .leading)
                HStack(spacing: 4) {
                    Text(row?.displayType(.rules) ?? String(localized: "规则类型", table: "Subscriptions"))
                    if row?.terminal == true { WaylineTag(String(localized: "兜底"), kind: .highlighted) }
                }.frame(width: wide ? 142 : 112, alignment: .leading)
                Text(row?.condition ?? String(localized: "匹配内容", table: "Subscriptions"))
                    .frame(maxWidth: .infinity, alignment: .leading).help(row?.condition ?? "")
                HStack(spacing: 4) {
                    if let row, let target = resources.targets(.init(.rules, row.id)).first(where: { !$0.kind.isProvider }) {
                        Image(systemName: target.kind.symbol).foregroundStyle(target.kind.tint)
                    }
                    Text(row.map { $0.ruleSummary?.target ?? "—" } ?? String(localized: "目标出口", table: "Subscriptions"))
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 5) {
                    if let row {
                        Image(systemName: kind.symbol).foregroundStyle(kind.tint)
                        Text(verbatim: row.title).help(row.title)
                        if kind == .groups {
                            if resources.fallback?.index == row.id { WaylineTag(String(localized: "兜底"), kind: .highlighted) }
                            if resources.adjustment(row, in: catalog) != nil {
                                WaylineTag(String(localized: "已调整", table: "Subscriptions"), kind: .highlighted)
                            }
                        }
                    } else { Text(kind.itemTitle) }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if kind == .groups {
                    Text(row?.groupType ?? String(localized: "策略类型", table: "Subscriptions")).frame(width: 100, alignment: .leading)
                    let text = row.map(resources.composition) ?? String(localized: "成员构成", table: "Subscriptions")
                    Text(text).frame(maxWidth: .infinity, alignment: .leading).help(text)
                } else {
                    Text(row?.sourceType ?? String(localized: "来源类型", table: "Subscriptions")).frame(width: 70, alignment: .leading)
                    if kind == .proxyProviders {
                        Text(row.map { $0.type == "inline" ? $0.payloadCount.formatted() : String(localized: "未知") } ??
                             String(localized: "节点数", table: "Subscriptions")).frame(width: 74, alignment: .leading)
                    } else {
                        Text(row?.behavior ?? String(localized: "行为", table: "Subscriptions")).frame(width: 84, alignment: .leading)
                        if wide { Text(row?.sourceFormat ?? String(localized: "格式", table: "Subscriptions")).frame(width: 60, alignment: .leading) }
                    }
                    if wide {
                        Text(row?.sourceInterval ?? String(localized: "更新间隔")).frame(width: 100, alignment: .leading)
                    }
                }
                Group {
                    if let row { Text(resources.count(.init(kind, row.id)).formatted()).monospacedDigit() }
                    else {
                        Button { descending = descending == nil ? true : descending == true ? false : nil } label: {
                            HStack(spacing: 3) {
                                Text("引用次数", tableName: "Subscriptions")
                                Image(systemName: descending.map { $0 ? "chevron.down" : "chevron.up" } ?? "chevron.up.chevron.down")
                            }
                        }.buttonStyle(.plain)
                    }
                }.frame(width: 95, alignment: .trailing)
            }
        }.lineLimit(1).minimumScaleFactor(0.82)
    }
}
