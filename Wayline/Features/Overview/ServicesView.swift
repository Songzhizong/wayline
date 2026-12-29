import SwiftUI
import WaylineDomain

struct ServicesView: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    @ViewState private var selection: SelectionRequest?
    @ViewState private var editing: ServiceTarget?
    @ViewState private var removing: ServiceTarget?
    @ViewState private var dragged: UUID?
    private var checks: ServiceChecks { model.checks }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            WaylineCardHeader(String(localized: "服务可用性", table: "Overview"), size: .compact) {
                Button(selectionText("服务选线")) { selection = .init() }
                    .buttonStyle(.waylineGhost).controlSize(.small)
                Button("全部检测") { checks.run(model, targets: model.targets) }
                    .buttonStyle(.waylineGhost).controlSize(.small)
                    .disabled(!model.canCheck || !checks.pending.isEmpty || model.targets.isEmpty)
                Button(String(localized: "添加检测服务", table: "Overview"), systemImage: "plus") { editing = ServiceTarget() }
                    .buttonStyle(.waylineIcon).controlSize(.small).help(String(localized: "添加检测服务", table: "Overview"))
                options
            }
            if model.targets.isEmpty {
                Button(String(localized: "添加网站以检测服务可用性", table: "Overview"), systemImage: "plus.circle") { editing = ServiceTarget() }
                    .buttonStyle(.waylineGhost).controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    summary.foregroundStyle(theme.colors.muted).lineLimit(1)
                    Spacer(minLength: 0)
                    if model.canCheck && checks.pending.isEmpty {
                        let results = model.targets.compactMap { checks.stale.contains($0.id) ? nil : checks.results[$0.id] }
                        let count = results.filter { $0.state == .normal }.count
                        if count > 0 { WaylineStatusBadge(.init(String(localized: "\(count) 项正常", table: "Overview"), .success), size: .compact).fixedSize() }
                        let issues = results.filter(\.isServiceIssue).count
                        if issues > 0 { WaylineStatusBadge(.init(String(localized: "\(issues) 项异常", table: "Overview"), .warning), size: .compact).fixedSize() }
                    }
                }.font(theme.fonts.caption).frame(height: 23)
                WaylineScrollView(parentInset: theme.metrics.cardInset) {
                    LazyVStack(spacing: 0) {
                        ForEach(model.targets) { target in
                            ServiceTile(model: model, target: target) { selection = .init(target: target) }
                                .waylineListRow(.compact, separator: target.id != model.targets.last?.id, radius: theme.metrics.iconRadius)
                                .contextMenu { actions(target) }
                                .onDrag {
                                    dragged = target.id
                                    return NSItemProvider(object: target.id.uuidString as NSString)
                                }
                                .dropDestination(for: String.self) { ids, _ in
                                    defer { dragged = nil }
                                    guard let dragged, ids == [dragged.uuidString],
                                          let to = model.targets.firstIndex(of: target) else { return false }
                                    move(dragged, to: to)
                                    return true
                                }
                        }
                    }
                }
                .scrollIndicators(.never)
            }
        }
        .sheet(item: $selection) { ServiceSelectionView(model: model, request: $0) }
        .sheet(item: $editing) { item in ServiceEditor(model: model, draft: item) }
        .alert(String(localized: "移除检测服务？", table: "Overview"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { item in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { model.saveTargets(model.targets.filter { $0.id != item.id }) }.keyboardShortcut(nil)
        } message: { Text($0.name) }
    }

    @ViewBuilder private var summary: some View {
        if !model.running { Text("启动本地代理后可检测", tableName: "Overview") }
        else if !model.canCheck { Text("等待内核就绪", tableName: "Overview") }
        else if !checks.pending.isEmpty { Text("检测中 · 剩余 \(checks.pending.count)", tableName: "Overview") }
        else if let date = checks.results.values.map(\.date).max() {
            Text("最近检测 \(date, style: .time)")
        }
    }

    private var options: some View {
        let settings = model.settings
        return Menu {
            let failures = checks.lastFailures(in: model.targets)
            let untested = model.targets.filter {
                let state = checks.results[$0.id]?.state
                return state == nil || state == .localResource
            }
            Button(String(localized: "重测上次异常服务", table: "Overview")) {
                checks.run(model, targets: failures)
            }.disabled(!model.canCheck || !checks.pending.isEmpty || failures.isEmpty)
            Button(String(localized: "检测未测服务", table: "Overview")) {
                checks.run(model, targets: untested)
            }.disabled(!model.canCheck || !checks.pending.isEmpty || untested.isEmpty)
            Button("取消检测") { checks.cancelBatch() }.disabled(checks.pending.isEmpty)
            Divider()
            Toggle(String(localized: "切换配置或出口后检测", table: "Overview"), isOn: Binding(
                get: { settings.settings.checkOnRouteChange == true },
                set: { flag in settings.update { $0.checkOnRouteChange = flag } }))
            Picker(String(localized: "定时检测", table: "Overview"), selection: Binding(
                get: { settings.settings.serviceInterval ?? 0 },
                set: { seconds in settings.update { $0.serviceInterval = seconds } })) {
                Text("关闭").tag(0)
                ForEach([1, 5, 15], id: \.self) { Text("每 \($0) 分钟", tableName: "Overview").tag($0 * 60) }
            }
            Divider()
            ForEach(model.targets) { target in Menu(target.name) { actions(target) } }
        } label: { Image(systemName: "ellipsis") }
        .menuStyle(.button).buttonStyle(.waylineIcon).controlSize(.small).menuIndicator(.hidden)
        .accessibilityLabel(String(localized: "管理服务与自动检测", table: "Overview")).help(String(localized: "管理服务与自动检测", table: "Overview"))
    }

    @ViewBuilder private func actions(_ target: ServiceTarget) -> some View {
        Button(selectionText("为此服务选线")) { selection = .init(target: target) }
        Button("检测") { checks.run(model, targets: [target]) }.disabled(!model.canCheck || !checks.pending.isEmpty)
        Button("编辑…") { editing = target }
        Button(String(localized: "复制检测服务…", table: "Overview")) {
            var draft = target
            draft.id = UUID()
            draft.name = String(localized: "\(target.name) 副本")
            if draft.name.count > 64 {
                let base = String(target.name.dropLast(draft.name.count - 64))
                draft.name = String(localized: "\(base) 副本")
            }
            editing = draft
        }
        if let index = model.targets.firstIndex(of: target) {
            Button("前移") { move(target.id, to: index - 1) }.disabled(index == 0)
            Button("后移") { move(target.id, to: index + 1) }.disabled(index == model.targets.count - 1)
        }
        Button("移除…", role: .destructive) { removing = target }
    }

    private func move(_ id: UUID, to index: Int) {
        var items = model.targets
        guard let source = items.firstIndex(where: { $0.id == id }), items.indices.contains(index) else { return }
        let item = items.remove(at: source)
        items.insert(item, at: index)
        model.saveTargets(items)
    }
}

