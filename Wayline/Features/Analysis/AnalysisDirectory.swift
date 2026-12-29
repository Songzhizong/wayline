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

extension AnalysisLabels {
    // Artwork is local. Never contact an observed host or infer its recorded service from the icon.
    static func websiteIcons(_ services: RoutingServices) -> [String: Set<String>] {
        var icons = [String: Set<String>]()
        for target in ServiceTarget.presets {
            guard let id = ServiceSelection.service(for: target, in: services), let host = ServiceSelection.host(target) else { continue }
            icons[host, default: []].insert(id)
            icons[RuleDomainScopes.bundled.site(host), default: []].insert(id)
        }
        return icons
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
            return analysisText("来源未知")
        }
        return name(.owner, id.uuidString)
    }

    func subtitle(_ field: TrafficDimension, _ key: String) -> String {
        switch field {
        case .service: return model.personal.value.services.service(key)?.category.title ?? analysisText("无法确认")
        case .path: return source(key)
        case .owner: return field.title
        default: return field.title
        }
    }

    @ViewBuilder func icon(_ field: TrafficDimension, _ key: String, size: CGFloat) -> some View {
        switch field {
        case .app:
            ConnectionIcon(process: processes[key] ?? Self.process(key), size: size)
        case .service:
            RoutingLogo(service: model.personal.value.services.service(key), size: size)
        case .path:
            ServerRegionIcon(region: region(key), size: size)
        case .site, .host, .subdomain:
            if let ids = icons[key], ids.count == 1, let id = ids.first,
               let service = model.personal.value.services.service(id) {
                RoutingLogo(service: service, size: size)
            } else {
                Image(systemName: "globe").font(.system(size: size * 0.8)).foregroundStyle(.secondary)
                    .frame(width: size, height: size)
            }
        default:
            Image(systemName: field == .owner ? "tray.full" : field == .ip ? "network" : "globe")
                .font(.system(size: size * 0.8)).foregroundStyle(.secondary).frame(width: size, height: size)
        }
    }
}

struct AnalysisDirectory: View {
    @Environment(\.wayline) private var theme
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
        case .apps: analysisText("搜索应用、进程或标识")
        case .services: analysisText("搜索服务")
        case .websites: analysisText("搜索网站")
        default: analysisText("搜索节点或来源")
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
            if page == .services, let category = state.category, services.service(row.key)?.category != category { return false }
            guard !query.isEmpty else { return true }
            let values = [row.key, labels.name(field, row.key), labels.subtitle(field, row.key),
                          page == .apps ? labels.processes[row.key]?.name ?? "" : ""]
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
                Text(analysisText(page.rawValue) + "  " + count.formatted()).foregroundStyle(.secondary)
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
        WaylineCard(height: .fill) {
            modes
            WaylineSearchField(title: placeholder, query: search)
            controls(page == .websites ? items.identifiedCount : matches.count)
            WaylineScrollView(parentInset: theme.metrics.cardInset) {
                LazyVStack(spacing: 4) {
                    if matches.isEmpty {
                        if !search.wrappedValue.isEmpty || state.category != nil {
                            Text(analysisText("无匹配结果")).foregroundStyle(.secondary)
                            Button(analysisText(state.category == nil ? "清除搜索" : "清除筛选")) {
                                search.wrappedValue = ""
                                state.category = nil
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
                        entry(row, maximum: matches.first.map(state.sort.value) ?? 0)
                    }
                    if page == .websites && items.identifiedCount > matches.count {
                        Button(analysisText("显示更多")) { state.query.siteLimit += 100 }
                    }
                }.scrollTargetLayout().disabled(loading)
            }.scrollPosition(id: $state.position)
        }.padding(.vertical, 16)
    }

    private func entry(_ row: TrafficSummary, maximum: Int) -> some View {
        let name = labels.name(field, row.key)
        return Button {
            state.query.selected = row.key
            state.query.limit = 100
            state.detailPosition = nil
        } label: {
            HStack(spacing: 9) {
                labels.icon(field, row.key, size: 30)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(name).font(.headline).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 3)
                        Text(state.sort.label(row)).font(.callout).monospacedDigit().fixedSize()
                    }
                    if page == .services || field == .path {
                        Text(labels.subtitle(field, row.key)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else if state.sort != .recent {
                        TrafficBar(value: state.sort.value(row), maximum: maximum)
                    }
                }
            }.padding(9).contentShape(Rectangle())
                .background(Color.accentColor.opacity(selected?.key == row.key ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain).help(name).accessibilityAddTraits(selected?.key == row.key ? .isSelected : [])
    }
}
