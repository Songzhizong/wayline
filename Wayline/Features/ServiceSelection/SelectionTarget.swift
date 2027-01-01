import SwiftUI
import WaylineApplication
import WaylineDomain

struct SelectionTarget: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let run: SelectionSession
    @ViewState private var draft: ServiceTarget
    @ViewState private var tab: Int
    @ViewState private var expected: String
    @ViewState private var advanced = false
    @ViewState private var query = ""
    @ViewState private var linked: String
    @FocusState private var focus: Bool

    init(run: SelectionSession, expanded: Bool = false) {
        _advanced = State(initialValue: expanded)
        self.run = run
        var target = run.target
        target.outlet = run.original
        _draft = State(initialValue: target)
        _expected = State(initialValue: target.expected.map(String.init) ?? "")
        _linked = State(initialValue: run.service ?? "")
        _tab = State(initialValue: run.model.targets.contains { $0.id == target.id } ? 0 :
            run.generalTarget?.id == target.id || ServiceTarget.presets.contains { $0.address == target.address } || target.address.isEmpty ? 1 : 2)
    }

    private var value: ServiceTarget {
        var item = draft
        if item.name.isEmpty { item.name = String((URL(string: item.address)?.host() ?? "").prefix(64)) }
        item.expected = expected.isEmpty ? nil : Int(expected) ?? -1
        return item
    }

    private var choices: [ServiceTarget] {
        let saved = run.model.targets
        var items = tab == 0 ? saved : ServiceTarget.presets.map { preset in
            saved.first { $0.address == preset.address } ?? preset
        }
        if tab == 1, let general = run.generalTarget { items.insert(general, at: 0) }
        let ids = Set((run.request.draft.map { [$0].resolvedRules } ?? []).flatMap { $0.serviceIDs ?? [] })
        let filtered = items.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.address.localizedCaseInsensitiveContains(query) }
        return filtered.sorted { a, b in
            ids.contains(ServiceSelection.service(for: a, in: run.services) ?? "") &&
            !ids.contains(ServiceSelection.service(for: b, in: run.services) ?? "")
        }
    }

    var body: some View {
        FrostDialog(size: .standard, title: selectionText("检测目标"), subtitle: "", symbol: "globe", icon: AnyView(RoutingGlyph.globe.image),
                    enabled: ServiceSelection.host(value) != nil, cancel: { dismiss() },
                    primary: selectionText("使用此目标"), submit: {
            run.setTarget(value, service: linked.isEmpty ? nil : linked)
            dismiss()
        }) {
            WaylineSegments(title: selectionText("检测目标"), values: [0, 1, 2], selection: $tab) {
                selectionText(["常用服务", "内置目标", "自定义网址"][$0])
            }
            if tab != 2 {
                WaylineSearchField(title: selectionText("搜索服务或域名"), query: $query, focus: $focus)
                let items = choices
                if items.isEmpty {
                    WaylineEmptyState(title: selectionText("无匹配目标，请选择内置目标或自定义网址"), symbol: "magnifyingglass")
                } else {
                    List(items) { item in
                        Button {
                            draft = item
                            expected = item.expected.map(String.init) ?? ""
                            linked = ServiceSelection.service(for: item, in: run.services) ?? ""
                        } label: {
                            HStack {
                                ServiceIcon(item: item, size: 21)
                                Text(item.name).fontWeight(.medium).frame(width: 140, alignment: .leading)
                                Text(URL(string: item.address)?.host() ?? "").foregroundStyle(theme.colors.muted)
                                Spacer()
                                if draft.id == item.id { Image(systemName: "checkmark").foregroundStyle(theme.colors.accent) }
                            }.lineLimit(1).contentShape(Rectangle())
                        }.buttonStyle(.waylineRow)
                    }.listStyle(.plain).scrollContentBackground(.hidden).frame(height: 116).waylineCardSurface(.dialogList)
                }
            }
            DialogField(title: selectionText("检测地址"), text: Binding(get: { draft.address }, set: { text in
                if draft.address != text {
                    if tab != 2 || !draft.name.isEmpty {
                        draft.id = UUID()
                        draft.name = ""
                        draft.icon = nil
                        draft.outlet = ""
                    }
                    draft.address = text
                    linked = ""
                    tab = 2
                }
            }), prompt: "https://example.org/")
            if !draft.address.isEmpty && ServiceSelection.host(value) == nil {
                Text(selectionText("请检查 HTTP(S) 地址、主机、端口和状态码。网址不能包含账号、密码或片段。"))
                    .font(theme.fonts.caption).foregroundStyle(theme.colors.warning)
            }
            if !run.services.catalog.isEmpty {
                WaylinePicker(title: selectionText("关联服务"), selection: $linked,
                    choices: [("", selectionText("仅匹配原始主机"))] + run.services.catalog.map { ($0.id, $0.name) }, showsTitle: true)
            }
            DisclosureGroup(isExpanded: $advanced) {
                VStack(spacing: 10) {
                    WaylineFormField(title: selectionText("请求方式"), inline: true) {
                        Spacer()
                        WaylineSegments(title: selectionText("请求方式"), values: ["GET", "HEAD"], selection: $draft.method) { $0 }
                            .frame(width: 160)
                    }
                    WaylineFormField(title: selectionText("期望 HTTP 状态"), inline: true) {
                        Spacer()
                        WaylineTextField(title: "HTTP", text: $expected, prompt: selectionText("可选")).frame(width: 110)
                    }
                    WaylineFormField(title: selectionText("超时"), inline: true) {
                        Spacer()
                        WaylineNumberField(title: selectionText("超时"), text: $draft.timeout.waylineDigits, bounds: 1...30, unit: "s")
                    }
                    Toggle(selectionText("跟随重定向（最多 5 次）"), isOn: $draft.follow).waylineSwitch(fillsWidth: true)
                    Button(selectionText("恢复默认")) {
                        draft.method = "GET"; expected = ""; draft.timeout = 5; draft.follow = true
                    }.buttonStyle(.waylineGhost)
                }.padding(12).waylineCardSurface(.compact)
            } label: { Text(selectionText("检测设置")).font(theme.fonts.section) }
            .disclosureGroupStyle(WaylineDisclosureStyle())
            Text(selectionText("仅用于本次选线，不更改概览设置。请勿输入令牌。")).foregroundStyle(theme.colors.muted)
        }
        .onChange(of: tab) { _, new in
            query = ""
            if new == 2 && (run.model.targets + ServiceTarget.presets).contains(where: { $0.id == draft.id }) {
                draft = ServiceTarget()
                expected = ""
                linked = ""
            }
        }
        .background {
            Button("查找") { if tab == 2 { tab = 1 }; focus = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true)
        }
    }
}
