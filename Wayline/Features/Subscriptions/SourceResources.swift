import SwiftUI
import WaylineDomain
import WaylineApplication

enum SourceTab: String, CaseIterable {
    case overview = "概览", nodes = "节点", proxyProviders = "代理集合", groups = "策略组", rules = "规则", ruleProviders = "规则集", raw = "YAML"

    var kind: ResourceKind? {
        switch self {
        case .nodes: .nodes
        case .proxyProviders: .proxyProviders
        case .groups: .groups
        case .rules: .rules
        case .ruleProviders: .ruleProviders
        default: nil
        }
    }
}

extension ResourceKind {
    var itemTitle: String {
        switch self {
        case .nodes: String(localized: "节点", table: "Subscriptions")
        case .groups: String(localized: "策略组", table: "Subscriptions")
        case .rules: String(localized: "规则", table: "Subscriptions")
        case .proxyProviders: String(localized: "代理集合", table: "Subscriptions")
        case .ruleProviders: String(localized: "规则集", table: "Subscriptions")
        }
    }

    var tab: SourceTab {
        switch self {
        case .nodes: .nodes
        case .proxyProviders: .proxyProviders
        case .groups: .groups
        case .rules: .rules
        case .ruleProviders: .ruleProviders
        }
    }
    var symbol: String {
        switch self {
        case .nodes: "server.rack"
        case .proxyProviders: "square.stack.3d.up"
        case .groups: "point.3.connected.trianglepath.dotted"
        case .rules: "list.bullet"
        case .ruleProviders: "books.vertical"
        }
    }
}

extension SourceTab {
    static let sections: [Self] = [.nodes, .groups, .rules, .raw]
    var symbol: String { kind?.symbol ?? "chevron.left.forwardslash.chevron.right" }

    func cardTitle(compact: Bool) -> String {
        compact && self == .groups ? String(localized: "profiles.groups.short", defaultValue: "Groups", table: "Subscriptions") : localizedTitle
    }

    func cardCount(_ summary: ConfigurationCatalog.Summary?) -> String? {
        switch self {
        case .nodes: summary?.nodes.formatted()
        case .groups: summary?.groups.formatted()
        case .rules: summary?.rules.formatted()
        default: nil
        }
    }
}

struct SourceNavigation: View {
    @Binding var tab: SourceTab
    let document: SourceDocument?
    let compact: Bool

    private var section: SourceTab {
        switch tab {
        case .proxyProviders: .nodes
        case .ruleProviders: .rules
        default: tab
        }
    }

    private func title(_ value: SourceTab) -> String {
        guard let kind = value.kind, let document else { return value.localizedTitle }
        return value.localizedTitle + " " + document[kind].count.formatted()
    }

    var body: some View {
        let selection = Binding(get: { section }, set: { tab = $0 })
        WaylineSegments(title: String(localized: "配置内容", table: "Subscriptions"),
                        values: SourceTab.sections, selection: selection, label: title) { value in
            HStack(spacing: 7) {
                if !compact { Image(systemName: value.symbol).foregroundStyle(Color.accentColor) }
                Text(title(value))
            }
        }.controlSize(.large)
    }
}

struct ResourceOverview: View {
    @Environment(\.wayline) private var theme
    let document: SourceDocument
    let compact: Bool
    @Binding var tab: SourceTab

