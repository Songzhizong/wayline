import SwiftUI
import WaylineApplication
import WaylineDomain

typealias ResourceKey = SubscriptionResources.Key

@MainActor @Observable
final class SubscriptionPage: Identifiable {
    enum Tab: Hashable { case info, references, yaml }
    let id = UUID()
    let kind: ResourceKind
    let order: [Int]
    let embedded: [SourceRow]?
    var offset: Int
    var tab: Tab = .info
    var query = ""
    var yamlQuery = ""
    @ObservationIgnored var position: CGFloat = 0
    @ObservationIgnored var restore: CGFloat?
    @ObservationIgnored var frames = [ResourceKey: CGRect]()
    @ObservationIgnored var viewport: CGFloat = 0
    @ObservationIgnored var anchor: (ResourceKey, UnitPoint)?
    var scroll = ScrollPosition(edge: .top)
    func resetScroll() {
        position = 0
        restore = nil
        anchor = nil
        frames.removeAll()
        scroll = ScrollPosition(edge: .top)
    }
    var highlight: ResourceKey?
    var expanded = false
    var key: ResourceKey { ResourceKey(kind, order[offset]) }

    init(kind: ResourceKind, row: Int, order: [Int], embedded: [SourceRow]? = nil, highlight: ResourceKey? = nil) {
        self.kind = kind
        self.order = order
        self.embedded = embedded
        self.offset = order.firstIndex(of: row) ?? 0
        self.highlight = highlight
    }

    func move(_ delta: Int) {
        guard order.indices.contains(offset + delta) else { return }
        offset += delta
        query = ""
        yamlQuery = ""
        highlight = nil
        expanded = false
        resetScroll()
    }
}

struct SubscriptionResourceDialog: View {
    @Environment(\.wayline) var theme
    @Environment(\.dialogHeight) private var height
    @Environment(\.dismiss) var dismiss
    @Environment(\.waylineNotify) var notify
    @Environment(OverviewModel.self) var model
    let resources: SubscriptionResources
    let source: Subscription
    let store: SubscriptionStore
    let catalog: ConfigurationCatalog?
    let impacts: SubscriptionImpactIndex?
    let first: SubscriptionPage
    var showRules: ((Set<Int>) -> Void)? = nil
    let locate: ((ResourceKey) -> Void)?
    @ViewState private var path = [SubscriptionPage]()
    @FocusState var searching: Bool

    var page: SubscriptionPage { path.last ?? first }
    var key: ResourceKey { page.key }
    var row: SourceRow { page.embedded?[key.index] ?? resources[key] }
    var document: SourceDocument { resources.document }
    var embedded: Bool { page.embedded != nil }
    var references: [ResourceKey] { embedded ? [] : resources.references(key) }
    var token: String {
        (key.kind == .groups ? "group:" : "") + ConfigurationCatalog.identity(document, row, key.kind)
    }
    var node: ProxyNode? {
        guard !embedded, key.kind == .nodes else { return nil }
        let id = token
        return catalog?.subscriptionNodes.first { $0.id == id }
    }

    private var subtitle: String {
        var parts = [store.displayLabel(for: source)]
        switch key.kind {
        case .nodes:
            if let node { parts.append(model.personal.region(node).regionLabel) }
            parts.append(row.protocolName)
        case .groups: parts.append(row.groupType)
        case .proxyProviders, .ruleProviders: parts.append(row.sourceType)
        case .rules: break
        }
        return parts.joined(separator: " · ")
    }

    private func label(_ tab: SubscriptionPage.Tab) -> String {
        switch tab {
        case .info:
            if key.kind == .groups {
                let count = GroupSettings.list(row.values["proxies"]).count
                return String(localized: "成员 \(count)", table: "Subscriptions")
            }
            return String(localized: "详情", table: "Subscriptions")
        case .references: return String(localized: "引用 \(resources.count(key))", table: "Subscriptions")
        case .yaml: return "YAML"
        }
    }

    var body: some View {
        @Bindable var page = page
        let tabs: [SubscriptionPage.Tab] = key.kind == .nodes ? [.info, .yaml] : [.info, .references, .yaml]
        VStack(spacing: 12) {
            HStack {
                if !path.isEmpty {
                    Button(String(localized: "返回", table: "Subscriptions"), systemImage: "chevron.left") {
                        searching = false
                        path.removeLast()
                    }.buttonStyle(.waylineSecondary).keyboardShortcut("[")
                }
                DialogHeader(size: .large, title: key.kind == .rules ? String(localized: "规则详情", table: "Subscriptions") : row.title,
                             subtitle: subtitle, symbol: key.kind.symbol, icon: key.kind.headerIcon, tint: key.kind.tint, destructive: false)
                if let node { SubscriptionFavorite(node: node) }
                if resources.fallback == key { WaylineTag(String(localized: "兜底"), kind: .highlighted) }
                HStack {
                    Button(String(localized: "上一项", table: "Subscriptions"), systemImage: "chevron.left") { page.move(-1) }
                        .disabled(page.offset == 0)
                    Text(verbatim: "\(page.offset + 1) / \(page.order.count)").monospacedDigit()
                    Button(String(localized: "下一项", table: "Subscriptions"), systemImage: "chevron.right") { page.move(1) }
                        .disabled(page.offset + 1 == page.order.count)
                }.fixedSize().buttonStyle(.waylineSecondary)
            }
            if key.kind != .rules {
                WaylineSegments(title: key.kind.itemTitle, values: tabs, selection: Binding(get: { page.tab }, set: { tab in
                    searching = false
                    page.tab = tab
                    page.resetScroll()
                }), label: label) { tab in
                    Text(label(tab))
                }.controlSize(.large)
            }
            if page.tab == .yaml {
                SubscriptionYAML(text: row.yaml, query: $page.yamlQuery, focus: $searching).id(key)
            } else {
                details(page).id(page.id)
            }
            Divider()
            HStack {
                Label(footnote, systemImage: page.tab == .yaml ? "lock" : "info.circle")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).lineLimit(2)
                Spacer()
                if key.kind == .rules && !path.isEmpty, let locate {
                    Button(String(localized: "在规则列表中定位", table: "Subscriptions")) { locate(key); dismiss() }
                        .buttonStyle(.waylineSecondary)
                }
                Button("完成") { dismiss() }.buttonStyle(.waylinePrimary).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 676, height: min(key.kind == .rules ? 480 : 634, max(410, height - 38)))
        .dialogSurface()
        .background {
            Button("关闭") {
                if searching || (page.tab == .yaml ? !page.yamlQuery.isEmpty : !page.query.isEmpty) {
                    searching = false
                    if page.tab == .yaml { page.yamlQuery = "" } else { page.query = "" }
                } else { dismiss() }
            }.keyboardShortcut(.cancelAction).hidden()
        }
    }

