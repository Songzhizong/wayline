import SwiftUI
import WaylineDomain

struct ServiceInspection: Identifiable { let id: String }

struct ServiceDetail: View {
    @Environment(\.wayline) private var theme
    let services: RoutingServices
    let id: String
    let rules: [PersonalRule]
    let term: String
    var reveal: ((UUID) -> Void)?
    @ViewState private var showingRules = false
    @ViewState private var collapsed = Set<Int>()
    @ViewState private var searching = false
    @ViewState private var filter = ""

    private var sections: [String] {
        [String(localized: "精确域名", table: "Rules"), String(localized: "域名后缀", table: "Rules"),
         String(localized: "仅子域", table: "Rules"), String(localized: "IP 地址"),
         String(localized: "IPv4 网段", table: "Rules"), String(localized: "IPv6 网段", table: "Rules")]
    }

    private func copy(_ rows: [RoutingAddress]) {
        guard !rows.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(RoutingAddress.clipboard(rows), forType: .string)
    }

    var body: some View {
        let item = services.service(id)
        let rows = services.entries[id] ?? []
        let references = rules.resolvedRules.filter { $0.serviceIDs?.contains(id) == true }
        let addressesTitle = String(localized: "目标地址", table: "Rules")
        let rulesTitle = String(localized: "引用规则", table: "Rules")
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack {
                RoutingLogo(service: item, size: 30)
                Text(services.name(id)).font(theme.fonts.contentTitle)
                if let item { Text(item.category.title).font(theme.fonts.compactBody).foregroundStyle(.secondary) }
                if services.retired.contains(id) { Text("已下架", tableName: "Rules").foregroundStyle(theme.colors.warning) }
            }
            if let item {
                Text(Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true ? item.zh : item.en)
                    .font(theme.fonts.compactBody).fixedSize(horizontal: false, vertical: true)
            }
            if let source = services.restored[id] {
                Text("来自备份 · \(source.uuidString.prefix(8))", tableName: "Rules").font(theme.fonts.caption)
            }
            HStack {
                WaylineSegments(title: services.name(id), values: [false, true], selection: $showingRules,
                                label: { $0 ? "\(rulesTitle) \(references.count)" : "\(addressesTitle) \(rows.count)" }) { rules in
                    HStack(spacing: 6) {
                        Text(rules ? rulesTitle : addressesTitle)
                        WaylineCountBadge(rules ? references.count : rows.count, inline: true)
                    }
                }.frame(width: theme.metrics.wideControlWidth)
                Spacer()
                if !showingRules {
                    Button { searching.toggle(); filter = "" } label: {
                        Image(systemName: "magnifyingglass")
                    }.buttonStyle(.waylineIcon).accessibilityLabel(String(localized: "搜索地址", table: "Rules"))
                    Button { copy(rows) } label: { Image(systemName: "doc.on.doc") }
                        .disabled(rows.isEmpty).buttonStyle(.waylineIcon).help(String(localized: "复制全部地址", table: "Rules"))
                        .accessibilityLabel(String(localized: "复制全部地址", table: "Rules"))
                }
            }.frame(minHeight: theme.metrics.secondaryHeight)
            if !showingRules && searching {
                WaylineSearchField(title: String(localized: "搜索地址", table: "Rules"), query: $filter, autofocus: true)
                    .onExitCommand { searching = false; filter = "" }
            }
            Group {
                if showingRules {
                    referenceList(references)
                } else if rows.isEmpty {
                    WaylineEmptyState(title: String(localized: "缺少服务数据", table: "Rules"), size: .compact, tone: .warning)
                } else {
                    addresses(rows)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 86, maxHeight: .infinity)
            .waylineCardSurface(.list)
        }.onChange(of: term) {
            showingRules = false
            searching = false
            filter = ""
            collapsed.removeAll()
        }
    }