    var body: some View {
        WaylineCard {
            VStack(alignment: .leading, spacing: theme.metrics.medium) {
                WaylineCardHeader(String(localized: "配置资源", table: "Subscriptions"))
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: compact ? 3 : 5),
                          spacing: theme.metrics.large) {
                    ForEach(ResourceKind.allCases) { kind in
                        Button { tab = kind.tab } label: {
                            HStack(spacing: compact ? 6 : 12) {
                                Image(systemName: kind.symbol)
                                    .font(.system(size: compact ? 21 : 27, weight: .medium))
                                    .foregroundStyle(kind == .groups ? theme.colors.indigo :
                                        kind == .rules ? theme.colors.mint : theme.colors.accent)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(document[kind].count.formatted()).font(theme.fonts.itemTitle)
                                        .lineLimit(1).minimumScaleFactor(0.65)
                                    Text(kind.tab.localizedTitle).foregroundStyle(theme.colors.muted)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(theme.fonts.caption.bold())
                                    .foregroundStyle(theme.colors.muted)
                            }
                            .padding(.horizontal, 4)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).help(String(localized: "查看\(kind.tab.localizedTitle)"))
                    }
                }
                Divider()
                HStack {
                    let pools = document[.proxyProviders]
                    let inline = pools.reduce(0) { $0 + ($1.type == "inline" ? $1.payloadCount : 0) }
                    let backup = pools.reduce(0) { $0 + (["file","http"].contains($1.type) ? $1.payloadCount : 0) }
                    Text("内联节点 \(inline) · 备用节点 \(backup)", tableName: "Subscriptions")
                    Spacer()
                    Divider().frame(height: 16)
                    Spacer()
                    Text(document.hasDNS ? String(localized: "DNS   已配置", table: "Subscriptions") : String(localized: "DNS   未配置", table: "Subscriptions"))
                    Spacer()
                    Divider().frame(height: 16)
                    Spacer()
                    Text(document.hasTUN ? String(localized: "TUN   已配置", table: "Subscriptions") : String(localized: "TUN   未配置", table: "Subscriptions"))
                }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
        }
    }
}

private extension SourceListing.Scope {
    var label: String {
        switch self {
        case .all: String(localized: "全部资源", table: "Subscriptions")
        case .original: String(localized: "原始资源", table: "Subscriptions")
        case .custom: String(localized: "附加资源", table: "Subscriptions")
        case .removed: String(localized: "已移除")
        case .prepend: String(localized: "前置规则")
        case .append: String(localized: "后置规则")
        }
    }
}

struct ResourceList: View {
    @Environment(OverviewModel.self) private var model
    @ViewState private var managing: SourceRow?
    @Environment(\.wayline) private var theme
    let document: SourceDocument
    let kind: ResourceKind
    let open: (SourceAction) -> Void
    let apply: (SourceChange) -> Void
    @Binding var tab: SourceTab
    @Binding var collapsed: [SourceListing.Block.ID: Bool]
    @ViewState private var pages: [SourceListing.Block.ID: Int] = [:]
    private let pageSize = 100
    @ViewState private var searchCollapsed: [SourceListing.Block.ID: Bool] = [:]
    @ViewState private var query = ""
    @ViewState private var filter = ""
    @ViewState private var behavior = ""
    @ViewState private var scope = SourceListing.Scope.all
    @ViewState private var selected = Set<Int>()
    @ViewState private var nodeTargets = Set<String>()
    @ViewState private var listing: SourceListing?
    @ViewState private var loadedKey: [String] = []
    private var key: [String] { [query, filter, scope.label, token, behavior] }
    private var filtered: Bool { !query.isEmpty || !filter.isEmpty || !behavior.isEmpty || scope != .all }
    private var name: String { kind.tab.localizedTitle }
    private var rules: Bool { kind == .rules }
    private var editable: Bool { document.enabled && !document.mergeFailed }
    private var sortable: Bool { editable && rules && query.isEmpty && filter.isEmpty && scope == .all }
    private var token: String { "\(document.version)/\(document.revision)/" }
    private var typeChoices: [(String, String)] {
        [("", String(localized: "全部类型"))] + (listing?.types ?? []).map { type in
            switch kind {
            case .nodes: (type, NodeForm.protocolNames[type] ?? type)
            case .groups: (type, GroupSettings.labels[type] ?? type)
            case .proxyProviders: (type, ProxyProviderSettings.labels[type] ?? String(localized: "未知"))
            default: (type, type)
            }
        }
    }

    private var options: [SourceListing.Scope] {
        rules ? [.all, .prepend, .original, .append, .removed] : [.all, .original, .custom, .removed]
    }

    @ViewState private var inspected: SourceRow?
    private var current: SourceRow? { loadedKey == key ? inspected : nil }

