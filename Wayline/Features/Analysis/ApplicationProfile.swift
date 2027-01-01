import SwiftUI
import WaylineDomain
import WaylinePersistence

enum AppSort: String, CaseIterable {
    case total = "总流量", proxy = "代理流量", up = "上传", down = "下载", starts = "新建连接", failed = "已记录失败", recent = "最近活动"

    func value(_ row: TrafficSummary) -> Int {
        switch self {
        case .total: row.bytes
        case .proxy: row.proxyBytes ?? 0
        case .up: row.uploaded
        case .down: row.downloaded
        case .starts: row.connections
        case .failed: row.failures
        case .recent: Int(row.last.timeIntervalSince1970)
        }
    }

    func label(_ row: TrafficSummary) -> String {
        switch self {
        case .recent: row.last.formatted(date: .numeric, time: .shortened)
        case .starts, .failed: value(row).formatted()
        default: trafficSize(value(row))
        }
    }
}

struct AnalysisProfile: View {
    let session: AppSession
    let snapshot: AnalysisSnapshot
    let labels: AnalysisLabels
    let width: CGFloat
    let loading: Bool
    let navigate: (Destination) -> Void
    @ViewState private var editor: ConnectionRuleRequest?
    private var state: AnalysisNavigation { session.analysis }
    private var compact: Bool { width < 850 }
    private var model: OverviewModel { session.overview }
    private var field: TrafficDimension { state.query.detail }
    private var selectedKey: String? { snapshot.selected?.key }

    private var page: AnalysisTab { state.query.tab }

