import SwiftUI
import WaylineApplication
import WaylineDomain

extension ResourceKind {
    static let displayOrder: [Self] = [.nodes, .groups, .proxyProviders, .rules, .ruleProviders]
    var tint: Color {
        switch self {
        case .nodes: .blue
        case .groups: .purple
        case .proxyProviders: .teal
        case .rules: .indigo
        case .ruleProviders: .orange
        }
    }
}

struct SubscriptionOriginal: View {
    @Environment(OverviewModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let item: Subscription
    let store: SubscriptionStore
    @Binding var kind: ResourceKind
    var nodeFilter: Binding<SubscriptionNodeFilter?> = .constant(nil)
    var impacts: SubscriptionImpactIndex?
    var content: SubscriptionContent?
    var resourceJump: Binding<OverviewModel.SubscriptionJump?> = .constant(nil)
    var yaml = false
    var showYAML: (() -> Void)?
    @ViewState private var document: SourceDocument?
    @ViewState private var resources: SubscriptionResources?
    @ViewState private var detail: SubscriptionPage?
    @ViewState private var filters = [ResourceKind: SubscriptionResources.Filter]()
    @ViewState private var favoritesOnly = false
    @ViewState private var locate: SubscriptionResources.Key?
    @ViewState private var yamlQuery = ""
    @FocusState private var searching: Bool
    @ViewState private var error: String?
    @ViewState private var retry = 0

    var body: some View {
        VStack(spacing: 10) {
            if let document, document.id == item.id, document.version == item.cacheID {
                if yaml {
                    DialogHeader(size: .editor, title: String(localized: "原始 YAML", table: "Subscriptions"),
                                 subtitle: store.displayLabel(for: item), symbol: "chevron.left.forwardslash.chevron.right", icon: AnyView(RoutingGlyph.yaml.image), destructive: false)
                    SubscriptionYAML(text: document.text, query: $yamlQuery, focus: $searching)
                    Divider()
                    HStack {
                        Text("显示订阅原文，不包含个人调整。", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                        Spacer()
                        Button("完成") { dismiss() }.buttonStyle(.waylinePrimary)
                    }
                } else if let resources {
                    navigation(document)
                    let criteria = Binding(get: { filters[kind] ?? .init() }, set: { filters[kind] = $0 })
                    if kind == .nodes {
                        SubscriptionNodeList(resources: resources, catalog: catalog, filter: nodeFilter,
                                             criteria: criteria, favoritesOnly: $favoritesOnly) { row, order in
                            detail = SubscriptionPage(kind: .nodes, row: row.id, order: order)
                        }.id(document.version)
                    } else {
                        SubscriptionResourceList(resources: resources, kind: kind, catalog: catalog, filter: criteria,
                                                 locate: $locate) { row, order in
                            detail = SubscriptionPage(kind: kind, row: row, order: order)
                        }.id(kind)
                    }
                }
            } else if let error {
                WaylineErrorState(String(localized: "无法读取配置", table: "Subscriptions"), detail: error) {
                    Button("重新读取") { retry += 1 }
                }
            } else if item.cacheID == nil {
                WaylineEmptyState(title: String(localized: "暂无配置内容", table: "Subscriptions"), symbol: "doc", artwork: RoutingGlyph.profile(local: item.isLocal).image,
                                  detail: String(localized: "本机没有配置副本，请重新下载。", table: "Subscriptions"))
            } else {
                WaylineLoadingState(String(localized: "正在读取配置…", table: "Subscriptions"), style: .local, delayed: true)
            }
        }
        .padding(yaml ? 20 : 0)
        .task(id: [item.id.uuidString, item.cacheID?.uuidString ?? "", String(retry)]) {
            document = nil
            resources = nil
            detail = nil
            locate = nil
            filters[.rules]?.referringRules = nil
            error = nil
            guard item.cacheID != nil else { return }
            do {
                if let content {
                    let index = try await content.load(item, in: store)
                    resources = index
                    document = index.document
                } else {
                    let doc = try await store.originalDocument(for: item)
                    let index = yaml ? nil : try await SubscriptionResources(doc)
                    try Task.checkCancellation()
                    resources = index
                    document = doc
                }
            }
            catch { if !Task.isCancelled { self.error = sourceMessage(error) } }
        }
        .onChange(of: pendingResource, initial: true) { _, token in
            guard let token, let resources else { return }
            resourceJump.wrappedValue = nil
            guard let target = resources.resource(token: token) else {
                error = sourceMessage(SourceIssue.stale)
                document = nil
                return
            }
            detail = SubscriptionPage(kind: target.kind, row: target.index, order: resources.document[target.kind].map(\.id))
        }
        .sheet(item: $detail) { page in
            if let resources {
                SubscriptionResourceDialog(resources: resources, source: item, store: store, catalog: catalog,
                                           impacts: impacts, first: page, showRules: { ids in
                    var scope = SubscriptionResources.Filter()
                    scope.referringRules = ids
                    filters[.rules] = scope
                    locate = nil
                    kind = .rules
                }, locate: { target in
                    filters[target.kind] = .init()
                    kind = target.kind
                    locate = target
                })
            }
        }
        .background {
            if yaml {
                Button("关闭") {
                    if searching || !yamlQuery.isEmpty { searching = false; yamlQuery = "" }
                    else { dismiss() }
                }.keyboardShortcut(.cancelAction).hidden()
            }
        }
    }

    private var pendingResource: String? {
        guard let jump = resourceJump.wrappedValue, jump.id == item.id,
              document?.version == item.cacheID, document?.id == item.id else { return nil }
        return jump.token
    }

    private var catalog: ConfigurationCatalog? {
        model.configurations.first {
            $0.id == item.id && $0.version == item.cacheID && $0.revision == store.revisions[item.id, default: 0]
        }
    }

    private func navigation(_ doc: SourceDocument) -> some View {
        HStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    ForEach(ResourceKind.displayOrder) { value in
                        Button { kind = value } label: {
                            HStack(spacing: 4) {
                                Text(value.itemTitle).font(theme.fonts.secondaryNavigation)
                                WaylineCountBadge(doc[value].count, size: .compact)
                            }.padding(.vertical, 6)
                            .foregroundStyle(kind == value ? theme.colors.accent : theme.colors.ink)
                            .overlay(alignment: .bottom) {
                                if kind == value { Rectangle().fill(theme.colors.accent).frame(height: 2) }
                            }
                        }.buttonStyle(.plain)
                    }
                }.fixedSize()
                WaylinePicker(title: String(localized: "订阅内容", table: "Subscriptions"), selection: $kind,
                              choices: ResourceKind.displayOrder.map { ($0, $0.itemTitle + " " + doc[$0].count.formatted()) },
                              fillsWidth: false)
            }
            Spacer(minLength: 0)
            if let showYAML {
                Button(String(localized: "原始 YAML", table: "Subscriptions"),
                       systemImage: "chevron.left.forwardslash.chevron.right", action: showYAML)
                .buttonStyle(.waylineGhost).fixedSize()
            }
        }
    }
}

struct SubscriptionDetailsBar: View {
    @Environment(\.wayline) private var theme
    let enabled: Bool
    let open: () -> Void

    var body: some View {
        HStack {
            Button("查看详情", action: open).buttonStyle(.waylineGhost).disabled(!enabled)
            Spacer()
            Text("双击行查看详情", tableName: "Subscriptions")
                .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
        }
    }
}
