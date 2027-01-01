import SwiftUI
import WaylineDomain

struct ServiceEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    @ViewState var draft: ServiceTarget
    @ViewState private var advanced = false
    @ViewState private var expected = ""
    @ViewState private var error: String?
    @ViewState private var testing = false
    @ViewState private var result: ServiceResult?
    @ViewState private var request: Task<Void, Never>?

    private var adding: Bool { !model.targets.contains { $0.id == draft.id } }
    private var item: ServiceTarget {
        var target = draft
        target.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        target.address = draft.address.trimmingCharacters(in: .whitespacesAndNewlines)
        target.expected = expected.isEmpty ? nil : Int(expected) ?? -1
        return target
    }

    private var outlets: [(String, String)] {
        var values = [("", String(localized: "跟随当前分流")), ("builtin:DIRECT", String(localized: "直连"))]
        let entries = model.local?.outlets ?? [:]
        if !draft.outlet.isEmpty && draft.outlet != "builtin:DIRECT" && entries[draft.outlet] == nil {
            values.append((draft.outlet, String(localized: "出口未加载", table: "Overview")))
        }
        return values + entries.sorted { $0.value < $1.value }.map { key, name in
            (key, (key.hasPrefix("group:") ? String(localized: "策略组 · ", table: "Overview") : "") + name)
        }
    }

    var body: some View {
        FrostDialog(size: .standard, title: adding ? String(localized: "添加检测服务", table: "Overview") : String(localized: "编辑检测服务", table: "Overview"),
                    subtitle: String(localized: "检测 HTTP 响应，不使用浏览器的登录信息。", table: "Overview"), symbol: "network", icon: AnyView(RoutingGlyph.network.image),
                    leadingAction: AnyView(
                        Button("测试", action: test)
                            .buttonStyle(.waylineSecondary).controlSize(.regular)
                            .waylineLoading(testing).disabled(!model.canCheck)
                    ), error: error, enabled: !testing, shortcut: .submitAndSave, cancel: { dismiss() },
                    primary: adding ? String(localized: "添加") : String(localized: "保存"), submit: save) {
            HStack {
                ServiceIcon(item: draft)
                WaylinePickerMenu(style: .standard, fillsWidth: true) {
                    ForEach(ServiceTarget.presets) { preset in
                        Button(preset.name) {
                            draft.name = preset.name
                            draft.address = preset.address
                            draft.icon = nil
                        }
                    }
                } label: {
                    Text("选择常用服务", tableName: "Overview")
                }
                ServiceIconPicker(target: $draft)
            }
            Grid(alignment: .leading, horizontalSpacing: theme.metrics.medium, verticalSpacing: 16) {
                GridRow {
                    Text("服务名称").font(theme.fonts.formLabel)
                    WaylineTextField(title: String(localized: "服务名称"), text: $draft.name,
                                     prompt: String(localized: "例如，公司 GitLab", table: "Overview"), autofocus: true)
                }
                GridRow {
                    Text("检测地址", tableName: "Overview").font(theme.fonts.formLabel)
                    WaylineTextField(title: String(localized: "检测地址", table: "Overview"), text: $draft.address,
                                     prompt: "https://example.org/")
                }
                GridRow {
                    Text("检测路径", tableName: "Overview").font(theme.fonts.formLabel)
                    OutletPicker(title: String(localized: "检测路径", table: "Overview"), selection: $draft.outlet,
                                 choices: outlets, local: model.local).menu
                }
                GridRow {
                    Text("超时时间").font(theme.fonts.formLabel)
                    WaylineNumberField(title: String(localized: "超时时间"), text: $draft.timeout.waylineDigits,
                                       bounds: 1...30, unit: String(localized: "秒"))
                }
            }
            DisclosureGroup(String(localized: "高级选项", table: "Overview"), isExpanded: $advanced) {
                VStack(alignment: .leading, spacing: theme.metrics.formRowGap) {
                    WaylineFormField(title: String(localized: "请求方式", table: "Overview"), inline: true) {
                        WaylineSegments(title: String(localized: "请求方式", table: "Overview"), values: ["GET", "HEAD"], selection: $draft.method) { $0 }
                    }
                    Toggle(String(localized: "跟随重定向（最多 5 次）", table: "Overview"), isOn: $draft.follow).waylineCheckbox()
                    DialogField(title: String(localized: "期望 HTTP 状态码", table: "Overview"), text: $expected, prompt: String(localized: "留空仅检测连通性", table: "Overview"))
                }
            }.disclosureGroupStyle(WaylineDisclosureStyle())
            Text("启动后可选择已加载的出口。网址保存在本地，请勿填写密码或令牌。", tableName: "Overview")
                .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            if let result {
                HStack {
                    WaylineStatusBadge(.init(result.accessTitle, result.state.accessTone), style: .text)
                    ServiceResponseTime(result: result)
                }
            }
            if let status = result?.httpStatus {
                WaylineInfoRow(String(localized: "HTTP 状态", table: "Overview"), value: status)
            } else if let result {
                ServiceFailureDetails(result: result)
            }
            if let result { ServiceAdvice(result: result, expected: item.expected) }
        }
        .onAppear { expected = draft.expected.map(String.init) ?? "" }
        .onChange(of: item) { reset() }
        .onChange(of: model.local?.status?.revision) { reset() }
        .onDisappear { request?.cancel() }
    }

    private func reset() {
        request?.cancel()
        testing = false
        result = nil
        error = nil
    }

    private func validate() -> Bool {
        guard (1...30).contains(draft.timeout) else { error = String(localized: "超时时间应为 1–30 秒。", table: "Overview"); return false }
        guard item.valid else {
            error = String(localized: "请填写名称和不含凭据或片段的 HTTP(S) 网址，期望状态码为 200 至 599。", table: "Overview")
            return false
        }
        return true
    }

    private func test() {
        guard validate() else { return }
        reset()
        guard let local = model.local, let revision = local.status?.revision else {
            error = String(localized: "模拟环境不发起网络请求。", table: "Overview")
            return
        }
        let target = item
        testing = true
        request = Task {
            let report = try? await local.engine.checkService(target, revision: revision)
            guard !Task.isCancelled else { return }
            testing = false
            result = report ?? ServiceResult(.failed)
        }
    }

    private func save() {
        guard validate() else { return }
        var list = model.targets
        if let index = list.firstIndex(where: { $0.id == item.id }) { list[index] = item }
        else { list.append(item) }
        if model.saveTargets(list) { dismiss() }
        else { error = String(localized: "保存失败，请检查设置文件。", table: "Overview") }
    }
}