    private var footnote: String {
        if page.tab == .yaml { return String(localized: "只读 · 当前资源的完整定义", table: "Subscriptions") }
        if page.tab == .references { return String(localized: "仅统计原始订阅中的直接引用。", table: "Subscriptions") }
        switch key.kind {
        case .groups: return String(localized: "成员调整不会改变订阅原始内容。", table: "Subscriptions")
        case .rules: return String(localized: "序号按原始订阅中的规则顺序显示。", table: "Subscriptions")
        case .ruleProviders: return String(localized: "目标出口由引用此规则集的规则指定。", table: "Subscriptions")
        default: return String(localized: "敏感信息已隐藏", table: "Subscriptions")
        }
    }

    private func details(_ current: SubscriptionPage) -> some View {
        @Bindable var current = current
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if current.tab == .references { referenceSections }
                    else {
                        switch key.kind {
                        case .nodes: nodeSections
                        case .groups: groupSections
                        case .rules: ruleSections
                        case .proxyProviders, .ruleProviders: providerSections
                        }
                    }
                }
                .waylineScrollContent(parentInset: 20).padding(.vertical, 2)
            }
            .padding(.horizontal, -20)
            .scrollPosition($current.scroll)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { current.viewport = $0 }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                current.position = max(0, y)
            }
            .task {
                // Lazy stacks estimate the heights of offscreen rows. Restore
                // the clicked resource at its previous viewport position.
                if let (target, point) = current.anchor {
                    current.anchor = nil
                    proxy.scrollTo(target, anchor: point)
                } else if let y = current.restore {
                    current.scroll.scrollTo(y: y)
                } else if let highlight = current.highlight {
                    proxy.scrollTo(highlight, anchor: .center)
                }
                current.restore = nil
            }
            .onChange(of: current.query) { current.scroll.scrollTo(edge: .top) }
        }
    }

    func follow(_ target: ResourceKey, highlight: ResourceKey? = nil) {
        searching = false
        page.restore = page.position
        if page.position > 0, let rect = page.frames[target], page.viewport > rect.height {
            let relative = max(0, min(1, rect.minY / (page.viewport - rect.height)))
            page.anchor = (target, UnitPoint(x: 0.5, y: relative))
        }
        path.append(SubscriptionPage(kind: target.kind, row: target.index,
                                     order: Array(document[target.kind].indices), highlight: highlight))
    }

    func showEmbedded(_ rows: [SourceRow], index: Int) {
        searching = false
        page.restore = page.position
        path.append(SubscriptionPage(kind: .nodes, row: index, order: Array(rows.indices), embedded: rows))
    }

    func heading(_ title: String, count: Int? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title).font(theme.fonts.cardTitle)
            if let count { WaylineCountBadge(count) }
        }
    }

    func search(_ title: String) -> some View {
        @Bindable var page = page
        return WaylineSearchField(title: title, query: $page.query, focus: $searching)
            .frame(maxWidth: 272)
            .background { Button("查找") { searching = true }.keyboardShortcut("f").hidden() }
    }

    @ViewBuilder func link(_ target: ResourceKey?, title: String, detail: String = "", symbol: String? = nil,
              prefix: String? = nil, highlight: ResourceKey? = nil) -> some View {
        let owner = page
        let button = Button { if let target { follow(target, highlight: highlight) } } label: {
            HStack(spacing: 8) {
                if let prefix { Text(prefix).foregroundStyle(theme.colors.muted).monospacedDigit().frame(minWidth: 40, alignment: .leading) }
                if let glyph = symbol.map(RoutingGlyph.system) ?? target?.kind.glyph {
                    glyph.icon(18).foregroundStyle(target?.kind.tint ?? theme.colors.muted).frame(width: 18)
                }
                Text(verbatim: title).lineLimit(2).help(title)
                if let target, target == resources.fallback {
                    WaylineTag(String(localized: "兜底"), kind: .highlighted)
                }
                Spacer()
                if !detail.isEmpty { Text(verbatim: detail).foregroundStyle(theme.colors.muted).lineLimit(2).help(detail) }
                if target != nil { Image(systemName: "chevron.right").foregroundStyle(theme.colors.muted) }
            }.padding(7).contentShape(Rectangle())
                .background(target != nil && target == page.highlight ? theme.colors.accent.opacity(0.14) : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.waylineRow)
        if let target {
            button.id(target).onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView) } action: { rect in
                owner.frames[target] = rect
            }
        } else { button.disabled(true) }
    }
}
