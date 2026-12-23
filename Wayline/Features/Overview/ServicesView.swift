import SwiftUI
import WaylineDomain

struct ServicesView: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    @ViewState private var editing: ServiceTarget?
    @ViewState private var removing: ServiceTarget?
    @ViewState private var dragged: UUID?
    private var checks: ServiceChecks { model.checks }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            WaylineCardHeader(String(localized: "服务可用性", table: "Overview"), size: .compact) {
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
                        if count < results.count { WaylineStatusBadge(.init(String(localized: "\(results.count - count) 项异常", table: "Overview"), .warning), size: .compact).fixedSize() }
                    }
                }.font(theme.fonts.caption).frame(height: 23)
                ServiceScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.targets) { target in
                            ServiceTile(model: model, target: target)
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
            }
        }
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
            if !checks.pending.isEmpty {
                Button("取消检测") { checks.cancelBatch() }
            }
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
        Button("检测") { checks.run(model, targets: [target]) }.disabled(!model.canCheck || !checks.pending.isEmpty)
        Button("编辑…") { editing = target }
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

private struct ServiceScrollMetrics: Equatable {
    var offset: CGFloat = 0
    var height: CGFloat = 0
    var viewport: CGFloat = 0
}

private struct ServiceScrollView<Content: View>: View {
    @Environment(\.wayline) private var theme
    @ViewBuilder let content: () -> Content
    @ViewState private var metrics = ServiceScrollMetrics()

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            content().padding(.trailing, 10)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onScrollGeometryChange(for: ServiceScrollMetrics.self) { scroll in
            ServiceScrollMetrics(offset: scroll.visibleRect.minY, height: scroll.contentSize.height,
                                 viewport: scroll.containerSize.height)
        } action: { _, metrics in self.metrics = metrics }
        .overlay(alignment: .topTrailing) {
            if metrics.viewport > 0, metrics.height > metrics.viewport + 1 {
                let thumb = min(metrics.viewport, max(24, metrics.viewport * metrics.viewport / metrics.height))
                let travel = metrics.viewport - thumb
                let offset = travel * metrics.offset / (metrics.height - metrics.viewport)
                Capsule()
                    .fill(theme.colors.muted.opacity(0.72))
                    .frame(width: 6, height: thumb)
                    .padding(.trailing, 2)
                    .offset(y: min(travel, max(0, offset)))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct ServiceTile: View {
    @Environment(\.wayline) private var theme
    @ViewState private var detail = false
    let model: OverviewModel
    let target: ServiceTarget
    private var pending: Bool { model.checks.pending.contains(target.id) }
    private var result: ServiceResult? {
        guard model.canCheck, !model.checks.stale.contains(target.id), !pending else { return nil }
        return model.checks.results[target.id]
    }

    var body: some View {
        Button {
            if result == nil && model.canCheck && model.checks.pending.isEmpty {
                model.checks.run(model, targets: [target])
            } else { detail = true }
        } label: {
            HStack(spacing: 7) {
                ServiceIcon(item: target, size: 18)
                Text(target.name).fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if let result { result.exitLabel(fallback: String(localized: "出口未知", table: "Overview")) }
                    else { MemberLabel.loadedOutlet(target.outlet, name: model.pathName(target), local: model.local) }
                }
                    .foregroundStyle(theme.colors.muted).frame(maxWidth: .infinity, alignment: .leading)
                if pending {
                    WaylineLoadingState(String(localized: "检测中"), style: .inline)
                } else if let result {
                    let title = result.state == .normal ? "\(result.milliseconds) ms" : result.accessTitle
                    WaylineStatusBadge(.init(title, result.state.accessTone), style: .inline, marker: .dot,
                                       size: .compact).fixedSize()
                } else {
                    let title = model.checks.results[target.id] == nil ? String(localized: "未检测") : String(localized: "待复测", table: "Overview")
                    WaylineStatusBadge(.init(title, .neutral), style: .text, size: .compact).fixedSize()
                }
            }.font(theme.fonts.compactBody).lineLimit(1).truncationMode(.middle)
            .frame(height: 32)
            .contentShape(Rectangle())
        }.buttonStyle(.waylineRow)
            .waylineListRow(.compact, radius: theme.metrics.iconRadius)
            .help(target.name + " · " + (result == nil ? String(localized: "检测服务", table: "Overview") : String(localized: "查看结果", table: "Overview")))
        .popover(isPresented: $detail) {
            VStack(alignment: .leading, spacing: 12) {
                HStack { ServiceIcon(item: target); Text(target.name).font(theme.fonts.cardTitle) }
                Text(target.address).textSelection(.enabled).foregroundStyle(theme.colors.muted).lineLimit(3)
                WaylineInfoRow(String(localized: "检测路径", table: "Overview")) {
                    MemberLabel.loadedOutlet(target.outlet, name: model.pathName(target), local: model.local)
                }
                if let result {
                    WaylineInfoRow(String(localized: "访问结果", table: "Overview")) {
                        WaylineStatusBadge(.init(result.accessTitle, result.state.accessTone), style: .text)
                    }
                    if result.code > 0 { WaylineInfoRow(String(localized: "HTTP 状态", table: "Overview"), value: String(result.code)) }
                    if result.responseSpeed != nil {
                        WaylineInfoRow(String(localized: "响应时间")) { ServiceResponseTime(result: result) }
                    } else if result.milliseconds > 0 {
                        WaylineInfoRow(String(localized: "失败前耗时", table: "Overview"), value: "\(result.milliseconds) ms")
                    }
                    if let rule = result.rule { WaylineInfoRow(String(localized: "命中规则"), value: rule) }
                    WaylineInfoRow(String(localized: "实际出口", table: "Overview")) { result.exitLabel(fallback: String(localized: "未知")) }
                    WaylineInfoRow(String(localized: "检测时间", table: "Overview")) { Text(result.date, style: .time) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    if result?.responseSpeed != nil {
                        Text("响应时间含重定向耗时。低于 1 秒为正常，1 秒至不足 3 秒为较慢，3 秒及以上为很慢。", tableName: "Overview")
                    }
                    Text("仅检测此网址的 HTTP 响应。请求成功不保证能登录或使用具体功能，也不验证应用专属规则。", tableName: "Overview")
                }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Button("重新检测") { detail = false; model.checks.run(model, targets: [target]) }
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
                    .disabled(!model.canCheck || !model.checks.pending.isEmpty)
            }.padding(20).frame(width: 330)
        }
    }
}

extension ServiceResult.State {
    var accessTone: WaylineStatusTone {
        switch self {
        case .normal: .success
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
    private static let images = Dictionary(uniqueKeysWithValues: brands.compactMap { name -> (String, NSImage)? in
        guard let url = Bundle.main.url(forResource: "Service-" + name, withExtension: "svg"),
              let icon = NSImage(contentsOf: url) else { return nil }
        return (name, icon)
    })

    var body: some View {
        let preset = ServiceTarget.defaults.firstIndex { $0.address == item.address }
        let brand = item.icon ?? preset.map { Self.brands[$0] } ?? ""
        Group {
            if let icon = Self.images[brand] {
                Image(nsImage: icon).resizable().scaledToFit()
                    .background(["github", "openai"].contains(brand) ? Color.white : .clear, in: Circle())
            } else {
                Image(systemName: ["server.rack", "network", "cloud", "building.2"].contains(brand) ? brand : "globe")
                    .resizable().scaledToFit().foregroundStyle(theme.colors.accent)
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

private extension ServiceResult {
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
