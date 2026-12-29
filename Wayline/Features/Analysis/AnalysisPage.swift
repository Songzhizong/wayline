import SwiftUI
import WaylineDomain
import WaylineApplication
import WaylinePersistence

@MainActor @Observable
final class AnalysisNavigation {
    struct Scope {
        let app: String?
        var field: TrafficDimension = .target
        let target: String?
        let label: String
        func matches(_ item: Connection) -> Bool {
            if let app, (item.process.bundleID ?? item.process.path) != app { return false }
            let name = (item.host ?? item.sniffHost ?? item.ip ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if field == .ip { return item.ip == target || name == target }
            if field == .site { return RuleDomainScopes.bundled.site(name) == target }
            return target == nil || name == target
        }
    }
    var query = AnalysisQuery()
    var connections: Scope?
    var search = ""
    var sort = AppSort.total
    var position: String?
    var detailPosition: String?
    var category: RoutingService.Category?
    private struct Location {
        let query: AnalysisQuery
        let search: String
        let sort: AppSort
        let category: RoutingService.Category?
        let position, detailPosition: String?
    }
    private var history = [Location]()
    var canGoBack: Bool { !history.isEmpty }

    func open(_ field: TrafficDimension, key: String? = nil, from source: String? = nil) {
        history.append(Location(query: query, search: search, sort: sort, category: category,
                                position: position, detailPosition: detailPosition))
        if let source {
            // The empty source also exists on direct and rejected connections outside the exits tab.
            if query.field == .owner && source.isEmpty { query.filter(.result, Connection.Result.proxy.rawValue) }
            query.filter(query.field, source)
        }
        let destination: TrafficDimension
        switch field {
        case .target:
            destination = key.map(ServerRegion.isIP) == true ? .ip : .host
            // A target row groups only IP-only requests, unlike the IP directory.
            if destination == .ip, let key { query.filter(.target, key) }
        case .subdomain: destination = .host
        default: destination = field
        }
        query.field = destination
        query.selected = key
        query.detail = destination == .app ? .target : destination == .service ? .site : .app
        query.limit = 100
        query.siteLimit = 100
        query.siteOrder = .total
        query.siteSearch = ""
        search = ""
        sort = .total
        position = key
        detailPosition = nil
        category = nil
    }

    func back() {
        guard let prior = history.popLast() else { return }
        query = prior.query
        search = prior.search
        sort = prior.sort
        category = prior.category
        position = prior.position
        detailPosition = prior.detailPosition
    }

    func reset() {
        history.removeAll()
        query = AnalysisQuery()
        connections = nil
        search = ""
        position = nil
        detailPosition = nil
        category = nil
        sort = .total
    }
}

extension TrafficDimension {
    var title: String {
        switch self {
        case .app: analysisText("应用")
        case .service: analysisText("服务")
        case .path: analysisText("实际出口")
        case .target: analysisText("访问目标")
        case .site: analysisText("主域名")
        case .host: analysisText("完整域名")
        case .ip: analysisText("IP 地址")
        case .subdomain: analysisText("子域名")
        case .owner: analysisText("按订阅")
        case .rule: analysisText("命中规则")
        case .result: analysisText("分流结果")
        case .inbound: analysisText("入站方式")
        default: ""
        }
    }
}

func trafficSize(_ bytes: Int) -> String {
    bytes.formatted(.byteCount(style: .decimal, spellsOutZero: false))
}

func trafficShare(_ value: Int, of total: Int) -> String {
    guard total > 0 else { return "—" }
    return (Double(value) / Double(total)).formatted(.percent.precision(.fractionLength(0...1)))
}

@MainActor
struct AnalysisLabels {
    let model: OverviewModel
    var processes = [String: Connection.Process]()
    var nodes = [String: ProxyNode]()
    var icons = [String: Set<String>]()

    static func process(_ key: String) -> Connection.Process {
        guard !key.isEmpty else { return .init() }
        if key.hasPrefix("/") { return .init(name: (key as NSString).lastPathComponent, path: key) }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: key) else {
            return .init(app: key, bundleID: key)
        }
        let name = FileManager.default.displayName(atPath: url.path)
        return .init(app: (name as NSString).deletingPathExtension, bundleID: key, bundle: url.path,
                     name: Bundle(url: url)?.executableURL?.lastPathComponent)
    }