private struct ServiceTile: View {
    @Environment(\.wayline) private var theme
    @ViewState private var detail = false
    let model: OverviewModel
    let target: ServiceTarget
    let compare: () -> Void
    private var pending: Bool { model.checks.pending.contains(target.id) }
    private var result: ServiceResult? {
        guard model.canCheck, !model.checks.stale.contains(target.id), !pending else { return nil }
        return model.checks.results[target.id]
    }

    private var help: String {
        if let result, let stage = result.failureStageTitle {
            return [target.name, result.accessTitle, stage].joined(separator: " · ")
        }
        return target.name + " · " + (result == nil ? String(localized: "检测服务", table: "Overview") : String(localized: "查看结果", table: "Overview"))
    }

    var body: some View {
        HStack(spacing: 6) {
            details
            if result?.isServiceIssue == true {
                Button(selectionText("选线"), action: compare)
                    .buttonStyle(.waylinePrimary).controlSize(.small)
                    .fixedSize().help(selectionText("为此服务选线"))
            }
        }
    }

    private var details: some View {
        Button {
            if result == nil && model.canCheck && model.checks.pending.isEmpty {
                model.checks.run(model, targets: [target])
            } else { detail = true }
        } label: {
            HStack(spacing: 7) {
                ServiceIcon(item: target, size: 18)
                Text(target.name).fontWeight(.medium).frame(maxWidth: 104, alignment: .leading).help(target.name)
                Group {
                    if let result { result.exitLabel(fallback: String(localized: "出口未知", table: "Overview")) }
                    else if target.outlet.isEmpty { Text(selectionText("当前分流路径")) }
                    else { MemberLabel.loadedOutlet(target.outlet, name: model.pathName(target), local: model.local) }
                }
                    .foregroundStyle(theme.colors.muted).frame(maxWidth: .infinity, alignment: .leading)
                    .help(result?.exit ?? (result == nil ? model.pathName(target) : String(localized: "出口未知", table: "Overview")))
                if pending {
                    WaylineLoadingState(String(localized: "检测中"), style: .inline)
                } else if let result {
                    let title = result.state == .normal && (200...299).contains(result.code) ? "\(result.milliseconds) ms" : result.selectionStatus
                    WaylineStatusBadge(.init(title, result.state.accessTone), style: .inline,
                                       marker: result.state == .normal ? .dot : .icon("exclamationmark.circle"),
                                       size: .compact).fixedSize()
                } else {
                    let title = model.checks.results[target.id] == nil ? String(localized: "未检测") : String(localized: "待复测", table: "Overview")
                    WaylineStatusBadge(.init(title, .neutral), style: .text, size: .compact).fixedSize()
                }
            }.font(theme.fonts.compactBody).lineLimit(1).truncationMode(.middle)
            .frame(height: 32)
            .contentShape(Rectangle())
        }.buttonStyle(.waylineRow)
            .help(help)
        .popover(isPresented: $detail) {
            let inset: CGFloat = 20
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ServiceIcon(item: target)
                    Text(target.name).font(theme.fonts.cardTitle)
                        .lineLimit(2).truncationMode(.middle).help(target.name)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("重新检测") {
                        detail = false
                        model.checks.run(model, targets: [target])
                    }
                    .buttonStyle(.waylineSecondary).controlSize(.small).fixedSize()
                    .disabled(!model.canCheck || !model.checks.pending.isEmpty)
                }
                Button(selectionText("比较其他出口"), systemImage: "arrow.triangle.branch") {
                    detail = false
                    compare()
                }.buttonStyle(.waylineGhost)
                Text(target.address).textSelection(.enabled).foregroundStyle(theme.colors.muted).lineLimit(3)
                WaylineInfoRow(String(localized: "检测路径", table: "Overview")) {
                    MemberLabel.loadedOutlet(target.outlet, name: model.pathName(target), local: model.local)
                }
                if let result {
                    WaylineInfoRow(String(localized: "检测结果", table: "Overview")) {
                        WaylineStatusBadge(.init(result.selectionStatus, result.state.accessTone), style: .text)
                    }
                    if let status = result.httpStatus { WaylineInfoRow(String(localized: "HTTP 状态", table: "Overview"), value: status) }
                    if result.responseSpeed != nil {
                        WaylineInfoRow(String(localized: "响应时间")) { ServiceResponseTime(result: result) }
                    } else {
                        ServiceFailureDetails(result: result)
                    }
                    if !result.samples.isEmpty { ServiceTimings(samples: result.samples, parentInset: inset) }
                    if let rule = result.rule { WaylineInfoRow(String(localized: "命中规则"), value: rule) }
                    WaylineInfoRow(String(localized: "实际出口", table: "Overview")) { result.exitLabel(fallback: String(localized: "未知")) }
                    WaylineInfoRow(String(localized: "检测时间", table: "Overview")) { Text(result.date, style: .time) }
                }
            }.padding(inset).frame(width: 350)
        }
    }
}

