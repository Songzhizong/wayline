import SwiftUI
import WaylineApplication
import WaylineDomain

struct GlobalExitMenu: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    var style: WaylinePickerStyle = .inline

    var body: some View {
        let route = model.global
        WaylinePickerMenu(style: style) {
            if let automatic = route.automatic {
                let result = route.resolve(automatic)
                action(result.memberLabel(personal: model.personal, title: String(localized: "跟随主要出口 · ") + result.label), id: nil, route: route)
                Divider()
            }
            if let pin = route.pin, let node = route.member(pin)?.node, !pin.hasPrefix("personal:") {
                action(route.result.memberLabel(personal: model.personal, title: node.source + " / " + node.name), id: pin, route: route)
            }
            ForEach(route.groups) { entry in action(MemberIdentity(entry, personal: model.personal).label(), id: entry.id, route: route) }
            if !route.personal.isEmpty {
                Menu("我的代理") {
                    ForEach(route.personal) { entry in action(MemberIdentity(entry, personal: model.personal).label(), id: entry.id, route: route) }
                }
            }
            Divider()
            Button("选择节点…") { model.requestExit(model.global) }
        } label: {
            HStack(spacing: 5) {
                if !route.result.usable { Image(systemName: "exclamationmark.triangle").foregroundStyle(theme.colors.warning) }
                if style == .inline { Text("全局出口").fixedSize() }
                route.result.memberLabel(personal: model.personal, title: route.label)
                    .foregroundStyle(style == .inline ? theme.colors.accent : theme.colors.ink)
            }.font(theme.fonts.compactBody)
        }
        .accessibilityLabel(String(localized: "全局出口 · ", table: "Proxies") + route.label).help(String(localized: "全局出口 · ", table: "Proxies") + route.label)
    }

    private func action(_ label: MemberLabel, id: String?, route: GlobalRoute) -> some View {
        Toggle(isOn: Binding(get: { id == route.pin }, set: { selected in
            if selected { model.chooseExit(id, for: route.profile, from: route.profile) }
        })) {
            label.menuItem
        }.disabled(!route.resolve(id ?? route.automatic).usable)
    }
}

struct GlobalExitDialog: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let request: OverviewModel.ExitRequest
    @Environment(\.dismiss) private var dismiss
    @ViewState private var source = ""
    @ViewState private var search = ""
    @ViewState private var choice: String?
    @ViewState private var error: String?

    private var route: GlobalRoute { request.route }

    var body: some View {
        FrostDialog(size: .small, title: String(localized: "选择全局出口", table: "Proxies"), subtitle: model.label(request.profile) + (model.personal.paused ? String(localized: " · 分流规则已暂停", table: "Proxies") : String(localized: " · 分流规则仍然优先", table: "Proxies")),
                    symbol: "network", icon: AnyView(RoutingGlyph.network.image), error: error, enabled: choice != nil,
                    cancel: { dismiss() }, primary: String(localized: "使用"), submit: apply) {
            WaylinePicker(title: String(localized: "节点来源", table: "Proxies"), selection: $source,
                          choices: [("", String(localized: "全部配置"))] + route.sources.map { ($0.key, $0.label) }, showsTitle: true)
            WaylineSearchField(title: request.scope == .nodes ? String(localized: "搜索代理节点", table: "Rules")
                               : String(localized: "搜索策略组、节点或个人代理", table: "Proxies"), query: $search)
            WaylineScrollView(parentInset: theme.metrics.section) {
                LazyVStack(alignment: .leading, spacing: 5) {
                    if request.scope != .nodes {
                        section(String(localized: "当前配置策略组", table: "Proxies"), route.groups)
                        section(String(localized: "我的代理"), route.personal)
                    }
                    ForEach(route.sources) { item in
                        if source.isEmpty || source == item.key {
                            section(item.label, item.nodes.map(ProxyMember.node))
                        }
                    }
                    if !hasMatches && !search.isEmpty {
                        Text("没有匹配的出口").foregroundStyle(.secondary)
                    } else if search.isEmpty && !hasMatches {
                        Text("请先添加代理服务器或配置节点。", tableName: "Proxies").foregroundStyle(.secondary)
                    }
                }
            }.frame(height: 245)
        }
        .onAppear {
            guard request.scope == .current else { return }
            if let pin = route.pin, let item = route.sources.first(where: { pin.hasPrefix($0.key + ":") }) {
                source = item.key
            } else if route.sources.contains(where: { $0.key == request.profile && !$0.nodes.isEmpty }) {
                source = request.profile
            }
        }
        .onChange(of: source) { clearHiddenChoice() }
        .onChange(of: search) { clearHiddenChoice() }
    }

    private func clearHiddenChoice() {
        guard let choice, let entry = route.member(choice) else { return }
        let hiddenSource = entry.node != nil && !choice.hasPrefix("personal:") &&
            !source.isEmpty && !choice.hasPrefix(source + ":")
        if hiddenSource || (!search.isEmpty && !entry.name.localizedCaseInsensitiveContains(search)) {
            self.choice = nil
            error = nil
        }
    }

    private var hasMatches: Bool {
        func matches(_ name: String) -> Bool { search.isEmpty || name.localizedCaseInsensitiveContains(search) }
        return (request.scope != .nodes && (route.groups + route.personal).contains { matches($0.name) }) ||
            route.sources.contains { item in
                (source.isEmpty || source == item.key) && item.nodes.contains { matches($0.name) }
            }
    }

    @ViewBuilder private func section(_ title: String, _ entries: [ProxyMember]) -> some View {
        let rows = entries.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        if !rows.isEmpty {
            Text(title).font(.caption).foregroundStyle(.secondary)
            ForEach(rows) { entry in
                let status = entry.node == nil ? route.resolve(entry.id) : .available(entry)
                let identity = MemberIdentity(entry, personal: model.personal)
                ExitOption(title: entry.name, region: identity.region,
                           kind: entry.node == nil ? nil : identity.kind, delay: entry.node.flatMap(delay),
                           selected: (choice ?? route.target) == entry.id, status: status.usable ? nil : status.label) {
                    choice = entry.id
                    error = nil
                }
            }
        }
    }

    private func delay(_ node: ProxyNode) -> MemberDelay? {
        let nodes = model.nodes
        guard nodes.pending.contains(node.id) || nodes.tested.contains(node.id) else { return nil }
        return MemberDelay(node: node, nodes: nodes, speed: model.settings.settings.kernel.speedTest, compact: true)
    }

    private func apply() {
        guard let choice else { return }
        if model.chooseExit(choice, for: request.profile, from: request.origin) { dismiss() }
        else { error = String(localized: "配置或出口已变化，请重新打开选择器。", table: "Proxies") }
    }
}