    func name(_ dimension: TrafficDimension, _ key: String) -> String {
        if dimension == .owner {
            if key.hasPrefix("personal:") { return source(key) + " · " + name(.path, key) }
            if key.isEmpty { return analysisText("来源未知") }
            return model.configurations.first { $0.key == key }?.label ?? analysisText("已移除") + " · " + key.prefix(6)
        }
        if key.isEmpty {
            return dimension == .target ? analysisText("未记录") : analysisText("未识别")
        }
        switch dimension {
        case .app: return (processes[key] ?? Self.process(key)).label
        case .service: return key == ":ambiguous" ? analysisText("多个服务") : model.personal.value.services.name(key)
        case .path:
            if key == ":代理" { return analysisText("未识别代理") }
            if key.hasPrefix(":") { return analysisText(String(key.dropFirst())) }
            if let node = nodes[key] { return node.name }
            if let name = model.local?.outlets[key] { return name }
            if model.local == nil { return key }
            return analysisText("无法确认") + " · " + key.suffix(8)
        case .result: return analysisText(key)
        case .rule:
            if let id = UUID(uuidString: String(key.suffix(36))) {
                return (model.personal.value.rules.rule(id: id)?.name ?? analysisText("历史规则")) + " · " + key.prefix(6)
            }
            return analysisText(key)
        default: return key
        }
    }
}

struct AnalysisPage: View {
    let session: AppSession
    let width: CGFloat
    let navigate: (Destination) -> Void
    @ViewState private var snapshot: AnalysisSnapshot?
    @ViewState private var loaded: AnalysisQuery?
    @ViewState private var completed: ContinuousClock.Instant?
    @ViewState private var failed = false
    @ViewState private var processes = [String: Connection.Process]()
    @ViewState private var custom = false
    @ViewState private var filtering = false
    @ViewState private var retry = 0
    private var monitor: TrafficMonitor { session.traffic }
    private var state: AnalysisNavigation { session.analysis }
    private var query: AnalysisQuery { state.query }
    private var labels: AnalysisLabels {
        let model = session.overview
        var labels = AnalysisLabels(model: model, processes: processes)
        if query.tab == .websites || query.detail == .site {
            labels.icons = AnalysisLabels.websiteIcons(model.personal.value.services)
        }
        if query.tab == .exits || query.tab == .overview || query.detail == .path || query.filters[.path] != nil || filtering {
            if let catalog = model.personal.catalog {
                for node in catalog.servers + catalog.chains { labels.nodes[node.id] = node }
            }
            for source in model.configurations {
                for node in source.subscriptionNodes { labels.nodes[node.id] = node }
            }
        }
        return labels
    }
    private var hidden: Bool { session.panel.activity.occluded || session.panel.activity.suspended }

    private struct Request: Equatable {
        let query: AnalysisQuery
        let hidden, busy, enabled: Bool
        let earliest: Date?
        let retry: Int
    }

