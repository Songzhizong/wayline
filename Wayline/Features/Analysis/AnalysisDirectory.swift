import SwiftUI
import WaylineApplication
import WaylineDomain
import WaylinePersistence

extension AppSort {
    var order: TrafficOrder {
        switch self {
        case .total: .total
        case .proxy: .proxy
        case .up: .uploaded
        case .down: .downloaded
        case .starts: .starts
        case .failed: .failures
        case .recent: .recent
        }
    }
}

enum AnalysisSourceScope: String, CaseIterable {
    case all = "全部", local = "本机", lan = "局域网"

    func includes(_ key: String) -> Bool {
        switch self {
        case .all: true
        case .local: !key.isEmpty && Connection.Source.lanIP(for: key) == nil
        case .lan: Connection.Source.lanIP(for: key) != nil
        }
    }
}

extension AnalysisLabels {
    func matchesSource(_ key: String, scope: AnalysisSourceScope, search: String) -> Bool {
        guard scope.includes(key) else { return false }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty { return true }
        if let ip = Connection.Source.lanIP(for: key) { return ip.localizedCaseInsensitiveContains(term) }
        return [key, name(.app, key), processes[key]?.name ?? ""].contains { $0.localizedCaseInsensitiveContains(term) }
    }

    func region(_ key: String) -> ServerRegion {
        if let region = model.local?.outletRegions[key] { return region }
        guard let node = nodes[key] else { return .unknown }
        return model.personal.memberRegion(node) ?? .identify(name: node.name)
    }

    func source(_ key: String) -> String {
        if key.hasPrefix("personal:") {
            if model.personal.catalog?.chains.contains(where: { $0.id == key }) == true { return analysisText("代理链") }
            return analysisText("个人代理")
        }
        guard let token = key.split(separator: ":").first, let id = UUID(uuidString: String(token)) else {
            return analysisText("订阅未知")
        }
        return name(.owner, id.uuidString)
    }

    func subtitle(_ field: TrafficDimension, _ key: String) -> String {
        switch field {
        case .app:
            if key.isEmpty { return "" }
            return Connection.Source.lanIP(for: key) == nil ? analysisText("本机应用") : analysisText("局域网")
        case .service: return model.personal.value.services.service(key)?.category.title ?? analysisText("无法确认")
        case .path: return source(key)
        case .owner: return field.title
        default: return field.title
        }
    }

    @ViewBuilder func rowIcon(_ field: TrafficDimension, _ key: String, size: CGFloat) -> some View {
        switch field {
        case .ip, .subdomain:
            EmptyView()
        case .site, .host, .target:
            Group {
                if let logo = BrandLogo(BrandIcon.lookup(key)) { logo }
                else { Image(systemName: "globe").font(.system(size: size * 0.78)).foregroundStyle(.secondary) }
            }.frame(width: size, height: size).accessibilityHidden(true)
        default:
            icon(field, key, size: size)
        }
    }

    @ViewBuilder func icon(_ field: TrafficDimension, _ key: String, size: CGFloat) -> some View {
        switch field {
        case .app:
            if Connection.Source.lanIP(for: key) != nil {
                LANSourceIcon(size: size)
            } else {
                ConnectionIcon(process: processes[key] ?? Self.process(key), size: size)
            }
        case .service:
            RoutingLogo(service: model.personal.value.services.service(key), size: size)
        case .path:
            ServerRegionIcon(region: region(key), size: size)
        case .site, .host, .subdomain, .target:
            Group {
                if let logo = BrandLogo(BrandIcon.lookup(key)) { logo }
                else { RoutingGlyph.globe.image }
            }.frame(width: size, height: size).accessibilityHidden(true)
        case .owner where key.hasPrefix("personal:"):
            Image(systemName: "tray.full")
                .font(.system(size: size * 0.8)).foregroundStyle(.secondary).frame(width: size, height: size)
        case .owner:
            model.profileGlyph(key).icon(size)
        default:
            (field == .ip ? RoutingGlyph.network : .globe).icon(size)
        }
    }
}

struct AnalysisDirectory: View {
    @Bindable var state: AnalysisNavigation
    let items: TrafficReport
    let selected: TrafficSummary?
    let labels: AnalysisLabels
    let loading, recordsWebsites, hasGaps: Bool

    private var field: TrafficDimension { state.query.field }
    private var page: AnalysisTab { field.tab }
    private var services: RoutingServices { labels.model.personal.value.services }

    private var search: Binding<String> {
        Binding(get: { page == .websites ? state.query.siteSearch : state.search }, set: { text in
            if page == .websites {
                state.query.siteSearch = text
                state.query.siteLimit = 100
                state.query.selected = nil
            } else { state.search = text }
        })
    }

    private var placeholder: String {
        switch page {
        case .apps: analysisText("搜索应用或来源 IP")
        case .services: analysisText("搜索服务")
        case .websites: analysisText("搜索网站")
        default: analysisText("搜索节点或订阅")
        }
    }