    var body: some View {
        GeometryReader { frame in
            let wide = frame.size.width >= 880
            let width = min(350, max(300, frame.size.width * 0.34))
            HStack(alignment: .top, spacing: theme.metrics.medium) {
                table(width: frame.size.width - (wide && current != nil ? width + theme.metrics.medium : 0))
                if wide, let current {
                    inspector(current).frame(width: width)
                }
            }
            .overlay(alignment: .trailing) {
                if !wide, let current {
                    inspector(current).frame(width: width)
                        .background(theme.colors.page, in: RoundedRectangle(cornerRadius: theme.metrics.cardRadius))
                        .shadow(color: .black.opacity(0.14), radius: 8, x: -3)
                }
            }
        }
        .sheet(item: $managing) { group in MembershipEditor(model: model, document: document, group: group) }
        .task(id: token) {
            if rules { nodeTargets = Set(RuleChoices(document).nodes) }
        }
        .task(id: key) {
            inspected = nil
            selected = []
            searchCollapsed = [:]
            if loadedKey.prefix(3) != key.prefix(3) { pages = [:] }
            if !editable && scope != .all { scope = .all; return }
            let request = key
            do {
                if !query.isEmpty { try await Task.sleep(for: .milliseconds(150)) }
                let result = try await SourceListing.make(document, kind: kind, scope: scope, type: filter, query: query, behavior: behavior)
                try Task.checkCancellation()
                guard key == request else { return }
                if !filter.isEmpty && !result.types.contains(filter) { filter = ""; return }
                listing = result
                loadedKey = request
            } catch { /* A newer filter or snapshot superseded this one. */ }
        }
    }

    private func inspector(_ row: SourceRow) -> some View {
        SourceInspector(document: document, kind: kind, row: row, editable: editable, open: open,
                        close: { inspected = nil }, manage: { managing = row })
            .id(row.id)
    }