struct ServiceFailureDetails: View {
    let result: ServiceResult

    var body: some View {
        if let stage = result.failureStageTitle {
            WaylineInfoRow(String(localized: "失败阶段", table: "Overview"), value: stage)
        }
        if result.milliseconds > 0 {
            WaylineInfoRow(String(localized: "失败前耗时", table: "Overview"), value: "\(result.milliseconds) ms")
        }
    }
}

private struct ServiceTimings: View {
    @Environment(\.wayline) private var theme
    let samples: [ServiceSample]
    let parentInset: CGFloat

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            WaylineScrollView(parentInset: parentInset) { rows }
                .defaultScrollAnchor(samples.last?.failedPhase == nil ? .top : .bottom, for: .initialOffset)
        }
        .frame(maxHeight: 172)
        .font(theme.fonts.caption)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(samples.indices, id: \.self) { index in
                let sample = samples[index]
                if index > 0 { Divider() }
                Text(title(sample)).fontWeight(.semibold)
                ForEach(sample.steps.indices, id: \.self) { stepIndex in
                    let step = sample.steps[stepIndex]
                    let failed = step.phase == sample.failedPhase
                    WaylineInfoRow(step.phase.title) {
                        if failed {
                            Text("此处失败", tableName: "Overview").foregroundStyle(theme.colors.error)
                        }
                        Text(verbatim: "\(step.ms) ms").monospacedDigit()
                    }
                }
            }
        }
    }

    private func title(_ sample: ServiceSample) -> String {
        if sample.retry { return String(localized: "内核重试", table: "Overview") }
        if sample.hop > 0 { return String(localized: "第 \(sample.hop) 次重定向", table: "Overview") }
        return String(localized: "首次请求", table: "Overview")
    }
}

