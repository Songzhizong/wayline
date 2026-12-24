import SwiftUI
import Charts
import WaylineDomain
import WaylineBridgeMihomo

enum DNSPanel: Identifiable {
    case advanced(String), policy, server(DNSServer), rule(DNSRule), host(DNSHost), diagnostics(String)
    var id: String { title }
    var title: String {
        switch self {
        case .advanced: String(localized: "DNS 高级设置", table: "DNS")
        case .policy: String(localized: "解析策略", table: "DNS")
        case .server: String(localized: "DNS 服务器")
        case .rule: String(localized: "分域规则")
        case .host: String(localized: "Hosts 映射", table: "DNS")
        case .diagnostics: String(localized: "DNS 诊断", table: "DNS")
        }
    }
}

let dnsStrategies = ["smart":String(localized: "智能分流", table: "DNS"), "secure":String(localized: "全部加密", table: "DNS"), "custom":String(localized: "自定义")]
let dnsScopes = ["system":String(localized: "整个系统", table: "DNS"), "core":String(localized: "仅 Wayline", table: "DNS"), "off":String(localized: "跟随系统")]
let dnsKinds = ["exact":String(localized: "完整域名"), "suffix":String(localized: "域名后缀"), "glob":String(localized: "通配符"), "set":String(localized: "规则集")]

struct DNSGraph: View {
    @Environment(\.wayline) private var theme
    let values: [Int]
    var body: some View {
        Chart(Array(values.enumerated()), id: \.offset) { i, value in
            AreaMark(x: .value(String(localized: "序号"), i), y: .value(String(localized: "数值"), value))
                .foregroundStyle(LinearGradient(colors: [theme.colors.accent.opacity(0.27),.clear], startPoint: .top, endPoint: .bottom))
            LineMark(x: .value(String(localized: "序号"), i), y: .value(String(localized: "数值"), value))
                .foregroundStyle(theme.colors.accent)
            if values.count < 12 { PointMark(x: .value(String(localized: "序号"), i), y: .value(String(localized: "数值"), value)).foregroundStyle(theme.colors.accent) }
        }
        .chartXAxis(.hidden).chartYAxis(.hidden).frame(height: 54)
        .overlay { if values.isEmpty { Text("暂无数据", tableName: "DNS").foregroundStyle(theme.colors.muted) } }
    }
}