    private func table(width: CGFloat) -> some View {
        let detailed = width >= 725
        return WaylineCard(height: .fill) {
            controls
            if kind == .nodes { nodeHeader(detailed: detailed) }
            WaylineScrollView {
                results(detailed: detailed)
            }.frame(maxHeight: .infinity)
            if let listing, loadedKey == key {
                theme.listDivider
                Text("共 \(listing.rows.count) 项", tableName: "Subscriptions")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
        }
    }

    @ViewBuilder private var listPicker: some View {
        if kind != .groups {
            let entries: [SourceTab] = (rules || kind == .ruleProviders) ? [.rules, .ruleProviders] : [.nodes, .proxyProviders]
            WaylinePicker(title: String(localized: "配置内容", table: "Subscriptions"), selection: $tab,
                          choices: entries.map { entry in
                let label = entry == .nodes ? String(localized: "节点列表", table: "Subscriptions") : entry.localizedTitle
                let count = entry.kind.map { document[$0].count } ?? 0
                return (entry, entry == entries.first ? label : label + " " + count.formatted())
            }, fillsWidth: false).fixedSize()
        }
    }

    private var controls: some View {
        VStack(spacing: theme.metrics.small) {
            WaylineFilterBar {
                listPicker
                WaylineSearchField(title: String(localized: "搜索\(name)", table: "Subscriptions"), query: $query).waylineFilterSearch()
                if editable && !document.local {
                    WaylinePicker(title: String(localized: "资源范围", table: "Subscriptions"), selection: $scope, choices: options.map {
                        ($0, $0 == .all && rules ? String(localized: "全部规则", table: "Subscriptions") : $0.label)
                    }, fillsWidth: false).fixedSize()
                }
                if kind == .ruleProviders {
                    WaylineFilterMenu(title: behavior.isEmpty && filter.isEmpty ? String(localized: "全部类型") : String(localized: "已筛选"), style: .standard) {
                        Picker(String(localized: "来源类型", table: "Subscriptions"), selection: $filter) {
                            Text("全部类型").tag("")
                            ForEach(listing?.types ?? [], id: \.self) { Text(RuleProviderSettings.labels[$0] ?? $0).tag($0) }
                        }.pickerStyle(.inline)
                        Divider()
                        Picker("匹配方式", selection: $behavior) {
                            Text("全部匹配方式", tableName: "Subscriptions").tag("")
                            ForEach(RuleProviderSettings.behaviors, id: \.self) { Text(RuleProviderSettings.labels[$0] ?? $0).tag($0) }
                        }.pickerStyle(.inline)
                    }.fixedSize()
                } else {
                    WaylinePicker(title: String(localized: "类型"), selection: $filter, choices: typeChoices,
                                  fillsWidth: false).frame(maxWidth: 130)
                }
                if filtered { WaylineClearFilters(reset: clearFilters) }
                Button(String(localized: "资源详情", table: "Subscriptions"), systemImage: "sidebar.right") {
                    inspected = current == nil ? listing?.rows.first : nil
                }.buttonStyle(.waylineIcon).controlSize(.regular)
                    .disabled(loadedKey != key || (current == nil && listing?.rows.first == nil))
                    .help(String(localized: "资源详情", table: "Subscriptions"))
            }
            if loadedKey == key, !selected.isEmpty || scope == .removed {
                HStack {
                    Text("已选 \(selected.count) 项", tableName: "Subscriptions")
                    Spacer()
                    if scope == .removed {
                        Button(String(localized: "恢复所选", table: "Subscriptions")) { apply(.restore(kind, selected)) }.disabled(selected.isEmpty)
                            .buttonStyle(.waylineSecondary).controlSize(.small)
                        Button(String(localized: "全部恢复", table: "Subscriptions")) {
                            apply(.restore(kind, Set((document.removed[kind] ?? []).indices)))
                        }.disabled(listing?.rows.isEmpty != false || !filter.isEmpty || !query.isEmpty || !behavior.isEmpty)
                            .buttonStyle(.waylineSecondary).controlSize(.small)
                    } else {
                        Button(batchTitle, role: .destructive) { open(.delete(kind, selected)) }
                            .buttonStyle(.waylineSecondary).controlSize(.small)
                    }
                }
            }
        }
    }

    private func nodeHeader(detailed: Bool) -> some View {
        WaylineTableHeader {
            HStack(spacing: theme.metrics.small) {
                if editable {
                    Toggle(String(localized: "全选", table: "Subscriptions"), isOn: Binding(get: {
                        !selected.isEmpty && selected.count == listing?.rows.count
                    }, set: { all in selected = all ? Set(listing?.rows.map(\.id) ?? []) : [] }))
                    .waylineCheckbox(.compact).labelsHidden().disabled(loadedKey != key || listing?.rows.isEmpty != false)
                }
                nodeColumns(nil, detailed: detailed)
                Color.clear.frame(width: 28, height: 1)
            }
        }
    }

    private func nodeColumns(_ row: SourceRow?, detailed: Bool) -> some View {
        HStack(spacing: theme.metrics.small) {
            if let row {
                HStack(spacing: 6) {
                    let name = MemberLabel.sourceNode(row.title)
                    if name.region == .unknown {
                        Image(systemName: "server.rack").foregroundStyle(theme.colors.accent).accessibilityHidden(true)
                        Text(row.title).truncationMode(.middle)
                    } else { name }
                    if row.conflict { WaylineTag(String(localized: "名称冲突", table: "Subscriptions"), kind: .highlighted) }
                    if NodeSettings(row.type).secure(row.values), row.values["skip-cert-verify"] == "true" {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.colors.warning)
                            .help(String(localized: "已跳过证书验证", table: "Subscriptions"))
                    }
                }.waylineColumn(.init())
            } else {
                Text("节点名称").waylineColumn(.init())
            }
            Text(row?.protocolName ?? String(localized: "协议")).waylineColumn(.init(110))
            if detailed {
                Text(row.map { document.displayServer($0) } ?? String(localized: "服务器", table: "Subscriptions"))
                    .truncationMode(.middle).waylineColumn(.init())
                Text(row.map { $0.displayPort } ?? String(localized: "端口")).monospacedDigit().waylineColumn(.init(56))
            }
            Text(row.map { $0.sourceLabel(local: document.local) } ?? String(localized: "来源"))
                .foregroundStyle(row?.origin.custom == true && !document.local ? theme.colors.accent : theme.colors.muted)
                .waylineColumn(.init(72))
        }.lineLimit(1)
    }

    @ViewBuilder private func results(detailed: Bool) -> some View {
        if let listing {
            if listing.rows.isEmpty {
                WaylineEmptyState(title: filtered ? String(localized: "没有匹配项") : String(localized: "暂无\(name)"),
                                  symbol: kind.symbol, reset: filtered ? .init { clearFilters() } : nil)
            } else {
                ScrollViewReader { proxy in
                    LazyVStack(spacing: 0) {
                        if listing.blocks.isEmpty {
                            ForEach(listing.rows) { row in listRow(row, separator: row.id != listing.rows.last?.id, detailed: detailed) }
                        } else {
                            ForEach(listing.blocks) { block in
                                ruleSection(block, proxy: proxy)
                            }
                        }
                    }
                }
                .disabled(loadedKey != key)
            }
        } else {
            WaylineLoadingState(String(localized: "正在读取资源…", table: "Subscriptions"), style: .local, delayed: true)
        }
    }

