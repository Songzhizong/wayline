import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionReviewDialog: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var model
    @Environment(\.dialogHeight) private var height
    @Environment(\.dismiss) private var dismiss
    let source: Subscription
    let request: SubscriptionReview
    let change: SubscriptionChange
    let index: SubscriptionImpactIndex?
    @ViewState private var kind: ResourceKind = .nodes
    @ViewState private var action: SubscriptionChange.Action?
    @ViewState private var query = ""
    @ViewState private var selected: String?
    @ViewState private var returnTo: String?
    @ViewState private var severity: SubscriptionImpact.Severity?
    @ViewState private var collapsed = Set<SubscriptionImpact.Severity>()
    @ViewState private var category: SubscriptionImpact.Kind?
    @ViewState private var status: SubscriptionImpact.Status?
    private struct Linked {
        let kind: ResourceKind
        let item: SubscriptionChange.Item
    }
    @ViewState private var related = [Linked]()
    @ViewState private var current: SubscriptionResources?
    @ViewState private var readError: String?
    @ViewState private var browser: SubscriptionPage?
    @ViewState private var types = Set<String>()
    @ViewState private var affectedOnly = false
    @ViewState private var previous = [String]()
    @FocusState private var searching: Bool

    init(source: Subscription, request: SubscriptionReview, change: SubscriptionChange, index: SubscriptionImpactIndex?) {
        self.source = source
        self.request = request
        self.change = change
        self.index = index
        _kind = State(initialValue: request.kind ?? change.sections.first { $0.total > 0 }?.kind ?? .nodes)
        _action = State(initialValue: request.action)
        _selected = State(initialValue: request.selected)
    }

    private var section: SubscriptionChange.Section? { change.sections.first { $0.kind == kind } }
    private var entries: [SubscriptionChange.Item] {
        let search = SubscriptionSearch(query)
        let affected = Set(change.impacts.flatMap(\.causes))
        return (section?.items ?? []).filter { item in
            (!affectedOnly || affected.contains(item.id)) &&
                (types.isEmpty || types.contains(item.type)) &&
                (action.map { item.actions.contains($0) } ?? true) &&
                (search.words.isEmpty || item.match(search, kind: kind) != nil)
        }
    }

    private var impacts: [SubscriptionImpact] {
        let search = SubscriptionSearch(query)
        return change.impacts.filter { impact in
            (severity == nil || severity == impact.severity) &&
            (category == nil || category == impact.subject.kind) &&
            (status == nil || status == (index?.status(impact) ?? .unknown)) &&
            (search.words.isEmpty || search.matches(impact.searchText))
        }
    }

    private var subtitle: String {
        if request.preview { return source.name + " · " + String(localized: "影响预览", table: "Subscriptions") }
        return source.name + " · " + request.event.date.formatted(date: .abbreviated, time: .shortened) + " · " +
            request.event.method(local: source.isLocal)
    }

    private var catalog: ConfigurationCatalog? {
        model.configurations.first { $0.id == source.id && $0.version == source.cacheID }
    }

    private var snapshot: SubscriptionResources? {
        guard let current, current.document.version == source.cacheID else { return nil }
        return current
    }

    private func open(_ key: ResourceKey) {
        guard let snapshot else { return }
        browser = SubscriptionPage(kind: key.kind, row: key.index, order: Array(snapshot.document[key.kind].indices))
    }

    private func loadCurrent() async {
        guard !request.preview, selected != nil, let store = model.personal.sources,
              snapshot == nil, source.cacheID != nil else { return }
        readError = nil
        do {
            let document = try await store.originalDocument(for: source)
            let resources = try await SubscriptionResources(document)
            if !Task.isCancelled { current = resources }
        } catch {
            if !Task.isCancelled { readError = sourceMessage(error) }
        }
    }

    var body: some View {
        let resources = request.impacts ? [] : entries
        let affected = request.impacts ? impacts : []
        let IDs = request.impacts ? affected.map(\.id) : resources.map(\.id)
        let position = selected.flatMap { IDs.firstIndex(of: $0) }
        let impact = request.impacts ? change.impacts.first { $0.id == selected } : nil
        let item = related.last?.item ?? resources.first { $0.id == selected }
        let itemKind = related.last?.kind ?? kind
        let target = item.flatMap { snapshot?.current($0, kind: itemKind, version: request.event.version) }
        let detail = item != nil || impact != nil
        let title = item?.name ?? impact?.title ?? (request.impacts ? String(localized: "个人配置影响", table: "Subscriptions")
            : String(localized: "资源变更明细", table: "Subscriptions"))
        return VStack(spacing: 12) {
            HStack {
                if detail {
                    Button(String(localized: "返回", table: "Subscriptions"), systemImage: "chevron.left", action: back)
                        .buttonStyle(.waylineSecondary).keyboardShortcut("[")
                }
                DialogHeader(size: .editor, title: title, subtitle: item.map { $0.type + " · " + subtitle } ?? subtitle,
                             symbol: item != nil ? itemKind.symbol : request.impacts ? "point.3.connected.trianglepath.dotted" : "doc.badge.arrow.up",
                             icon: item == nil ? nil : itemKind.headerIcon, tint: item == nil ? nil : itemKind.tint, destructive: false)
                if let item {
                    ForEach(item.actions, id: \.self) { action in
                        Text(action.title).font(theme.fonts.label).foregroundStyle(action.color).fixedSize()
                    }
                }
                if let position, related.isEmpty {
                    adjacent(IDs, at: position)
                }
            }
            if let item {
                let adjustment = target.flatMap { key in
                    key.kind == .groups ? snapshot.flatMap { $0.adjustment($0[key], in: catalog) } : nil
                }
                SubscriptionFieldComparison(item: item, kind: itemKind, change: change, current: snapshot,
                                            adjustment: adjustment, follow: { related.append(.init(kind: $0, item: $1)) },
                                            open: open).id(item.id)
                if let readError { WaylineNotice(readError, kind: .error) }
            } else if let impact {
                SubscriptionImpactDetail(impact: impact, sourceID: source.id, eventID: request.preview ? nil : request.event.id, change: change, index: index, follow: { target in
                    previous.append(impact.id)
                    selected = target
                }, inspect: { entry in
                    if let part = change.sections.first(where: { $0.items.contains(where: { $0.id == entry.id }) }) {
                        related.append(.init(kind: part.kind, item: entry))
                    }
                }).id(impact.id)
            } else {
                ScrollViewReader { proxy in
                    VStack(spacing: 12) {
                        if request.impacts { impactList(affected) }
                        else { resourceList(resources) }
                    }
                    .task {
                        guard let id = returnTo else { return }
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(id, anchor: .center)
                        returnTo = nil
                    }
                }
            }
            theme.listDivider
            HStack {
                if !detail {
                    Text("共 \(IDs.count) 项", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                    if request.impacts {
                        let pending = affected.filter { request.preview ? $0.severity == .action : index?.status($0) == .broken }.count
                        Text("需要处理 \(pending) 项", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                    }
                }
                if let item {
                    WaylineCopyButton(title: String(localized: "复制变更摘要", table: "Subscriptions")) {
                        [item.name, item.actions.map(\.title).joined(separator: " · "), item.summary].joined(separator: "\n")
                    }.buttonStyle(.waylineSecondary)
                    if let target {
                        Button(String(localized: "查看当前\(itemKind.itemTitle)", table: "Subscriptions"),
                               systemImage: "arrow.up.right") { open(target) }.buttonStyle(.waylineGhost)
                    } else if !request.preview, snapshot != nil {
                        Text("未找到对应的当前资源", tableName: "Subscriptions")
                            .foregroundStyle(theme.colors.muted).font(theme.fonts.caption)
                    }
                }
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(.waylinePrimary).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 800, height: min(660, max(420, height - 38)))
        .dialogSurface()
        .task(id: detail ? source.cacheID : nil) { if detail { await loadCurrent() } }
        .sheet(item: $browser) { page in
            if let snapshot, let store = model.personal.sources {
                SubscriptionResourceDialog(resources: snapshot, source: source, store: store, catalog: catalog,
                                           impacts: index, first: page, locate: nil)
            }
        }
        .background {
            Button("关闭") { if detail { back() } else { dismiss() } }
                .keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
            if !detail {
                Button("查找") { searching = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true)
            }
        }
    }

    private func back() {
        if !related.isEmpty { related.removeLast() }
        else if let id = previous.popLast() { selected = id }
        else { returnTo = selected; selected = nil }
    }

    private func adjacent(_ ids: [String], at position: Int) -> some View {
        HStack {
            Button(String(localized: "上一项", table: "Subscriptions")) { selected = ids[position - 1] }
                .disabled(position == 0).keyboardShortcut(.upArrow, modifiers: .command)
            Text(verbatim: "\(position + 1) / \(ids.count)").monospacedDigit()
            Button(String(localized: "下一项", table: "Subscriptions")) { selected = ids[position + 1] }
                .disabled(position + 1 >= ids.count).keyboardShortcut(.downArrow, modifiers: .command)
        }.buttonStyle(.waylineSecondary).fixedSize()
    }

    @ViewBuilder private func resourceList(_ rows: [SubscriptionChange.Item]) -> some View {
        WaylineSegments(title: String(localized: "资源类型", table: "Subscriptions"), values: ResourceKind.displayOrder,
                        selection: $kind, label: { $0.itemTitle }) { value in
            HStack {
                Text(value.itemTitle)
                WaylineCountBadge(change.sections.first { $0.kind == value }?.total ?? 0, size: .compact)
            }
        }
        HStack {
            choice(String(localized: "全部变化", table: "Subscriptions"), $action, SubscriptionChange.Action.allCases) { $0.title }
            ForEach(SubscriptionChange.Action.allCases, id: \.self) { value in
                Button {
                    action = action == value ? nil : value
                } label: {
                    Text(value.title + " " + (section?.counts[value] ?? 0).formatted()).foregroundStyle(value.color)
                }.buttonStyle(.plain).fixedSize()
            }
            WaylineSearchField(title: String(localized: "搜索变更", table: "Subscriptions"), query: $query, focus: $searching)
            let count = types.count + (affectedOnly ? 1 : 0)
            WaylineFilterMenu(title: count == 0 ? String(localized: "筛选", table: "Subscriptions") :
                                String(localized: "筛选 \(count)", table: "Subscriptions"), style: .standard) {
                Toggle(String(localized: "仅看有个人影响的资源", table: "Subscriptions"), isOn: $affectedOnly)
                Divider()
                SubscriptionFilterChoices(choices: Set(section?.items.map(\.type) ?? []).sorted(), selected: $types) { $0 }
                Divider()
                Button("清除筛选") { clearFilters() }
            }.fixedSize()
        }.onChange(of: kind) { types.removeAll() }
        if let section, section.total > section.items.count {
            WaylineNotice(String(localized: "部分明细不可用，请核对当前配置。", table: "Subscriptions"))
        }
        HStack {
            Text("名称").frame(maxWidth: .infinity, alignment: .leading)
            Text("类型").frame(width: 98, alignment: .leading)
            Text("变化类型", tableName: "Subscriptions").frame(width: 135, alignment: .leading)
            Text("变化摘要", tableName: "Subscriptions").frame(maxWidth: .infinity, alignment: .leading)
        }.font(theme.fonts.label).foregroundStyle(theme.colors.muted)
        if rows.isEmpty { empty }
        else {
            WaylineScrollView(parentInset: 20) {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        Button { selected = row.id } label: {
                            HStack {
                                Label(row.name, systemImage: kind.symbol).frame(maxWidth: .infinity, alignment: .leading)
                                Text(row.type).frame(width: 98, alignment: .leading)
                                Text(row.actions.map(\.title).joined(separator: " · ")).foregroundStyle(row.actions.first?.color ?? .secondary)
                                    .frame(width: 135, alignment: .leading)
                                let match = change.impacts.first { $0.causes.contains(row.id) }
                                HStack(spacing: 5) {
                                    if let match {
                                        (match.subject.kind?.glyph ?? .system("link")).icon(16)
                                            .foregroundStyle(match.severity.color)
                                        Text(match.title).help(match.title + " · " + match.message)
                                    } else {
                                        Text(row.summary)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.right")
                            }.lineLimit(1).frame(minHeight: 35).contentShape(Rectangle())
                        }.buttonStyle(.waylineRow).help(row.name).id(row.id)
                        theme.listDivider
                    }
                }
            }
        }
    }

    @ViewBuilder private func impactList(_ rows: [SubscriptionImpact]) -> some View {
        let levels: [SubscriptionImpact.Severity?] = [nil] + SubscriptionImpact.Severity.allCases.map(Optional.some)
        let all = String(localized: "全部")
        WaylineSegments(title: String(localized: "个人配置影响", table: "Subscriptions"), values: levels,
                        selection: $severity, label: { $0?.title ?? all }) { level in
            HStack {
                Text(level?.title ?? all)
                WaylineCountBadge(change.impacts.filter { level == nil || $0.severity == level }.count, size: .compact)
            }
        }
        HStack {
            WaylineSearchField(title: String(localized: "搜索配置、节点或影响说明", table: "Subscriptions"), query: $query, focus: $searching)
            choice(String(localized: "全部类型"), $category, SubscriptionImpact.Kind.allCases) { $0.title }
            if !request.preview { choice(String(localized: "全部状态", table: "Subscriptions"), $status, SubscriptionImpact.Status.allCases) { $0.title } }
        }
        if let shared = sharedImpacts(rows), let owner = shared.first?.referenceOwner {
            SharedReferenceNotice(owner: owner, count: shared.count)
        }
        if rows.isEmpty { empty }
        else {
            HStack {
                Text("受影响对象", tableName: "Subscriptions").frame(width: 215, alignment: .leading)
                Text("影响说明", tableName: "Subscriptions").frame(maxWidth: .infinity, alignment: .leading)
                if !request.preview { Text("当前状态", tableName: "Subscriptions").frame(width: 128, alignment: .leading) }
                Text("操作", tableName: "Subscriptions").frame(width: 158)
            }.font(theme.fonts.label).foregroundStyle(theme.colors.muted)
            WaylineScrollView(parentInset: 20) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(SubscriptionImpact.Severity.allCases, id: \.self) { level in
                        let group = rows.filter { $0.severity == level }
                        if !group.isEmpty {
                            Button {
                                if !collapsed.insert(level).inserted { collapsed.remove(level) }
                            } label: {
                                HStack {
                                    Label(level.title + " " + group.count.formatted(), systemImage: level.symbol)
                                    Image(systemName: collapsed.contains(level) ? "chevron.right" : "chevron.down")
                                }.foregroundStyle(level.color).font(theme.fonts.label).padding(.vertical, 7)
                            }.buttonStyle(.plain)
                            ForEach(collapsed.contains(level) ? [] : group) { impact in
                                let current = index?.status(impact) ?? .unknown
                                impactRow(impact, current: current)
                                theme.listDivider
                            }
                        }
                    }
                }
            }
        }
    }

    private func sharedImpacts(_ rows: [SubscriptionImpact]) -> [SubscriptionImpact]? {
        let editable = rows.filter {
            guard $0.referenceOwner != nil else { return false }
            if request.preview { return $0.severity != .information }
            let current = index?.status($0)
            return current == .broken || current == .attention
        }
        let groups = Dictionary(grouping: editable) { [$0.referenceOwner?.id, $0.path.last?.id] }
        return groups.values.filter { $0.count > 1 }.max { a, b in
            a.count == b.count ? (a.first?.id ?? "") > (b.first?.id ?? "") : a.count < b.count
        }
    }

    private func impactRow(_ impact: SubscriptionImpact, current: SubscriptionImpact.Status) -> some View {
        HStack {
            Button { selected = impact.id } label: {
                HStack {
                    Label(impact.title, systemImage: impact.subject.kind?.symbol ?? "link")
                        .frame(width: 174, alignment: .leading)
                    Text(request.preview ? impact.prediction : impact.message).frame(maxWidth: .infinity, alignment: .leading)
                    if !request.preview { Text(current.title).foregroundStyle(current.color).frame(width: 128, alignment: .leading) }
                    Image(systemName: "chevron.right")
                }.lineLimit(1).contentShape(Rectangle())
            }.buttonStyle(.waylineRow).help(impact.title + " · " + impact.message)
            ViewThatFits(in: .horizontal) {
                if impact.subject.kind == .favorite {
                    SubscriptionFavoriteReview(impacts: change.impacts, preview: request.preview).fixedSize()
                } else if request.preview || current == .broken || current == .attention || current == .inactive {
                    SubscriptionReferenceAction(step: impact.subject).fixedSize()
                }
                Button("查看详情") { selected = impact.id }.buttonStyle(.waylineGhost)
            }.frame(width: 158)
        }.frame(minHeight: 36).id(impact.id)
    }

    private func clearFilters() {
        collapsed.removeAll()
        query = ""; severity = nil; category = nil; status = nil; action = nil
        types.removeAll()
        affectedOnly = false
    }

    private var empty: some View {
        WaylineEmptyState(title: String(localized: "没有匹配项"), symbol: "magnifyingglass", reset: .init { clearFilters() })
    }

    private func choice<T: Hashable>(_ all: String, _ binding: Binding<T?>, _ values: [T], label: @escaping (T) -> String) -> some View {
        Menu(binding.wrappedValue.map(label) ?? all) {
            Button(all) { binding.wrappedValue = nil }
            ForEach(values, id: \.self) { value in Button(label(value)) { binding.wrappedValue = value } }
        }.menuStyle(.button).buttonStyle(.waylineSecondary).menuIndicator(.visible).fixedSize()
    }
}

extension SubscriptionChange.Item {
    var position: String {
        (before.map { "#\($0)" } ?? "—") + " → " + (after.map { "#\($0)" } ?? "—")
    }
}
