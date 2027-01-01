import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionNodeList: View {
    @Environment(\.wayline) private var theme
    @Environment(\.waylineNotify) private var notify
    @Environment(OverviewModel.self) private var model
    let resources: SubscriptionResources
    private var document: SourceDocument { resources.document }
    let catalog: ConfigurationCatalog?
    @Binding var filter: SubscriptionNodeFilter?
    @Binding var criteria: SubscriptionResources.Filter
    @Binding var favoritesOnly: Bool
    let open: (SourceRow, [Int]) -> Void
    @ViewState private var selection: SelectionRequest?
    @ViewState private var grouped = false
    @ViewState private var folded = Set<String>()
    @ViewState private var selected = Set<Int>()
    @ViewState private var order: Column?
    @ViewState private var descending = false
    @ViewState private var entries = [Entry]()
    @ViewState private var types = [String]()
    @ViewState private var loaded: Key?
    @FocusState private var searching: Bool
    @FocusState private var listFocused: Bool

    private struct Key: Equatable {
        let version: UUID
        let catalog: UUID?
        let criteria: SubscriptionResources.Filter
    }
    private var key: Key { .init(version: document.version, catalog: catalog?.snapshotID, criteria: criteria) }

    private struct Entry: Identifiable {
        let row: SourceRow
        let token: String
        let node: ProxyNode?
        let region: ServerRegion
        let endpoint: String
        var id: Int { row.id }
    }
    private enum Column { case name, type, endpoint, delay }

    private var filtered: Bool { criteria != .init() || favoritesOnly || filter != nil }
    private var results: [Entry] {
        var list = entries.filter { entry in
            if let filter, filter.ids.contains(entry.token) == filter.excluding { return false }
            return !favoritesOnly || model.nodes.favorites.contains(entry.token)
        }
        guard let order else { return list }
        let delays = order == .delay ? model.nodes.sortingDelays : [:]
        let trials = model.nodes.customMeasurements
        list.sort { left, right in
            let a = descending ? right : left
            let b = descending ? left : right
            switch order {
            case .name: return a.row.title.localizedStandardCompare(b.row.title) == .orderedAscending
            case .type: return a.row.protocolName < b.row.protocolName
            case .endpoint: return a.endpoint.localizedStandardCompare(b.endpoint) == .orderedAscending
            case .delay:
                guard !trials.contains(left.token), let x = delays[left.token] else { return false }
                guard !trials.contains(right.token), let y = delays[right.token] else { return true }
                return descending ? x > y : x < y
            }
        }
        return list
    }

    var body: some View {
        let rows = loaded == key ? results : []
        let chosen = rows.filter { selected.contains($0.id) }
        let targets = (chosen.isEmpty ? rows : chosen).compactMap(\.node)
        let running = model.nodes.measuring && catalog?.subscriptionNodes.contains { model.nodes.batchIDs.contains($0.id) } == true
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { search.frame(minWidth: 140); controls(targets, selected: !chosen.isEmpty, running: running).fixedSize() }
                VStack { search; HStack { controls(targets, selected: !chosen.isEmpty, running: running) } }
            }
            if let filter {
                HStack {
                    Text(filter.title).lineLimit(1)
                    WaylineClearFilters { self.filter = nil; selected.removeAll() }
                    Spacer()
                }.font(theme.fonts.compactBody)
            }
            if running {
                HStack {
                    Text("正在检测", tableName: "Subscriptions").foregroundStyle(theme.colors.accent)
                    SubscriptionProgress()
                }
            }
            if loaded != key {
                WaylineLoadingState(String(localized: "正在读取资源…", table: "Subscriptions"), style: .local, delayed: true)
            } else if rows.isEmpty {
                WaylineEmptyState(title: filtered ? String(localized: "没有匹配项") : String(localized: "暂无节点", table: "Subscriptions"),
                                  symbol: filtered ? "magnifyingglass" : "server.rack", reset: filtered ? .init { clear() } : nil)
            } else {
                HStack {
                    Text("筛选结果 \(rows.count) · 已选 \(chosen.count)", tableName: "Subscriptions")
                    Button(selectionText("服务选线"), systemImage: "arrow.triangle.branch") {
                        selection = .init(source: document.id.uuidString, scope: rows.map(\.token), selected: chosen.map(\.token))
                    }.buttonStyle(.waylineGhost).controlSize(.small)
                    Spacer()
                    Text(model.settings.settings.kernel.speedTest.effectiveURL).lineLimit(1).truncationMode(.middle)
                }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                GeometryReader { frame in
                    let wide = frame.size.width >= (filter?.snapshot == nil ? 510 : 600)
                    VStack(spacing: 0) {
                        header(wide).padding(.horizontal, 8).frame(height: 30)
                            .background(theme.colors.muted.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        table(rows, wide: wide)
                    }
                }
                SubscriptionDetailsBar(enabled: chosen.count == 1) {
                    if let entry = chosen.first { show(entry.row, in: rows) }
                }
            }
        }
        .sheet(item: $selection) { ServiceSelectionView(model: model, request: $0) }
        .task(id: key) { await load(key) }
        .onChange(of: favoritesOnly) { selected.removeAll() }
        .onChange(of: filter?.title) { selected.removeAll() }
        .onChange(of: grouped) { folded.removeAll() }
        .background {
            Button("") { searching = true }.keyboardShortcut("f").hidden()
        }
    }

    private var search: some View {
        WaylineSearchField(title: String(localized: "搜索节点、协议或服务器", table: "Subscriptions"), query: $criteria.query, focus: $searching)
    }

    @ViewBuilder private func controls(_ targets: [ProxyNode], selected: Bool, running: Bool) -> some View {
        let count = (favoritesOnly ? 1 : 0) + criteria.types.count
        WaylineFilterMenu(title: count == 0 ? String(localized: "筛选", table: "Subscriptions") :
                            String(localized: "筛选 \(count)", table: "Subscriptions"), style: .standard) {
            Toggle(String(localized: "仅收藏", table: "Subscriptions"), isOn: $favoritesOnly)
            Divider()
            SubscriptionFilterChoices(choices: types, selected: $criteria.types) { $0 }
            if filtered { Divider(); Button(String(localized: "清除筛选")) { clear() } }
        }
        Toggle(isOn: $grouped) {
            Label {
                Text("按地区分组", tableName: "Subscriptions")
            } icon: {
                Image(systemName: grouped ? "checkmark" : "list.bullet")
                    .frame(width: 16)
                    .foregroundStyle(grouped ? theme.colors.accent : theme.colors.ink)
            }
        }
        .toggleStyle(.button)
        .buttonStyle(.waylineSecondary)
        .overlay {
            if grouped {
                RoundedRectangle(cornerRadius: theme.metrics.buttonRadius)
                    .fill(theme.colors.accent.opacity(0.12))
                    .allowsHitTesting(false)
            }
        }
        if !running {
            let title = selected ? String(localized: "检测所选 \(targets.count)", table: "Subscriptions") :
                filtered ? String(localized: "检测筛选结果 \(targets.count)", table: "Subscriptions") :
                String(localized: "检测全部 \(targets.count)", table: "Subscriptions")
            Button(title, systemImage: "waveform.path.ecg") {
                model.checkSubscriptionNodes(targets) { notify($0, .error) }
            }.buttonStyle(.waylineSecondary).disabled(targets.isEmpty || model.nodes.measuring)
        }
    }

    private func clear() {
        criteria = .init(); favoritesOnly = false; filter = nil; selected = []; folded = []
    }

    private func load(_ key: Key) async {
        selected = []
        do {
            let ids = try await resources.rows(.nodes, filter: key.criteria)
            try Task.checkCancellation()
            guard self.key == key else { return }
            let nodes = Dictionary((catalog?.subscriptionNodes ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            entries = ids.map { id in
                let row = document[.nodes][id]
                let token = ConfigurationCatalog.identity(document, row, .nodes)
                let node = nodes[token]
                let region = node.map { model.personal.region($0) } ?? .unknown
                return Entry(row: row, token: token, node: node, region: region,
                             endpoint: document.displayServer(row) + " · " + row.displayPort)
            }
            types = Set(document[.nodes].map { $0.displayType(.nodes) }).union(criteria.types).sorted()
            loaded = key
        } catch { /* A newer search or version superseded this request. */ }
    }

    private func heading(_ title: String, _ column: Column) -> some View {
        Button {
            descending = column == order ? !descending : false
            order = column
        } label: {
            HStack(spacing: 4) {
                Text(title)
                if order == column { Image(systemName: descending ? "chevron.down" : "chevron.up") }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func header(_ wide: Bool) -> some View {
        HStack(spacing: 8) {
            heading(String(localized: "节点名称"), .name).frame(maxWidth: .infinity, alignment: .leading)
            heading(String(localized: "协议"), .type).frame(width: 76, alignment: .leading)
            if wide {
                heading(String(localized: "服务器与端口", table: "Subscriptions"), .endpoint)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if filter?.snapshot != nil { Text("上次检测", tableName: "Subscriptions").frame(width: 80) }
            heading(String(localized: "延迟", table: "Nodes"), .delay).frame(width: 80, alignment: .trailing)
        }.font(theme.fonts.label).lineLimit(1)
    }

    private func show(_ row: SourceRow, in rows: [Entry]) {
        let groups = Dictionary(grouping: rows) { grouped ? $0.region.regionLabel : "" }
        let order = groups.keys.sorted().filter { !folded.contains($0) }.flatMap { groups[$0] ?? [] }.map(\.id)
        open(row, order)
    }

    @ViewBuilder private func rowMenu(_ ids: Set<Int>, in rows: [Entry]) -> some View {
        if ids.count == 1, let entry = rows.first(where: { ids.contains($0.id) }) {
            Button(String(localized: "查看详情")) { show(entry.row, in: rows) }
        }
        let targets = rows.compactMap { ids.contains($0.id) ? $0.node : nil }
        Button(String(localized: "检测所选 \(targets.count)", table: "Subscriptions")) {
            model.checkSubscriptionNodes(targets) { notify($0, .error) }
        }.disabled(targets.isEmpty || model.nodes.measuring)
    }

    private func table(_ rows: [Entry], wide: Bool) -> some View {
        let groups = Dictionary(grouping: rows) { grouped ? $0.region.regionLabel : "" }
        return List(selection: $selected) {
            ForEach(groups.keys.sorted(), id: \.self) { name in
                let members = groups[name] ?? []
                if grouped {
                    Button {
                        if folded.insert(name).inserted { selected.subtract(members.map(\.id)) }
                        else { folded.remove(name) }
                    } label: {
                        HStack {
                            Image(systemName: folded.contains(name) ? "chevron.right" : "chevron.down").frame(width: 12)
                            if let first = members.first { ServerRegionIcon(region: first.region, size: 17) }
                            Text(name).font(theme.fonts.label)
                            WaylineCountBadge(members.count)
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).waylineScrollContent().selectionDisabled().listRowSeparator(.hidden)
                }
                if !folded.contains(name) {
                    ForEach(Array(members.enumerated()), id: \.element.id) { index, entry in
                        let chosen = selected.contains(entry.id)
                        row(entry, wide)
                            .modifier(WaylineRowSelection(
                                stripedRowIndex: index, selected: chosen,
                                joinsAbove: chosen && index > 0 && selected.contains(members[index - 1].id),
                                joinsBelow: chosen && index + 1 < members.count && selected.contains(members[index + 1].id),
                                focused: listFocused
                            ) {
                                let ids = selected.contains(entry.id) ? selected : [entry.id]
                                return WaylineRowMenu.hosting(rowMenu(ids, in: rows))
                            })
                            .tag(entry.id)
                    }
                }
            }
        }
        .focused($listFocused)
        .listStyle(.plain).scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: Int.self) { ids in
            rowMenu(ids, in: rows)
        } primaryAction: { ids in
            if ids.count == 1, let first = rows.first(where: { ids.contains($0.id) }) { show(first.row, in: rows) }
        }
        .onKeyPress(.return) {
            guard selected.count == 1, let row = rows.first(where: { selected.contains($0.id) }) else { return .ignored }
            show(row.row, in: rows)
            return .handled
        }
    }

    private func row(_ entry: Entry, _ wide: Bool) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                if !grouped { ServerRegionIcon(region: entry.region, size: 16) }
                Text(verbatim: entry.row.title).help(entry.row.title)
                if let node = entry.node { SubscriptionFavorite(node: node) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(entry.row.protocolName).frame(width: 76, alignment: .leading)
            if wide { Text(entry.endpoint).truncationMode(.middle).help(entry.endpoint).frame(maxWidth: .infinity, alignment: .leading) }
            if let snapshot = filter?.snapshot {
                Text(snapshot.results[entry.token] == .timeout ? String(localized: "超时") : String(localized: "失败"))
                    .foregroundStyle(theme.colors.error).frame(width: 80)
            }
            SubscriptionLatency(node: entry.node).frame(width: 80, alignment: .trailing)
        }.lineLimit(1).frame(minHeight: 27).contentShape(Rectangle())
    }
}

struct SubscriptionFavorite: View {
    @Environment(OverviewModel.self) private var model
    let node: ProxyNode

    var body: some View {
        let favorite = model.nodes.favorites.contains(node.id)
        Button { Task { await model.nodes.toggle(node) } } label: {
            Image(systemName: favorite ? "star.fill" : "star").foregroundStyle(favorite ? Color.orange : .secondary)
        }.buttonStyle(.borderless).disabled(!model.nodes.ready)
            .accessibilityLabel(favorite ? String(localized: "取消节点收藏", table: "Nodes") :
                                    String(localized: "收藏节点", table: "Subscriptions"))
    }
}

struct SubscriptionLatency: View {
    @Environment(OverviewModel.self) private var model
    @Environment(\.wayline) private var theme
    let node: ProxyNode?

    var body: some View {
        if let node {
            let nodes = model.nodes
            let status = nodes.subscriptionStatus(node.id, speed: model.settings.settings.kernel.speedTest)
            HStack(spacing: 4) {
                if nodes.active.contains(node.id) { ProgressView().controlSize(.mini) }
                else if let status {
                    Circle().fill(status == .normal ? theme.colors.success : status == .slow ? theme.colors.warning : theme.colors.error)
                        .frame(width: 7, height: 7)
                }
                if nodes.customMeasurements.contains(node.id) && !nodes.pending.contains(node.id) {
                    Text("未检测")
                } else {
                    Text(nodes.delayText(node.id, untested: String(localized: "未检测"))).monospacedDigit()
                }
            }
        } else { Text("未执行").foregroundStyle(theme.colors.muted) }
    }
}