    var body: some View {
        let request = Request(query: query, hidden: hidden, busy: monitor.busy,
                              enabled: monitor.usage?.preferences.enabled == true, earliest: monitor.usage?.earliest, retry: retry)
        VStack(spacing: 0) {
            conditions
            if failed || monitor.failed {
                Label(analysisText("网络统计不可用"), systemImage: "exclamationmark.triangle")
            } else if !request.enabled && request.earliest != nil {
                Button(analysisText("记录已关闭 · 管理记录")) { session.navigation.show(.networkHistory) }.buttonStyle(.link).padding(.top, 10)
            }
            if !request.busy, let earliest = request.earliest, let snapshot, earliest > snapshot.range.start,
               earliest < snapshot.range.end, !snapshot.items.rows.isEmpty {
                Text(analysisText("最早记录") + "  " + earliest.formatted(date: .abbreviated, time: .shortened))
                    .font(.callout).foregroundStyle(.secondary).padding(.top, 8)
            }
            if request.busy {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snapshot, (!snapshot.items.rows.isEmpty || query.tab == .websites && (request.enabled || request.earliest != nil)), loaded?.field == query.field {
                Group {
                    if query.tab != .overview {
                        AnalysisProfile(session: session, snapshot: snapshot, labels: labels, width: width, loading: loaded != query, navigate: navigate)
                    } else {
                        AnalysisOverview(snapshot: snapshot, labels: labels, state: state, width: width).disabled(loaded != query)
                    }
                }
                .overlay { if loaded != query { ProgressView().allowsHitTesting(false) } }
            } else if snapshot?.items.rows.isEmpty == true || failed || monitor.failed {
                let filtered = !query.filters.isEmpty
                let gap = snapshot?.timeline.gaps.isEmpty == false
                let empty = request.enabled || request.earliest != nil ? "此范围暂无记录" : "尚未记录网络统计"
                WaylineEmptyState(title: analysisText(gap ? "记录有缺口" : filtered ? "无匹配结果" : empty),
                                  symbol: "chart.bar.xaxis", detail: analysisText(query.tab == .websites ? "网站明细仅在开启后记录" : "仅统计经 Wayline 的流量。网站明细需单独开启。")) {
                    Button(analysisText("管理记录")) { session.navigation.show(.networkHistory) }
                    if failed { Button(analysisText("重试")) { retry += 1 } }
                    Button(analysisText("查看当前连接")) { navigate(.connections) }
                }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .toolbar {
            WaylinePageHeader(page: .analysis, compact: width < 770) {
                if state.canGoBack {
                    Button(analysisText("返回"), systemImage: "chevron.left") { state.back() }
                        .labelStyle(.iconOnly).keyboardShortcut("[", modifiers: .command)
                }
                if width < 850 {
                    Menu(analysisText(query.tab.rawValue)) {
                        ForEach(AnalysisTab.allCases, id: \.self) { tab in
                            Button(analysisText(tab.rawValue)) { state.open(tab.field) }
                        }
                    }.fixedSize()
                } else {
                    WaylineSegments(title: analysisText("网络分析"), values: AnalysisTab.allCases,
                                    selection: Binding(get: { query.tab }, set: { state.open($0.field) })) {
                        analysisText($0.rawValue)
                    }.frame(width: min(450, width * 0.42))
                }
            }
            ToolbarItemGroup(placement: .primaryAction) { controls }
        }
        .task(id: request) { await refresh(request) }
        .onDisappear {
            let history = monitor.history
            Task { await history.releaseReportCache() }
        }
    }

    private func refresh(_ request: Request) async {
        if request.busy {
            loaded = nil
            snapshot = nil
            processes = [:]
            filtering = false
            return
        }
        guard !request.hidden else { return }
        let history = monitor.history
        // Auto-selecting the first result restarts this task. Query duration and historical
        // range end are unrelated to the time since the last successful refresh.
        if loaded == request.query, !failed, let completed, completed.duration(to: .now) < .seconds(1) {
            if !request.enabled || request.query.zoom != nil || [.yesterday, .custom].contains(request.query.period) { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
        repeat {
            do {
                if loaded?.siteSearch != request.query.siteSearch, !request.query.siteSearch.isEmpty {
                    try await Task.sleep(for: .milliseconds(180))
                }
                let result = try await history.analysis(request.query)
                try Task.checkCancellation()
                guard query == request.query else { return }
                var next = [String: Connection.Process]()
                for row in result.apps.rows {
                    next[row.key] = processes[row.key] ?? AnalysisLabels.process(row.key)
                }
                processes = next
                loaded = request.query
                snapshot = result
                completed = .now
                failed = false
                if request.query.tab != .overview, request.query.selected == nil, let first = result.selected, width >= 850 {
                    state.query.selected = first.key
                    loaded = state.query
                }
            } catch {
                if !Task.isCancelled { failed = true; snapshot = nil }
                return
            }
            if !request.enabled || request.query.zoom != nil || [.yesterday, .custom].contains(request.query.period) { return }
            try? await Task.sleep(for: .seconds(30))
        } while !Task.isCancelled
    }

    @ViewBuilder private var controls: some View {
        Menu {
            ForEach(AnalysisPeriod.allCases, id: \.self) { item in
                Button(analysisText(item.rawValue)) {
                    if item == .custom { custom = true }
                    else { state.query.period = item; state.query.zoom = nil }
                }
            }
        } label: { Label(analysisText(query.period.rawValue), systemImage: "calendar").labelStyle(.titleAndIcon) }
        .popover(isPresented: $custom) {
            AnalysisDates(range: query.interval(.now), history: monitor.history, earliest: monitor.usage?.earliest) { range in
                state.query.custom = range
                state.query.period = .custom
                state.query.zoom = nil
                custom = false
            }
        }
        Button(analysisText("筛选"), systemImage: "line.3.horizontal.decrease.circle") {
            filtering = true
        }.popover(isPresented: $filtering) {
            AnalysisFilter(history: monitor.history, labels: labels, state: state)
        }
        Button(analysisText("管理记录"), systemImage: "gearshape") { session.navigation.show(.networkHistory) }
    }

    private func chips(_ field: TrafficDimension) -> some View {
        let keys = query.filters[field]?.sorted() ?? [String]()
        return ForEach(keys, id: \.self) { key in
            let label = field.title + " · " + labels.name(field, key)
            Button(label, systemImage: "xmark.circle") {
                state.query.filters[field]?.remove(key)
                if state.query.filters[field]?.isEmpty == true { state.query.filters[field] = nil }
            }
        }
    }

    @ViewBuilder private var conditions: some View {
        if query.zoom != nil || query.period == .custom || !query.filters.isEmpty {
            HStack {
                ScrollView(.horizontal) {
                    HStack {
                        if let interval = query.zoom ?? (query.period == .custom ? query.custom : nil) {
                            Button(interval.analysisLabel, systemImage: "xmark.circle") {
                                if query.zoom != nil { state.query.zoom = nil } else { state.query.period = .today }
                            }
                        }
                        ForEach(TrafficDimension.allCases, id: \.self) { field in
                            chips(field)
                        }
                    }.buttonStyle(.waylineGhost)
                }
                if !query.filters.isEmpty {
                    Button(analysisText("清除筛选")) { state.query.filters = [:] }.buttonStyle(.link)
                }
            }.padding(.horizontal, 16).padding(.top, 10)
        }
    }
}
