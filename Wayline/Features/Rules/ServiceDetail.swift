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
    @ViewState private var collapsed = Set<Int>()
    @ViewState private var searching = false
    @ViewState private var filter = ""
    @FocusState private var focused: Bool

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
        let references = rules.flatMap { $0.isGroup ? $0.members : [$0] }.filter { $0.serviceIDs?.contains(id) == true }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                RoutingLogo(service: item, size: 42)
                VStack(alignment: .leading) {
                    Text(services.name(id)).font(theme.fonts.contentTitle)
                    if let item { Text(item.category.title).foregroundStyle(.secondary) }
                }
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
                Label(String(localized: "目标地址"), systemImage: "globe").font(theme.fonts.section)
                WaylineCountBadge(rows.count, inline: true)
                Spacer()
                Button { searching.toggle(); filter = ""; focused = searching } label: {
                    Image(systemName: "magnifyingglass")
                }.buttonStyle(.waylineIcon).accessibilityLabel(String(localized: "搜索地址", table: "Rules"))
                Button { copy(rows) } label: { Image(systemName: "doc.on.doc") }
                    .disabled(rows.isEmpty).buttonStyle(.waylineIcon).help(String(localized: "复制全部地址", table: "Rules"))
                    .accessibilityLabel(String(localized: "复制全部地址", table: "Rules"))
            }
            if searching {
                WaylineSearchField(title: String(localized: "搜索地址", table: "Rules"), query: $filter, focus: $focused, autofocus: true)
            }
            if rows.isEmpty { Text("缺少服务数据", tableName: "Rules").foregroundStyle(theme.colors.warning) }
            else { addresses(rows) }
            HStack {
                Text("引用此服务的规则", tableName: "Rules").font(theme.fonts.section)
                WaylineCountBadge(references.count, inline: true)
            }
            if references.isEmpty {
                Text("暂未被规则引用", tableName: "Rules").foregroundStyle(.secondary)
            } else {
                WaylineScrollView {
                    VStack(spacing: 0) {
                        ForEach(references) { rule in
                            let parent = rules.parent(of: rule.id)
                            Button { reveal?(rule.id) } label: {
                                HStack {
                                    Text((parent.map { $0.name + " / " } ?? "") + rule.name).lineLimit(1)
                                    Spacer()
                                    if !rule.enabled || parent?.enabled == false { Text("已停用").foregroundStyle(.secondary) }
                                    if reveal != nil { Image(systemName: "chevron.right") }
                                }.frame(height: 30).padding(.horizontal, 10).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(reveal == nil)
                            if rule.id != references.last?.id { Divider() }
                        }
                    }
                }.frame(minHeight: 31, idealHeight: CGFloat(min(3, references.count)) * 31,
                        maxHeight: CGFloat(min(3, references.count)) * 31).waylineCardSurface(.compact)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func addresses(_ rows: [RoutingAddress]) -> some View {
        let query = filter.isEmpty ? term : filter
        let shown = filter.isEmpty ? rows : rows.filter { $0.matches(filter) }
        let groups = Dictionary(grouping: shown, by: \.section)
        let hit = query.isEmpty ? nil : shown.sorted { $0.section < $1.section }.first { $0.matches(query) }
        return ScrollViewReader { proxy in
            WaylineScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if shown.isEmpty { Text("没有匹配的地址", tableName: "Rules").padding() }
                    ForEach(groups.keys.sorted(), id: \.self) { index in
                        let values = groups[index] ?? []
                        Button {
                            if !collapsed.insert(index).inserted { collapsed.remove(index) }
                        } label: {
                            HStack {
                                Image(systemName: collapsed.contains(index) ? "chevron.right" : "chevron.down").frame(width: 14)
                                Text(sections[index]).font(theme.fonts.label)
                                WaylineCountBadge(values.count, inline: true)
                                Spacer()
                            }.padding(6).background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
                        }.buttonStyle(.plain)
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
                    }
                }.padding(4)
            }.onChange(of: term) { filter = "" }
            .onChange(of: query, initial: true) {
                if let hit {
                    collapsed.remove(hit.section)
                    Task { @MainActor in await Task.yield(); proxy.scrollTo(hit, anchor: .center) }
                }
            }
        }.frame(minHeight: 86, maxHeight: .infinity).waylineCardSurface(.compact)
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