    private func clearFilters() {
        query = ""
        filter = ""
        behavior = ""
        scope = .all
    }

    private var batchTitle: String {
        let custom = selected.count { id in
            id < 0 || (document[kind].indices.contains(id) && document[kind][id].origin.custom)
        }
        if custom == 0 { return String(localized: "移除所选", table: "Subscriptions") }
        return custom == selected.count ? String(localized: "删除所选", table: "Subscriptions") : String(localized: "移除与删除所选", table: "Subscriptions")
    }

    private func ruleSection(_ block: SourceListing.Block, proxy: ScrollViewProxy) -> some View {
        let label = switch block.origin {
        case .prepend: String(localized: "前置规则")
        case .append: String(localized: "后置规则")
        case .fallback: String(localized: "兜底规则")
        default: document.local ? String(localized: "分流规则", table: "Subscriptions") : String(localized: "原始规则", table: "Subscriptions")
        }
        let count = block.rows.count
        let folded = filtered ? searchCollapsed[block.id] ?? false :
            collapsed[block.id] ?? ((document.local || block.origin == .original) && count > pageSize)
        let page = WaylinePageRange(count: count, size: pageSize, index: pages[block.id] ?? 0)
        let paged = (document.local || block.origin == .original) && count > pageSize
        let visible = paged ? block.rows.dropFirst(page.range.lowerBound).prefix(page.range.count) : block.rows

        func hideSelection() {
            guard !selected.isEmpty else { return }
            selected.subtract(visible.map(\.id))
        }

        func changePage(_ next: Int) {
            hideSelection()
            pages[block.id] = next
            proxy.scrollTo(block.id, anchor: .top)
        }

        let controls = WaylinePagination(page, change: changePage).padding(.vertical, theme.metrics.small)

        return Section {
            if !folded {
                if paged { controls }
                ForEach(visible) { row in listRow(row, separator: row.id != visible.last?.id) }
                if paged { controls }
            }
        } header: {
            WaylineDisclosureHeader(expanded: !folded, grouped: true, toggle: {
                if !folded { hideSelection() }
                if filtered { searchCollapsed[block.id] = !folded }
                else { collapsed[block.id] = !folded }
            }) {
                Text(label)
                WaylineCountBadge(count, size: .compact)
            }
            .padding(.top, theme.metrics.small)
            .id(block.id)
        }
    }

    @ViewBuilder private func listRow(_ row: SourceRow, separator: Bool, detailed: Bool = false) -> some View {
        if sortable && row.origin.custom {
            resourceRow(row, separator: separator, detailed: detailed).dropDestination(for: String.self) { strings, _ in
                guard let value = strings.first, value.hasPrefix(token),
                      let from = Int(value.dropFirst(token.count)), from != row.id, canMove(row, to: from) else { return false }
                apply(.moveRule(from, row.id))
                return true
            }
        } else {
            resourceRow(row, separator: separator, detailed: detailed)
        }
    }

    private func canMove(_ row: SourceRow, to index: Int) -> Bool {
        sortable && row.origin.custom && document[kind].indices.contains(index) && document[kind][index].origin == row.origin
    }

    @ViewBuilder private func actions(_ row: SourceRow) -> some View {
        if !row.yaml.isEmpty {
            Button(row.origin.custom ? String(localized: "查看与编辑", table: "Subscriptions") : String(localized: "查看详情")) { open(.record(kind, row, copy: false)) }
        }
        if row.origin == .removed {
            Button("恢复") { apply(.restore(kind, [row.id])) }
        } else if editable {
            Button(String(localized: "复制为新\(kind.itemTitle)", table: "Subscriptions")) { open(.record(kind, row, copy: true)) }
            if rules && row.origin.custom {
                Button("上移") { apply(.moveRule(row.id, row.id - 1)) }.disabled(!canMove(row, to: row.id - 1))
                Button("下移") { apply(.moveRule(row.id, row.id + 1)) }.disabled(!canMove(row, to: row.id + 1))
                if !document.local { Button(row.origin == .prepend ? String(localized: "移至后置规则末尾", table: "Subscriptions") : String(localized: "移至前置规则末尾", table: "Subscriptions")) {
                    apply(.rule(row.id, row.yaml, append: row.origin == .prepend)) }
                }
            }
            Divider()
            Button(row.origin.custom ? String(localized: "删除") : String(localized: "移除"), role: .destructive) {
                if row.origin.custom || !document.usages(of: kind, indices: [row.id], deleting: true).isEmpty ||
                    (rules && document[kind].contains { $0.id != row.id && !$0.origin.custom && $0.yaml == row.yaml }) {
                    open(.delete(kind, [row.id]))
                } else { apply(.delete(kind, [row.id])) }
            }
        }
    }