    private var rows: [TrafficSummary] {
        if page == .websites {
            if let selected, !items.rows.contains(where: { $0.key == selected.key }) {
                return items.rows + [selected]
            }
            return items.rows
        }
        let query = state.search.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.rows.filter { row in
            if page == .apps { return labels.matchesSource(row.key, scope: state.sourceScope, search: query) }
            if page == .services, let category = state.category, services.service(row.key)?.category != category { return false }
            guard !query.isEmpty else { return true }
            let values = [row.key, labels.name(field, row.key), labels.subtitle(field, row.key)]
            return values.contains { $0.localizedCaseInsensitiveContains(query) }
        }.sorted { state.sort.value($0) > state.sort.value($1) }
    }

    @ViewBuilder private var modes: some View {
        if page == .websites || page == .exits {
            let options: [TrafficDimension] = page == .websites ? [.site, .host, .ip] : [.owner, .path]
            WaylineSegments(title: analysisText(page.rawValue), values: options,
                            selection: Binding(get: { field }, set: { state.open($0) })) {
                $0 == .path ? analysisText("按节点") : $0.title
            }.controlSize(.small)
        }
    }

    private func controls(_ count: Int) -> some View {
        HStack {
            if page == .services {
                Picker(analysisText("分类"), selection: $state.category) {
                    Text(analysisText("全部分类")).tag(nil as RoutingService.Category?)
                    ForEach(RoutingService.Category.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                }.labelsHidden().pickerStyle(.menu)
            } else {
                Text(analysisText(page.rawValue)).font(.headline)
                Text(count.formatted()).foregroundStyle(.secondary)
            }
            Spacer(minLength: 2)
            Menu("↓ " + analysisText(state.sort.rawValue)) {
                Picker(analysisText("排序"), selection: Binding(get: { state.sort }, set: { value in
                    state.sort = value
                    if page == .websites { state.query.siteOrder = value.order }
                })) {
                    ForEach(AppSort.allCases, id: \.self) { Text(analysisText($0.rawValue)).tag($0) }
                }.pickerStyle(.inline)
            }.menuStyle(.borderlessButton).fixedSize()
        }
    }

    var body: some View {
        let matches = rows
        VStack(spacing: 10) {
            VStack(spacing: 12) {
                modes
                WaylineSearchField(title: placeholder, query: search)
                if page == .apps {
                    WaylineSegments(title: field.title, values: AnalysisSourceScope.allCases,
                                    selection: $state.sourceScope) { analysisText($0.rawValue) }
                }
                controls(page == .websites ? items.identifiedCount : matches.count)
            }.padding(.horizontal, 14).padding(.top, 16)
            WaylineScrollView {
                LazyVStack(spacing: 1) {
                    if matches.isEmpty {
                        if !search.wrappedValue.isEmpty || state.category != nil || state.sourceScope != .all {
                            Text(analysisText("无匹配结果")).foregroundStyle(.secondary)
                            Button(analysisText(state.category == nil && state.sourceScope == .all ? "清除搜索" : "清除筛选")) {
                                search.wrappedValue = ""
                                state.category = nil
                                state.sourceScope = .all
                            }
                        } else if hasGaps {
                            Text(analysisText("记录有缺口"))
                        } else if !state.query.filters.isEmpty {
                            Text(analysisText("无匹配结果"))
                        } else {
                            Text(analysisText(recordsWebsites ? "此范围暂无记录" : "网站明细仅在开启后记录"))
                        }
                    }
                    ForEach(matches, id: \.key) { row in
                        entry(row)
                    }
                    if page == .websites && items.identifiedCount > matches.count {
                        Button(analysisText("显示更多")) { state.query.siteLimit += 100 }
                    }
                }.scrollTargetLayout().padding(.horizontal, 8).padding(.bottom, 12).disabled(loading)
            }.scrollPosition(id: $state.position)
        }
        .onChange(of: replacementSource(in: matches)) { _, first in
            if let first { select(first) }
        }
    }

    private func replacementSource(in matches: [TrafficSummary]) -> String? {
        // A directory can still hold the previous page's rows during a cross-page jump.
        // Only replace a selection hidden by this directory's search or source filter.
        guard page == .apps, !loading, let key = state.query.selected,
              selected?.key == key || state.query.filters[.app]?.contains(key) == false,
              !matches.contains(where: { $0.key == key }) else { return nil }
        return matches.first?.key
    }

    private func select(_ key: String) {
        state.query.selected = key
        state.query.limit = 100
        state.detailPosition = nil
    }

    private func entry(_ row: TrafficSummary) -> some View {
        let name = labels.name(field, row.key)
        return Button {
            select(row.key)
        } label: {
            HStack(spacing: 9) {
                labels.rowIcon(field, row.key, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(name).font(.headline).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 3)
                        Text(state.sort.label(row)).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                    }
                    if page == .services || field == .path || (page == .apps && !row.key.isEmpty) {
                        Text(labels.subtitle(field, row.key)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }.padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
                .background(Color.accentColor.opacity(selected?.key == row.key ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain).help(name).accessibilityAddTraits(selected?.key == row.key ? .isSelected : [])
    }
}
