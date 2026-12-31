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
let dnsScopes = ["system":String(localized: "整个系统", table: "DNS"), "core":String(localized: "仅代理内核", table: "DNS")]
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
            PointMark(x: .value(String(localized: "序号"), i), y: .value(String(localized: "数值"), value)).foregroundStyle(theme.colors.accent).symbolSize(22)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartXScale(range: .plotDimension(padding: 5))
        .chartYScale(range: .plotDimension(padding: 5))
        .frame(height: 76)
    }
}

struct DNSPage: View {
    @Environment(\.waylineNotify) var notify
    @Environment(\.wayline) var theme
    let model: DNSModel
    let compact: Bool
    @ViewState var tab = "概览"
    @ViewState var panel: DNSPanel?
    @ViewState var query = ""
    @ViewState var filter = ""
    @ViewState var querySource = ""
    @ViewState var selected = ""
    @ViewState var match = ""
    @ViewState var previewExpanded = false
    @FocusState var matchFocused: Bool
    @GestureState var ruleDrag: (source: Int, target: Int)?
    @ViewState var extra = false
    @ViewState var removal: String?
    @ViewState private var measurement: Task<Void, Never>?
    var testing: Bool { measurement != nil }
    @ViewState var samples: [String:[Int]] = [:]
    @ViewState var paused: [DNSRecord]?
    @ViewState var requestedQuery: UUID?
    @ViewState var showsQueryDetails = true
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
        default: model.personalOutletIssue(id) ?? model.catalogOutletName(id) ?? model.outlets[id] ?? String(localized: "出口不可用")
        }
    }

    @ViewBuilder var dnsNotices: some View {
        if model.preview { WaylineNotice(String(localized: "模拟模式 · 未接管网络，配置仅在本次预览中有效。", table: "DNS"), kind: .info) }
        if model.readOnly {
            WaylineNotice(model.restriction, kind: model.protection == .uncertain ? .error : .info)
        } else if model.tunMode, let hint = model.resumeHint {
            WaylineNotice(hint, kind: .info)
        } else if !model.tunMode, let error = model.protectionError {
            WaylineNotice(error, kind: .error) {
                if model.recoveryRequested && !model.switchedOn && !model.busy {
                    Button(String(localized: "取消自动恢复", table: "DNS"), action: model.cancelRecovery)
                        .buttonStyle(.waylineSecondary)
                }
            }
        }
        if model.operationFailed {
            WaylineNotice(model.operationFailureMessage, kind: .error).dismissible { model.operationFailed = false }
        }
        if let notice = model.notice, !model.readOnly {
            WaylineNotice(notice.message, kind: .error).dismissible {
                if model.notice == notice { model.notice = nil }
            }
        }
    }

    var body: some View {
        // Keep the toolbar mounted when switching between different tab views on macOS 15.
        VStack(spacing: 0) {
            if tab == "分域规则" && !model.unreadable {
                rules
            } else if tab == "Hosts" && !model.unreadable {
                hosts
            } else if tab == "查询记录" && !model.unreadable {
                queries
            } else {
                GeometryReader { proxy in
                    WaylineScrollView {
                        VStack(alignment: .leading, spacing: m.cardGap) {
                            if model.unreadable {
                                WaylineErrorState(String(localized: "无法读取 DNS 配置", table: "DNS"), detail: String(localized: "请检查 DNS/settings.json，原文件已保留。", table: "DNS")) {
                                    Button("重新读取") { model.readSettings(); model.refresh() }
                                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                                }
                            } else {
                                dnsNotices
                                switch tab {
                                case "服务器": servers
                                default: overview(width: proxy.size.width - 2 * m.large)
                                }
                            }
                        }.padding(m.large)
                    }
                }
            }
        }
        .font(f.body).foregroundStyle(c.ink)
        .toolbar {
            WaylinePageHeader(page: .dns, compact: compact) {
                WaylineSegments(title: String(localized: "DNS 管理", table: "DNS"), values: ["概览","服务器","分域规则","Hosts","查询记录"],
                                selection: $tab, label: { NSLocalizedString($0, comment: "") }) {
                    Text(LocalizedStringKey($0)).lineLimit(1).minimumScaleFactor(0.85)
                }
                    .frame(width: compact ? 355 : 440).disabled(model.unreadable)
            }
            ToolbarItem(placement: .primaryAction) {
                Button(String(localized: "DNS 诊断", table: "DNS"), systemImage: "waveform.path.ecg") { diagnose("") }.disabled(model.unreadable || model.readOnly)
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
            }
            .waylineIndependentToolbarItem()
            ToolbarItem(placement: .primaryAction) {
                Button("高级设置", systemImage: "gearshape") { panel = .advanced("保护与解析") }.disabled(model.unreadable)
                    .help(String(localized: "DNS 高级设置", table: "DNS"))
            }
        }
        .onAppear { model.refresh() }
        .onChange(of: tab) { previous, value in
            selected = ""; filter = ""; querySource = ""; query = ""; paused = nil
            if previous != "概览" || value != "查询记录" { extra = false }
            if value != "查询记录" { requestedQuery = nil }
            if value == "Hosts" { model.reloadHosts() }
        }
        .onChange(of: model.readOnly) { _, locked in
            if locked { removal = nil } else { model.refresh() }
        }
        .onChange(of: model.hasStatistics) { _, available in
            if !available { paused = nil; querySource = "" }
        }
        .onChange(of: model.probeContext) { _, _ in
            measurement?.cancel()
            measurement = nil
            samples = [:]
        }
        .onChange(of: model.notice == .outletUnavailable && model.local?.applying != true, initial: true) { _, recovered in
            if recovered { model.notice = nil }
        }
        .onDisappear {
            measurement?.cancel()
            measurement = nil
            model.clearMeasurementNotice()
            paused = nil
        }
        .onChange(of: model.recordsRevision) { _, _ in paused = nil; requestedQuery = nil; querySource = "" }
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

    static func protectionStatus(_ state: DNSModel.Protection) -> WaylineStatus {
        switch state {
        case .off: .init(String(localized: "未开启"), .neutral)
        case .enabled: .init(String(localized: "已开启"), .success)
        case .waiting: .init(String(localized: "等待代理启动", table: "DNS"), .info)
        case .starting, .startingTUN: .init(String(localized: "正在启动…", table: "DNS"), .progress)
        case .stopping, .stoppingTUN: .init(String(localized: "正在停止…", table: "DNS"), .progress)
        case .managedByTUN: .init(String(localized: "由 TUN 管理", table: "DNS"), .success)
        case .waitingForNetwork, .waitingForTUN: .init(String(localized: "等待网络连接", table: "Runtime"), .warning)
        case .restoring, .restoringTUN: .init(String(localized: "正在恢复…", table: "DNS"), .progress)
        case .uncertain: .init(String(localized: "恢复尚未确认", table: "DNS"), .warning)
        }
    }

    var protectedSuffixCount: Int {
        Set(model.network.protected + settings.learned + settings.protected.dnsWords).count
    }

    func latency(_ server: DNSServer) -> some View {
        let status = Self.latencyStatus(enabled: server.enabled, value: samples[server.id]?.last)
        return WaylineStatusBadge(status, style: .text)
    }

    static func latencyStatus(enabled: Bool, value: Int?) -> WaylineStatus {
        guard enabled else { return .init(String(localized: "已停用"), .neutral) }
        guard let value else { return .init(String(localized: "未测速"), .neutral) }
        return value < 0 ? .init(String(localized: "测速失败", table: "DNS"), .error) : .init("\(value) ms", .success)
    }

    func test(_ servers: [DNSServer]) {
        guard !testing, !servers.isEmpty else { return }
        let context = model.probeContext
        let concurrency = model.speedTest.concurrency
        measurement = Task {
            defer { if !Task.isCancelled { measurement = nil } }
            do {
                try await DNSMeasurement.runServers(servers, concurrency: concurrency) { batch in
                    guard context == model.probeContext else { throw CancellationError() }
                    return try await model.probe("example.com", servers: batch, testingServers: true)
                } receive: { server, row in
                    guard context == model.probeContext else { return }
                    let sample = row.status == "NOERROR" && !row.address.isEmpty ? row.ms : -1
                    samples[server.id] = Array(((samples[server.id] ?? []) + [sample]).suffix(10))
                }
                guard context == model.probeContext else { return }
                model.clearMeasurementNotice()
            } catch is DNSOutletUnavailable {
                guard !Task.isCancelled, context == model.probeContext, model.local?.applying == true else { return }
                model.notice = .outletUnavailable
            } catch {
                guard !Task.isCancelled, context == model.probeContext else { return }
                notify((error as? DNSIssue)?.localizedDescription ??
                    String(localized: "无法完成 DNS 测速，请检查服务器和查询出口。", table: "DNS"), .error)
            }
        }
    }
}