    private func resourceRow(_ row: SourceRow, separator: Bool, detailed: Bool) -> some View {
        HStack(spacing: theme.metrics.small) {
            if editable {
                Toggle(String(localized: "选择第 \(row.id + 1) 项", table: "Subscriptions"), isOn: Binding(get: { selected.contains(row.id) }, set: {
                    if $0 { selected.insert(row.id) } else { selected.remove(row.id) }
                })).waylineCheckbox(.compact).labelsHidden()
            }
            if sortable {
                if row.origin.custom {
                    Image(systemName: "line.3.horizontal").foregroundStyle(theme.colors.muted)
                        .draggable(token + String(row.id)).accessibilityLabel(String(localized: "拖动排序", table: "Subscriptions"))
                } else { Image(systemName: "line.3.horizontal").hidden() }
            }
            if kind != .nodes && !row.conflict {
                Text("\(row.id + 1)").monospacedDigit().font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    .frame(minWidth: CGFloat(String(document[kind].count).count) * theme.metrics.small, alignment: .trailing)
            }
            Button { inspected = row } label: {
                HStack {
                    if kind == .nodes {
                        nodeColumns(row, detailed: detailed)
                    } else if kind == .proxyProviders {
                        poolRow(row)
                    } else if rules && !row.yaml.isEmpty {
                        ruleText(row)
                    } else {
                        Text(row.title).truncationMode(.middle).font(theme.fonts.body.weight(.medium))
                        Spacer()
                        if row.conflict { WaylineStatusBadge(.init(String(localized: "名称冲突", table: "Subscriptions"), .warning), style: .text, size: .compact) }
                        else if row.origin.custom && !document.local { WaylineTag(String(localized: "附加", table: "Subscriptions"), kind: .highlighted, inline: true) }
                        if let issue = row.groupIssue ?? row.providerIssue ?? row.providerWarning {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.colors.warning)
                                .help(issue).accessibilityLabel(issue)
                        }
                        if kind == .ruleProviders {
                            WaylineTag(RuleProviderSettings.labels[row.type] ?? row.type, kind: .highlighted, inline: true)
                        } else {
                            WaylineTag(kind == .groups ? GroupSettings.labels[row.type] ?? row.displayType(kind) : row.displayType(kind), kind: .highlighted, inline: true)
                        }
                        if kind == .groups, document.enabled, let edit = document.links.groups[row.title] {
                            Text(!edit.keepOriginal ? String(localized: "仅指定成员", table: "Subscriptions") : edit.followDefaults ? String(localized: "默认来源", table: "Subscriptions") : edit.custom != nil ? String(localized: "自定义来源") : String(localized: "成员已调整", table: "Subscriptions"))
                                .foregroundStyle(theme.colors.muted)
                        } else { Text(row.detail).foregroundStyle(theme.colors.muted) }
                        if kind.isProvider, row.origin != .removed, !row.conflict {
                            Text(row.providerUseCount == 0 ? String(localized: "未引用", table: "Subscriptions") : String(localized: "\(row.providerUseCount) 处引用", table: "Subscriptions"))
                                .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        }
                    }
                }.lineLimit(1).contentShape(Rectangle())
            }.buttonStyle(.waylineRow).disabled(row.yaml.isEmpty)
            if kind == .groups && editable && !row.conflict && row.origin != .removed && row.title == row.key(.groups) {
                Button(String(localized: "管理成员", table: "Subscriptions")) { managing = row }.buttonStyle(.waylineGhost).controlSize(.small)
            }
            if row.origin == .removed {
                Button("恢复") { apply(.restore(kind, [row.id])) }.buttonStyle(.waylineGhost).controlSize(.small)
            } else {
                WaylineRowActions(name: row.title) { actions(row) }
            }
        }
        .waylineListRow(kind == .proxyProviders ? .detailed : .comfortable,
                        selected: current?.id == row.id || selected.contains(row.id), separator: separator)
        .contextMenu { actions(row) }
    }

    private func poolRow(_ row: SourceRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(row.title).font(theme.fonts.label).truncationMode(.middle)
                Spacer()
                WaylineTag(ProxyProviderSettings.labels[row.type] ?? String(localized: "未知"), kind: .highlighted, inline: true)
                if row.conflict {
                    WaylineStatusBadge(.init(String(localized: "冲突 · 已暂停", table: "Subscriptions"), .warning), style: .text, size: .compact)
                } else {
                    WaylineTag(row.origin == .removed ? String(localized: "已移除") : document.local ? String(localized: "本地") : row.origin.custom ? String(localized: "附加", table: "Subscriptions") : String(localized: "原始", table: "Subscriptions"), inline: true)
                }
            }
            HStack {
                if let issue = row.providerIssue ?? row.providerWarning {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(theme.colors.warning).help(issue)
                } else { Text(row.detail).help(row.detail) }
                Spacer()
                if row.origin != .removed && !row.conflict {
                    let uses = row.providerUseCount + row.dynamicUseCount
                    Text(uses == 0 ? String(localized: "未引用", table: "Subscriptions") : String(localized: "\(uses) 处引用", table: "Subscriptions")).fixedSize()
                }
            }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
        }
    }

    @ViewBuilder private func ruleText(_ row: SourceRow) -> some View {
        if let summary = row.ruleSummary {
            Text(row.type).frame(maxWidth: .infinity, alignment: .leading)
            Text(summary.payload.isEmpty ? "—" : summary.payload)
                .truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if row.type != "SUB-RULE", nodeTargets.contains(summary.target) {
                    MemberLabel.sourceNode(summary.target)
                } else { Text(summary.target) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        } else { Text(row.title).truncationMode(.middle); Spacer() }
        if let issue = row.ruleIssue {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.colors.warning)
                .help(issue).accessibilityLabel(issue)
        }
    }
}