extension ServiceSample.Phase {
    var title: String {
        switch self {
        case .prepare: String(localized: "分流与解析", table: "Overview")
        case .tcp: String(localized: "TCP 建连", table: "Overview")
        case .tunnel: String(localized: "TCP 后的连接准备", table: "Overview")
        case .connect: String(localized: "建立连接", table: "Overview")
        case .tlsReply: String(localized: "等待 TLS 首包", table: "Overview")
        case .tls: String(localized: "完成 TLS 握手", table: "Overview")
        case .tunnelTLS: String(localized: "代理握手与 TLS 首包", table: "Overview")
        case .send: String(localized: "发送请求", table: "Overview")
        case .headers: String(localized: "等待响应头", table: "Overview")
        }
    }
}

extension ServiceResult.State {
    var accessTone: WaylineStatusTone {
        switch self {
        case .normal: .success
        case .reachable: .warning
        case .forbidden, .login: .warning
        default: .error
        }
    }
}

struct ServiceResponseTime: View {
    @Environment(\.wayline) private var theme
    let result: ServiceResult

    var body: some View {
        if let speed = result.responseSpeed {
            let color = switch speed {
            case .normal: theme.colors.success
            case .slow: theme.colors.warning
            case .verySlow: theme.colors.error
            }
            Text(verbatim: "\(speed.localizedTitle) · \(result.milliseconds) ms")
                .monospacedDigit().foregroundStyle(color)
                .accessibilityLabel(String(localized: "响应时间 \(result.milliseconds) 毫秒，\(speed.localizedTitle)", table: "Overview"))
        }
    }
}

struct ServiceIcon: View {
    let item: ServiceTarget
    var size: CGFloat = 32
    @Environment(\.wayline) private var theme
    static let brands = ["google", "github", "openai", "youtube", "claude", "gitlab"]
    private static let artwork = brands + ["cloudflare", "ali", "tencent"]
    private static let images = Dictionary(uniqueKeysWithValues: artwork.compactMap { name -> (String, NSImage)? in
        guard let url = Bundle.main.url(forResource: "Service-" + name, withExtension: "svg"),
              let icon = NSImage(contentsOf: url) else { return nil }
        return (name, icon)
    })

    static func brandImage(_ name: String?) -> (some View)? {
        let brand = name ?? ""
        return images[brand].map { icon in
            Image(nsImage: icon).resizable().scaledToFit()
                .background(["github", "openai"].contains(brand) ? Color.white : .clear, in: Circle())
        }
    }

    var body: some View {
        let preset = ServiceTarget.presets.prefix(Self.brands.count).firstIndex { $0.address == item.address }
        let brand = item.icon ?? preset.map { Self.brands[$0] } ?? ""
        Group {
            if let icon = Self.brandImage(brand) {
                icon
            } else {
                Image(systemName: ["server.rack", "network", "cloud", "building.2"].contains(brand) ? brand : "globe")
                    .resizable().scaledToFit().foregroundStyle(theme.colors.accent)
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

private extension ServiceResult {
    var failureStageTitle: String? {
        if state == .redirect { return String(localized: "重定向", table: "Overview") }
        return failedPhase?.title
    }

    @MainActor func exitLabel(fallback: String) -> MemberLabel {
        MemberLabel(exit ?? fallback, region: exitRegion, size: 15)
    }
}

extension OverviewModel {
    func pathName(_ item: ServiceTarget) -> String {
        switch item.outlet {
        case "": String(localized: "跟随当前分流")
        case "builtin:DIRECT": String(localized: "直连")
        default: local?.outlets[item.outlet] ?? String(localized: "出口未加载", table: "Overview")
        }
    }
}