    @ViewBuilder private func referenceList(_ references: [PersonalRule]) -> some View {
        if references.isEmpty {
            WaylineEmptyState(title: String(localized: "暂未被规则引用", table: "Rules"), size: .compact)
        } else {
            WaylineScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(references) { rule in
                        let parent = rules.parent(of: rule.id)
                        Button { reveal?(rule.id) } label: {
                            HStack {
                                Text((parent.map { $0.name + " / " } ?? "") + rule.name).lineLimit(1)
                                Spacer()
                                if !rule.enabled { Text("已停用").foregroundStyle(.secondary) }
                                if reveal != nil { Image(systemName: "chevron.right") }
                            }.frame(height: 30).padding(.horizontal, 10).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(reveal == nil)
                        if rule.id != references.last?.id { Divider() }
                    }
                }
            }
        }
    }

    private func addresses(_ rows: [RoutingAddress]) -> some View {
        let query = filter.isEmpty ? term : filter
        let shown = filter.isEmpty ? rows : rows.filter { $0.matches(filter) }
        let groups = Dictionary(grouping: shown, by: \.section)
        let hit = query.isEmpty ? nil : shown.sorted { $0.section < $1.section }.first { $0.matches(query) }
        return ScrollViewReader { proxy in
            WaylineScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if shown.isEmpty { Text("没有匹配的地址", tableName: "Rules").padding() }
                    ForEach(groups.keys.sorted(), id: \.self) { index in
                        let values = groups[index] ?? []
                        Section {
                            if !collapsed.contains(index) {
                                ForEach(values, id: \.self) { row in
                                    HStack {
                                        Text(verbatim: row.value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                        Spacer(minLength: 4)
                                        Button { copy([row]) } label: { Image(systemName: "doc.on.doc") }
                                            .buttonStyle(.plain).foregroundStyle(.secondary)
                                            .accessibilityLabel(String(localized: "复制") + " " + row.value)
                                    }.font(theme.fonts.compactBody).padding(.leading, 27).padding(.trailing, 8).padding(.vertical, 5)
                                        .background(!query.isEmpty && row.matches(query) ? theme.colors.accent.opacity(0.18) : .clear)
                                        .id(row)
                                    Divider()
                                }
                            }
                        } header: {
                            Button {
                                if !collapsed.insert(index).inserted { collapsed.remove(index) }
                            } label: {
                                HStack {
                                    Image(systemName: collapsed.contains(index) ? "chevron.right" : "chevron.down").frame(width: 14)
                                    Text(sections[index]).font(theme.fonts.label)
                                    WaylineCountBadge(values.count, inline: true)
                                    Spacer()
                                }.padding(6).background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(.plain).background(theme.colors.card)
                        }
                    }
                }.padding(4)
            }.onChange(of: query, initial: true) { previous, current in
                guard let hit else { return }
                if previous != current { collapsed.remove(hit.section) }
                guard !collapsed.contains(hit.section) else { return }
                Task { @MainActor in await Task.yield(); proxy.scrollTo(hit, anchor: .center) }
            }
        }
    }
}

struct ServiceTags: View {
    let services: RoutingServices
    let ids: [String]
    let inspect: (String) -> Void
    var remove: ((String) -> Void)?

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 176), spacing: 8)], alignment: .leading) {
            ForEach(ids, id: \.self) { id in
                HStack(spacing: 6) {
                    Button { inspect(id) } label: {
                        HStack {
                            RoutingLogo(service: services.service(id), size: 21)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(services.name(id)).fontWeight(.medium)
                                if services.retired.contains(id) { Text("已下架", tableName: "Rules").font(.caption) }
                                if !services.contains(id) { Text("缺少服务数据", tableName: "Rules").font(.caption) }
                            }.fixedSize(horizontal: false, vertical: true)
                        }
                    }.buttonStyle(.plain)
                    Spacer(minLength: 0)
                    if let remove {
                        Button { remove(id) } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel(String(localized: "移除服务", table: "Rules") + " " + services.name(id))
                    }
                }.padding(8).waylineCardSurface(.compact)
            }
        }
    }
}