struct RawSourceView: View {
    @Environment(\.wayline) private var theme
    let document: SourceDocument
    let edit: () -> Void
    @ViewState private var mode = 0

    private var yaml: String {
        switch mode {
        case 1: document.overrideYAML
        case 2: document.mergedText
        default: document.text
        }
    }

    var body: some View {
        WaylineCard(height: .fill) {
            VStack(alignment: .leading, spacing: theme.metrics.medium) {
                HStack {
                    if document.local {
                        Text("本地内容 · 不含外部关联", tableName: "Subscriptions")
                    } else {
                        WaylineSegments(title: String(localized: "YAML 视图", table: "Subscriptions"), values: [0, 1, 2], selection: $mode) {
                            [String(localized: "原始配置", table: "Subscriptions"), String(localized: "覆写配置", table: "Subscriptions"), document.mergeBlocked ? String(localized: "合并暂停", table: "Subscriptions") : String(localized: "合并结果", table: "Subscriptions")][$0]
                        }
                        .frame(maxWidth: 320)
                    }
                    Spacer()
                    WaylineCopyButton(title: String(localized: "复制")) { yaml }.id(mode)
                        .buttonStyle(.waylineGhost).controlSize(.small).disabled((mode == 1 && document.overrideYAML.isEmpty) || (mode == 2 && document.mergeBlocked))
                    if document.local && mode == 0 && !document.damagedOverrides { Button("编辑", action: edit).buttonStyle(.waylineGhost).controlSize(.small) }
                }
                if mode == 2 && document.mergeBlocked {
                    WaylineEmptyState(title: String(localized: "合并已暂停", table: "Subscriptions"), symbol: "exclamationmark.triangle", detail: String(localized: "请先处理来源提示中的问题。", table: "Subscriptions"))
                } else if mode == 1 && document.overrideYAML.isEmpty {
                    WaylineEmptyState(title: String(localized: "暂无覆写配置", table: "Subscriptions"), symbol: "doc", detail: String(localized: "添加或移除资源后将在这里显示。", table: "Subscriptions"))
                } else {
                    YAMLTextView(text: .constant(yaml), editable: false)
                        .id(mode).frame(minHeight: 160, maxHeight: .infinity)
                    Text("只读 · ⌘F 查找", tableName: "Subscriptions")
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                }
            }
        }
    }
}