struct DNSPage: View {
    @Environment(\.wayline) var theme
    let model: DNSModel
    let compact: Bool
    @ViewState var tab = "概览"
    @ViewState var panel: DNSPanel?
    @ViewState var query = ""
    @ViewState var filter = ""
    @ViewState var selected = ""
    @ViewState var match = ""
    @ViewState var extra = false
    @ViewState var removal: String?
    @ViewState private var measurement: Task<Void, Never>?
    var testing: Bool { measurement != nil }
    @ViewState var samples: [String:[Int]] = [:]
    @ViewState var paused: [DNSRecord]?
    @FocusState var focused: Bool
    var settings: DNSSettings { model.settings }
    var m: WaylineTheme.Metrics { theme.metrics }
    var c: WaylineTheme.Palette { theme.colors }
    var f: WaylineTheme.Typography { theme.fonts }
    func route(_ id: String) -> String {
        switch id {
        case "direct": String(localized: "直连")
        case "main": String(localized: "跟随主要出口")
        case "": String(localized: "跟随服务器")
        default: model.sourceNodeName(id) ?? model.outlets[id] ?? String(localized: "出口不可用")
        }
    }

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: m.cardGap) {
                if model.preview { WaylineNotice(String(localized: "模拟模式 · 未接管网络，配置仅在本次预览中有效。", table: "DNS"), kind: .info) }
                if model.unreadable {
                    WaylineErrorState(String(localized: "无法读取 DNS 配置", table: "DNS"), detail: String(localized: "请检查 DNS/settings.json，原文件已保留。", table: "DNS")) {
                        Button("重新读取") { model.readSettings(); model.refresh() }
                            .buttonStyle(.waylineSecondary).controlSize(.regular)
                    }
                } else {
                    if let notice = model.notice { WaylineNotice(notice, kind: .error) }
                    switch tab {
                    case "服务器": servers
                    case "分域规则": rules
                    case "Hosts": hosts
                    case "查询记录": queries
                    default: overview
                    }
                }
            }.padding(m.large)
        }
        .font(f.body).foregroundStyle(c.ink)
        .toolbar {
            WaylinePageHeader(title: "DNS", compact: compact) {
                WaylineSegments(title: String(localized: "DNS 管理", table: "DNS"), values: ["概览","服务器","分域规则","Hosts","查询记录"],
                                selection: $tab, label: { NSLocalizedString($0, comment: "") }) { Text(LocalizedStringKey($0)) }
                    .frame(width: compact ? 355 : 440).disabled(model.unreadable)
            }
            ToolbarItem(placement: .primaryAction) {
                Button(String(localized: "DNS 诊断", table: "DNS"), systemImage: "waveform.path.ecg") { diagnose("") }.disabled(model.unreadable)
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
            }
            .waylineIndependentToolbarItem()
            ToolbarItem(placement: .primaryAction) {
                Button("高级设置", systemImage: "gearshape") { panel = .advanced("保护与解析") }.disabled(model.unreadable)
                    .labelStyle(.iconOnly).buttonStyle(.waylineIcon).help(String(localized: "DNS 高级设置", table: "DNS"))
            }
        }
        .onAppear { model.refresh() }
        .onChange(of: tab) { _, value in
            selected = ""; filter = ""; query = ""; extra = false; paused = nil
            if value == "Hosts" { model.reloadHosts() }
        }
        .onChange(of: model.probeContext) { _, _ in
            measurement?.cancel()
            measurement = nil
            samples = [:]
        }
        .onDisappear { measurement?.cancel(); measurement = nil }
        .onChange(of: settings.record) { _, on in if !on { paused = nil } }
        .sheet(item: $panel) { item in
            if case .diagnostics(let name) = item {
                DNSDiagnostics(model: model, domain: name) { rule in panel = .rule(rule) }
            } else { DNSEditor(model: model, panel: item) }
        }
        .alert(String(localized: "删除这项 DNS 配置？", table: "DNS"), isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } })) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                guard let id = removal else { return }
                model.change { draft in
                    switch tab {
                    case "服务器": draft.servers.removeAll { $0.id == id }
                    case "分域规则": draft.rules.removeAll { $0.id == id }
                    default: draft.hosts.removeAll { $0.id == id }
                    }
                }
            }
        }
    }

    func diagnose(_ name: String) { model.reloadHosts(); panel = .diagnostics(name) }

    var overview: some View {
        let grid = compact ? AnyLayout(VStackLayout(spacing: m.cardGap)) : AnyLayout(HStackLayout(alignment: .top, spacing: m.cardGap))
        return Group {
            grid { protection; statistics }
            grid { policy; serverSummary }
            WaylineCard {
                heading(String(localized: "最近查询", table: "DNS"), String(localized: "查看全部")) { tab = "查询记录" }
                if model.records.isEmpty {
                    emptyQueries(size: .compact)
                } else {
                    ForEach(model.records.prefix(4)) { row in
                        Button {
                            tab = "查询记录"
                        } label: { logRow(row) }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    static func protectionStatus(busy: Bool, running: Bool) -> WaylineStatus {
        if busy { return .init(String(localized: "正在切换…", table: "DNS"), .progress) }
        return running ? .init(String(localized: "运行中"), .success) : .init(String(localized: "已关闭"), .neutral)
    }

    private var protection: some View {
        WaylineCard {
            WaylineCardHeader(String(localized: "DNS 保护", table: "DNS")) {
                WaylineStatusBadge(Self.protectionStatus(busy: model.busy, running: model.running),
                                   marker: .dot, size: .compact)
            } actions: {}
            HStack {
                VStack(alignment: .leading, spacing: m.small) {
                    Text(dnsScopes[settings.scope] ?? "").font(f.pageTitle)
                    Text([model.network.service, settings.scope == "core" && model.outlets.isEmpty ? String(localized: "等待代理启动", table: "DNS") : String(localized: "真实 IP", table: "DNS"),String(localized: "无需 TUN", table: "DNS")].filter { !$0.isEmpty }.joined(separator: "  ·  ")).foregroundStyle(c.muted)
                }
                Spacer()
                Button(action: model.toggle) {
                    Image(systemName: "power").font(f.pageTitle).foregroundStyle(.white)
                        .frame(width: 58, height: 58).background(model.running ? c.accent : c.muted, in: Circle())
                }.buttonStyle(.plain).disabled(model.preview || model.busy || settings.scope == "off")
                    .accessibilityLabel(model.running ? String(localized: "关闭 DNS 保护", table: "DNS") : String(localized: "开启 DNS 保护", table: "DNS"))
            }
            vpnBanner.padding(.top, m.small)
        }
    }

    var vpnBanner: some View {
        let count = Set(model.network.protected + settings.learned + settings.protected.dnsWords).count
        return Button { panel = .advanced("VPN 与局域网") } label: {
            HStack {
                Image(systemName: "checkmark.shield").foregroundStyle(c.success)
                Text(count > 0 ? String(localized: "内网域名保护 · \(count) 个后缀", table: "DNS") : String(localized: "VPN 分域 · 暂未识别内网后缀", table: "DNS"))
                Spacer()
                Image(systemName: "chevron.right")
            }.padding(m.small).background(c.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: m.fieldRadius))
        }.buttonStyle(.plain)
    }

    private var statistics: some View {
        WaylineCard {
            heading(String(localized: "查询统计", table: "DNS"),String(localized: "本次运行", table: "DNS")) { tab = "查询记录" }
            HStack {
                VStack(alignment: .leading) { Text("查询次数", tableName: "DNS"); Text("\(model.total)").font(f.dialogTitle) }
                Spacer()
                VStack(alignment: .leading) {
                    Text("缓存命中率", tableName: "DNS")
                    Text(model.total == 0 ? "—" : (Double(model.hits) / Double(model.total)).formatted(.percent.precision(.fractionLength(1)))).font(f.dialogTitle)
                }
                Spacer()
            }
            DNSGraph(values: model.trend).accessibilityLabel(String(localized: "最近两分钟查询量", table: "DNS"))
        }
    }

    private var policy: some View {
        WaylineCard {
            heading(String(localized: "解析策略", table: "DNS"), dnsStrategies[settings.strategy] ?? "") { panel = .policy }
            policyRow(String(localized: "默认 DNS", table: "DNS"), "square.3.layers.3d", settings.primary)
            policyRow(String(localized: "国内域名", table: "DNS"), "globe", settings.strategy == "smart" ? settings.domestic : settings.primary)
            if settings.strategy == "smart" && !settings.foreign.isEmpty {
                let linked = !settings.foreignWhenConnected || model.routes["main"] != nil
                policyRow(String(localized: "其他域名", table: "DNS"), "network", linked ? [settings.foreign] : settings.primary)
            }
            policyRow(String(localized: "节点 DNS", table: "DNS"), "point.3.connected.trianglepath.dotted", [settings.node])
            Button { tab = "分域规则" } label: {
                HStack { Label("分域规则", systemImage: "list.bullet"); Spacer(); Text("\(settings.rules.filter(\.enabled).count) 条已启用  ›", tableName: "DNS") }
            }.buttonStyle(.plain)
        }
    }
    private func policyRow(_ name: String, _ icon: String, _ ids: [String]) -> some View {
        HStack {
            Label(name, systemImage: icon)
            Spacer()
            Text(ids.compactMap { settings.server($0)?.name }.joined(separator: "、")).lineLimit(1)
        }
    }
    private var serverSummary: some View {
        WaylineCard {
            heading(String(localized: "DNS 服务器"), testing ? String(localized: "测速中…") : String(localized: "全部测速", table: "DNS")) { test(settings.servers.filter(\.enabled)) }
            ForEach(settings.servers.prefix(4)) { s in
                Button { tab = "服务器" } label: {
                    HStack {
                        Label(s.name,systemImage: "cloud").foregroundStyle(c.accent)
                        Spacer(); WaylineTag(s.transport, inline: true)
                        latency(s).frame(width: 88,alignment: .trailing)
                    }
                }.buttonStyle(.plain)
            }
        }
    }

    func heading(_ title: String, _ action: String, perform: @escaping () -> Void) -> some View {
        WaylineCardHeader(title) {
            Button(action, action: perform).buttonStyle(.waylineGhost).controlSize(.small)
        }
    }
    func latency(_ server: DNSServer) -> some View {
        let status = Self.latencyStatus(enabled: server.enabled, value: samples[server.id]?.last)
        return WaylineStatusBadge(status, style: .text)
    }

    static func latencyStatus(enabled: Bool, value: Int?) -> WaylineStatus {
        guard enabled else { return .init(String(localized: "已停用"), .neutral) }
        guard let value else { return .init(String(localized: "待测速", table: "DNS"), .neutral) }
        return value < 0 ? .init(String(localized: "失败"), .error) : .init("\(value) ms", .success)
    }

    func test(_ servers: [DNSServer]) {
        guard !testing, !servers.isEmpty else { return }
        let context = model.probeContext
        measurement = Task {
            defer { if !Task.isCancelled { measurement = nil } }
            do {
                for start in stride(from: 0, to: servers.count, by: 8) {
                    guard !Task.isCancelled, context == model.probeContext else { return }
                    let batch = Array(servers.dropFirst(start).prefix(8))
                    let rows = try await model.probe("example.com", servers: batch, testingServers: true)
                    try Task.checkCancellation()
                    for (server,row) in zip(batch,rows) {
                        let sample = row.status == "NOERROR" && !row.address.isEmpty ? row.ms : -1
                        samples[server.id] = Array(((samples[server.id] ?? []) + [sample]).suffix(10))
                    }
                }
            } catch {
                if !Task.isCancelled { model.notice = (error as? DNSIssue)?.localizedDescription ?? String(localized: "无法完成 DNS 测速，请检查服务器和查询出口。", table: "DNS") }
            }
        }
    }
}