    var body: some View {
        @Bindable var navigation = state
        HStack(spacing: 0) {
            if !compact || state.query.selected == nil {
                AnalysisDirectory(state: state, items: snapshot.items, selected: snapshot.selected, labels: labels, loading: loading,
                                  recordsWebsites: session.traffic.usage?.preferences.websites == true,
                                  hasGaps: !snapshot.timeline.gaps.isEmpty)
                    .frame(width: compact ? nil : max(248, width * 0.27))
            }
            if !compact { Divider() }
            if !compact || state.query.selected != nil {
                VStack(alignment: .leading, spacing: 0) {
                    WaylineScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if compact {
                                Button(analysisText("返回列表"), systemImage: "chevron.left") { state.query.selected = nil }.buttonStyle(.link)
                            }
                            if let row = snapshot.selected {
                                if page == .apps && !labels.matchesSource(row.key, scope: state.sourceScope, search: state.search) {
                                    Text(analysisText("无匹配结果")).foregroundStyle(.secondary)
                                } else {
                                    profile(row)
                                }
                            } else {
                                VStack(spacing: 10) {
                                    Text(analysisText(!snapshot.timeline.gaps.isEmpty ? "记录有缺口" :
                                                      state.query.siteSearch.isEmpty && state.query.filters.isEmpty ? "此范围暂无记录" : "无匹配结果"))
                                    if !state.query.siteSearch.isEmpty {
                                        Button(analysisText("清除搜索")) { state.query.siteSearch = "" }
                                    } else if page == .websites && snapshot.items.rows.isEmpty {
                                        if session.traffic.usage?.preferences.websites != true {
                                            Text(analysisText("网站明细仅在开启后记录"))
                                        }
                                        Button(analysisText("管理记录")) { session.navigation.show(.websiteHistory) }
                                    } else {
                                        Button(analysisText("返回列表")) { state.query.selected = nil }
                                    }
                                }.frame(maxWidth: .infinity).padding(.top, 40)
                            }
                        }.scrollTargetLayout(isEnabled: page == .exits).padding(.vertical, 16).padding(.horizontal, 18)
                    }.scrollPosition(id: $navigation.detailPosition)
                    if page == .exits {
                        Label(analysisText("统计经 Wayline 转发的本机和局域网流量，套餐用量以订阅方为准。"), systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.bottom, 10)
                    }
                }.frame(maxWidth: .infinity).disabled(loading)
            }
        }
        .sheet(item: $editor) { request in
            if request.action == .create {
                PersonalRuleEditor(model: model, request: request.editor) { _ in editor = nil }
            } else {
                ConnectionRuleDialog(model: model, request: request) { _ in editor = nil }
            }
        }
    }

    @ViewBuilder private func profile(_ row: TrafficSummary) -> some View {
        let process = labels.processes[row.key] ?? Connection.Process()
        VStack(alignment: .leading, spacing: 14) {
            if page == .apps { header(row, process) }
            else { AnalysisObjectHeader(state: state, labels: labels, row: row, snapshot: snapshot, navigate: navigate) }
            Divider()
            metrics(row)
        }.id("metrics")
        AnalysisTrend(snapshot: snapshot) { state.query.zoom = $0 }
            .frame(height: 192).id("trend")
        Divider()
        if page == .exits {
            ExitRankings(state: state, snapshot: snapshot, labels: labels, key: row.key, compact: width < 970)
        } else {
            tabs.frame(maxWidth: 480)
            if field == .result { exceptions }
            else { table(process) }
        }
    }

    private func header(_ row: TrafficSummary, _ process: Connection.Process) -> some View {
        HStack(spacing: 12) {
            let ip = Connection.Source.lanIP(for: row.key)
            labels.icon(.app, row.key, size: 46)
            VStack(alignment: .leading, spacing: 4) {
                Text(labels.name(.app, row.key)).font(.title2.bold()).textSelection(.enabled)
                if ip != nil { Text(analysisText("局域网")).foregroundStyle(.secondary) }
                else if !row.key.isEmpty { Text(row.key).foregroundStyle(.secondary).textSelection(.enabled) }
            }.lineLimit(1).truncationMode(.middle).help(ip ?? row.key)
            Spacer()
            if ip != nil {
                currentConnections(row.key, target: nil)
            } else if canIdentify(process) {
                Button(analysisText("创建规则"), systemImage: "plus") { open(.create, process, nil) }
                    .buttonStyle(.waylinePrimary).disabled(!canEdit)
            }
            Menu {
                if ip == nil { actions(process, target: nil) }
                Section(analysisText("入站方式")) {
                    ForEach(snapshot.inbounds, id: \.key) { item in
                        Text(labels.name(.inbound, item.key) + "  ·  " + trafficSize(item.bytes))
                    }
                }
            } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel(analysisText("更多操作"))
        }
    }

    private func metrics(_ row: TrafficSummary) -> some View {
        let count = snapshot.targets.identifiedCount
        return HStack(spacing: 16) {
            metric("总流量", trafficSize(row.bytes))
            Divider()
            switch page {
            case .apps:
                metric("代理流量", trafficSize(row.proxyBytes ?? 0))
                Divider()
                metric("访问目标", count > 0 ? count.formatted() : analysisText("未记录"))
            case .exits:
                metric("下载", trafficSize(row.downloaded))
                Divider()
                metric("上传", trafficSize(row.uploaded))
            default:
                metric("代理占比", trafficShare(row.proxyBytes ?? 0, of: row.bytes))
                Divider()
                metric(page == .services ? "使用来源" : "访问来源", snapshot.apps.identifiedCount.formatted())
            }
            Divider()
            if page == .services { metric("实际出口", snapshot.paths.formatted()) }
            else { metric("新建连接", row.connections.formatted()) }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(analysisText(title)).foregroundStyle(.secondary)
            Text(value).font(.title.bold()).monospacedDigit()
        }.lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var fields: [TrafficDimension] {
        switch page {
        case .services: [.site, .app, .path, .rule, .result]
        case .websites: state.query.field == .site ? [.app, .subdomain, .path, .rule, .result] : [.app, .path, .rule, .result]
        default: [.target, .service, .path, .rule, .result]
        }
    }

    private var tabs: some View {
        WaylineSegments(title: analysisText(page.rawValue), values: fields, selection: Binding(get: { field }, set: {
            state.query.detail = $0
            state.query.limit = 100
            state.detailPosition = nil
        })) { item in
            switch item {
            case .site: analysisText("关联域名")
            case .app: analysisText(page == .services ? "使用来源" : "访问来源")
            case .result: analysisText("异常")
            default: item.title
            }
        }
    }

    private var exceptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(snapshot.range.analysisLabel).foregroundStyle(.secondary)
            LabeledContent(analysisText("已记录失败"), value: snapshot.failures.formatted())
            LabeledContent(analysisText("主动拒绝"), value: (snapshot.results.first { $0.key == Connection.Result.reject.rawValue }?.connections ?? 0).formatted())
        }
    }

    @ViewBuilder private func table(_ process: Connection.Process) -> some View {
        let narrow = width < 1010
        if (field == .target && snapshot.targets.identifiedCount == 0) || (field == .site && snapshot.details.isEmpty) {
            if session.traffic.usage?.preferences.websites == true {
                Text(analysisText("此范围暂无记录")).foregroundStyle(.secondary)
            } else {
                Button(analysisText("网站明细仅在开启后记录")) { session.navigation.show(.websiteHistory) }.buttonStyle(.link)
            }
        } else {
            if field == .subdomain && snapshot.details.isEmpty { Text(analysisText("此范围暂无记录")).foregroundStyle(.secondary) }
            columns(field.title, analysisText("总流量"), analysisText("新建连接"), analysisText("代理占比"), analysisText("最近访问"), narrow)
                .font(.callout).foregroundStyle(.secondary)
            LazyVStack(spacing: 0) {
                ForEach(snapshot.details.prefix(state.query.limit), id: \.key) { item in
                    Divider()
                    let name = labels.name(field, item.key)
                    let share = trafficShare(item.proxyBytes ?? 0, of: item.bytes)
                    let date = item.last.formatted(date: .numeric, time: .shortened)
                    Button {
                        if field == .rule, let id = UUID(uuidString: String(item.key.suffix(36))), model.personal.value.rules.rule(id: id) != nil {
                            model.ruleJump = id
                            navigate(.rules)
                        } else if field == .rule || (field == .target && item.key.isEmpty) {
                            state.query.filter(field, item.key)
                        } else if field == .path && [":直连", ":拒绝", ":未知"].contains(item.key) {
                            state.query.filter(.result, String(item.key.dropFirst()))
                        } else {
                            state.open(field, key: item.key, from: selectedKey)
                        }
                    } label: {
                        HStack {
                            if field == .target || field == .app || field == .site || field == .service || field == .path {
                                labels.rowIcon(field, item.key, size: 20)
                            }
                            columns(name, trafficSize(item.bytes), item.connections.formatted(), share, date, narrow)
                        }.padding(.vertical, 7).contentShape(Rectangle())
                    }.buttonStyle(.plain).help([name, share, date].joined(separator: " · "))
                    .contextMenu {
                        if field == .target && !item.key.isEmpty { actions(process, target: item.key) }
                        Button(analysisText("筛选")) { state.query.filter(field, item.key) }
                    }
                }
                if snapshot.details.count > state.query.limit {
                    Button(analysisText("显示更多")) { state.query.limit += 100 }
                }
            }.scrollTargetLayout()
            if field == .site { Text(analysisText("仅统计可确认归属的域名流量。")).foregroundStyle(.secondary).font(.callout) }
        }
    }

    private func columns(_ name: String, _ bytes: String, _ count: String, _ share: String, _ date: String, _ narrow: Bool) -> some View {
        HStack {
            Text(name).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            Text(bytes).frame(width: 88, alignment: .trailing)
            Text(count).frame(width: 82, alignment: .trailing)
            Text(share).frame(width: 84, alignment: .trailing)
            if !narrow { Text(date).frame(width: 146, alignment: .trailing) }
        }.lineLimit(1).minimumScaleFactor(0.78).monospacedDigit()
    }

    private var canEdit: Bool { model.personal.document != nil && !model.personal.busy && model.personal.failure == nil }

    private func canIdentify(_ process: Connection.Process) -> Bool {
        if let bundle = process.bundle { return RuleApplications.available(bundle, id: process.bundleID) }
        return process.path != nil
    }

    private func currentConnections(_ key: String, target: String?) -> some View {
        Button(analysisText("查看当前连接")) {
            let label = labels.name(.app, key) + (target.map { " · " + $0 } ?? "")
            state.connections = .init(sources: [key], target: target, label: label)
            navigate(.connections)
        }
    }

    @ViewBuilder private func actions(_ process: Connection.Process, target: String?) -> some View {
        if let key = selectedKey, !key.isEmpty { currentConnections(key, target: target) }
        if canIdentify(process) {
            ConnectionRuleMenu { open($0, process, target) }.disabled(!canEdit)
        }
        if let target {
            Button(analysisText("拦截目标（所有来源）…")) { open(.block, process, target) }.disabled(!canEdit)
        }
    }

    private func open(_ action: ConnectionRuleAction, _ process: Connection.Process, _ target: String?) {
        let ip = target.flatMap { ServerRegion.isIP($0) ? $0 : nil }
        // Only seed evidenced fields. A historical aggregate has no live connection or known port.
        var seed = Connection(session: snapshot.range.start, started: snapshot.range.start, process: process,
                              host: ip == nil ? target : nil, ip: ip, port: 0, transport: "", inbound: "", capture: "",
                              domainSource: nil, origin: .unknown, rule: "", exit: .unknown, revision: model.personal.value.ruleSet.revision, profile: "")
        seed.ended = snapshot.range.end
        let request = ConnectionRuleRequest(action, item: seed, library: model.personal.value)
        guard action == .block || request.application != nil else { return }
        editor = request
    }
}
