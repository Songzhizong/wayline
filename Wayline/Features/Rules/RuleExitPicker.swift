import SwiftUI
import WaylineApplication
import WaylineDomain

struct RuleOutlet {
    let title: String
    let symbol: String
    var invalid = false
    var detail = ""
    var checking = false
    var region: ServerRegion?

    var visibleRegion: ServerRegion? { invalid || checking ? nil : region }
    var displayTitle: String { visibleRegion == nil ? title : MemberIdentity.displayName(title) }
}

extension OverviewModel {
    var rulePlan: RulePlan { RulePlan(personal.value.rules, paused: personal.paused, mode: mode, global: mode == .global ? global : nil) }

    var ruleStatus: String {
        if personal.failure != nil { return String(localized: "读取失败", table: "Rules") }
        let rules = personal.configuredRules
        guard !rules.isEmpty else { return String(localized: "未设置") }
        let rows = rules.filter(\.enabled)
        if personal.paused { return String(localized: "已暂停 \(rows.count)/\(rules.count)", table: "Rules") }
        if rows.contains(where: { outlet($0.exit).checking }) { return String(localized: "检查出口中", table: "Rules") }
        if rows.contains(where: { outlet($0.exit).invalid }) { return String(localized: "出口待修复", table: "Rules") }
        return String(localized: "已启用 \(rows.count)/\(rules.count)", table: "Rules")
    }

    func outlet(_ exit: PersonalRule.Exit?) -> RuleOutlet {
        func sourceLabel(_ id: UUID) -> String? {
            guard let store = personal.sources, let item = store.items.first(where: { $0.id == id }) else { return nil }
            return store.displayLabel(for: item)
        }
        switch exit {
        case .unassigned:
            return RuleOutlet(title: String(localized: "跟随默认分流", table: "Rules"), symbol: "arrow.triangle.branch",
                              detail: String(localized: "按「其他流量」分流", table: "Rules"))
        case .defaultProxy, .configurationGroup:
            let route = global
            let target = exit.flatMap(route.ruleTarget)
            let title: String
            if case .configurationGroup(let source, let name) = exit {
                guard target != nil else {
                    return RuleOutlet(title: name, symbol: "square.3.layers.3d", invalid: true,
                                      detail: sourceLabel(source) ?? String(localized: "来源缺失"))
                }
                title = name
            }
            else { title = String(localized: "使用默认代理", table: "Rules") }
            return RuleOutlet(title: title, symbol: exit == .defaultProxy ? "globe" : "square.3.layers.3d",
                              invalid: target == nil, detail: label(profile) + " · " + route.resolve(target).label)
        case nil: return RuleOutlet(title: String(localized: "请选择出口", table: "Rules"), symbol: "arrow.triangle.branch", invalid: true)
        case .direct: return RuleOutlet(title: String(localized: "直连"), symbol: "arrow.left.arrow.right")
        case .reject: return RuleOutlet(title: String(localized: "拒绝连接", table: "Rules"), symbol: "minus.circle.fill")
        case .node(let source, let name):
            let label = sourceLabel(source)
            let key = PersonalRule.Exit.node(source: source, name: name)
            let checking = personal.checkingNodes.contains(key)
            return RuleOutlet(title: name, symbol: "network", invalid: label == nil || personal.missingNodes.contains(key),
                              detail: label ?? String(localized: "来源缺失"), checking: checking, region: .identify(name: name))
        case .personal(let id):
            if let server = personal.catalog?.byID[id] {
                let source: String
                if personal.value.servers.contains(where: { $0.id == id }) { source = String(localized: "我的代理") }
                else if personal.value.chains.contains(where: { $0.id == id }) { source = String(localized: "代理链") }
                else { source = server.source }
                return RuleOutlet(title: server.name, symbol: server.transport == "代理链" ? "point.3.connected.trianglepath.dotted" : "network",
                                  invalid: personal.catalog?.missing.contains(id) == true, detail: source,
                                  region: personal.memberRegion(server))
            }
            if let group = personal.groups.first(where: { $0.id == PersonalLibrary.key(id) }) {
                let snapshot = proxies
                return RuleOutlet(title: group.name, symbol: "square.3.layers.3d",
                                  invalid: group.members.isEmpty || (group.mode == .select && snapshot.selected(group) == nil),
                                  detail: snapshot.selectionLabel(group))
            }
            return RuleOutlet(title: String(localized: "出口失效"), symbol: "exclamationmark.triangle", invalid: true)
        }
    }
}

private enum ExitKind: CaseIterable {
    case configuration, node, server, chain, group

    var title: String {
        switch self {
        case .configuration: String(localized: "当前配置策略组", table: "Proxies")
        case .node: String(localized: "代理节点", table: "Rules")
        case .server: String(localized: "代理服务器")
        case .chain: String(localized: "代理链")
        case .group: String(localized: "个人策略组")
        }
    }

    var symbol: String {
        switch self {
        case .configuration, .group: "square.3.layers.3d"
        case .node: "globe"
        case .server: "server.rack"
        case .chain: "link"
        }
    }

    @MainActor func entries(in model: OverviewModel) -> [PersonalRule.Exit] {
        let library = model.personal.value
        switch self {
        case .configuration:
            guard let source = model.current, !source.blocked else { return [] }
            return model.global.groups.map { .configurationGroup(source: source.id, name: $0.name) }
        case .node: return [] // Nodes are listed by source.
        case .server: return library.endpoints.map(PersonalRule.Exit.personal)
        case .chain: return library.chains.map { .personal($0.id) }
        case .group: return library.groups.map { .personal($0.id) }
        }
    }
}

struct RuleSelectionButton: View {
    @Environment(\.waylineNotify) private var notify
    @ViewState private var selection: SelectionRequest?
    let model: OverviewModel
    let rule: PersonalRule
    let choose: (PersonalRule.Exit) -> Void

    var body: some View {
        Button(selectionText("查找最快节点"), systemImage: "speedometer") {
            let revision = model.personal.value.ruleSet.revision
            selection = SelectionRequest(draft: rule, quick: true, fill: { result in
                guard model.personal.value.ruleSet.revision == revision, result.isCurrent() else {
                    notify(selectionText("来源、依赖或运行环境已变化，请重新检测。"), .error)
                    return
                }
                choose(result.exit)
            })
        }
        .buttonStyle(.waylineGhost).controlSize(.small)
        .sheet(item: $selection) { ServiceSelectionView(model: model, request: $0) }
    }
}

struct RuleExitHelp: View {
    @ViewState private var open = false

    var body: some View {
        Button { open.toggle() } label: { Image(systemName: "questionmark.circle") }
            .buttonStyle(.waylineIcon)
            .accessibilityLabel(String(localized: "流量出口帮助", table: "Rules"))
            .popover(isPresented: $open) {
                WaylineHelpPopover(title: String(localized: "流量出口", table: "Rules"), width: 420) {
                    Text("跟随默认分流：命中后直接按「其他流量」分流，跳过后续个人规则。", tableName: "Rules")
                    Text("使用默认代理：命中后使用当前配置的默认代理，随配置和节点选择变化。", tableName: "Rules")
                    Text("直连会绕过代理，拒绝连接会阻断流量。", tableName: "Rules")
                    Text("选择节点会固定到该节点。策略组跟随组内选择，配置策略组仅在原配置下可用。", tableName: "Rules")
                }
            }
    }
}

struct RuleExitMenu: View {
    let model: OverviewModel
    let rule: PersonalRule
    let choose: (PersonalRule.Exit) -> Void
    @ViewState private var search: Scope?

    enum Scope: String, Identifiable {
        case nodes, all
        var id: String { rawValue }
    }

    var body: some View {
        WaylinePickerMenu(style: .compact) {
            option(.unassigned)
            option(.defaultProxy)
            option(.direct)
            option(.reject)
            Section(String(localized: "指定代理", table: "Rules")) {
                submenu(.configuration)
                Button(String(localized: "代理节点…", table: "Rules"), systemImage: ExitKind.node.symbol) { search = .nodes }
            }
            Section(String(localized: "我的代理")) {
                submenu(.server)
                submenu(.chain)
                submenu(.group)
            }
            Divider()
            Button(String(localized: "搜索全部出口…", table: "Rules"), systemImage: "magnifyingglass") { search = .all }
        } label: {
            Text(rule.exit == nil ? String(localized: "选择出口") : String(localized: "更换出口", table: "Rules"))
        }
        .fixedSize()
        .sheet(item: $search) { scope in
            RuleExitChoices(model: model, rule: rule, nodesOnly: scope == .nodes, choose: choose)
        }
    }

    private func submenu(_ kind: ExitKind) -> some View {
        let entries = kind.entries(in: model)
        return Menu {
            ForEach(entries, id: \.self) { option($0) }
        } label: { Label(kind.title, systemImage: kind.symbol) }
        .disabled(entries.isEmpty)
    }

    private func option(_ exit: PersonalRule.Exit) -> some View {
        let outlet = model.outlet(exit)
        return Toggle(isOn: Binding(get: { rule.exit == exit }, set: { if $0 { choose(exit) } })) {
            Label(outlet.title, systemImage: outlet.symbol)
        }.disabled(outlet.invalid || outlet.checking)
    }
}

private struct RuleExitChoices: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let rule: PersonalRule
    let nodesOnly: Bool
    let choose: (PersonalRule.Exit) -> Void
    @ViewState private var search = ""
    @ViewState private var source = ""
    @ViewState private var kind: ExitKind?
    @ViewState private var choice: PersonalRule.Exit?

    private struct Results: Identifiable {
        let id: String
        let title: String
        let entries: [PersonalRule.Exit]
        var catalog: ConfigurationCatalog?
    }

    private var sources: [ConfigurationCatalog] { model.configurations.filter { !$0.blocked } }

    private func matches(_ name: String) -> Bool {
        search.isEmpty || name.localizedCaseInsensitiveContains(search)
    }

    private var results: [Results] {
        var rows = [Results]()
        if !nodesOnly {
            for type in ExitKind.allCases where type != .node && (kind == nil || kind == type) {
                let key = type == .configuration ? model.profile : "personal"
                guard source.isEmpty || key == source else { continue }
                let exits = type.entries(in: model).filter { search.isEmpty || matches(model.outlet($0).title) }
                if !exits.isEmpty { rows.append(Results(id: type.title, title: type.title, entries: exits)) }
            }
        }
        if nodesOnly || kind == nil || kind == .node {
            for item in sources where source.isEmpty || source == item.key {
                let exits = item.nodes.compactMap { node -> PersonalRule.Exit? in
                    matches(node.name) ? .node(source: item.id, name: node.name) : nil
                }
                if !exits.isEmpty { rows.append(Results(id: item.key, title: item.label, entries: exits, catalog: item)) }
            }
        }
        return rows
    }

    private var sourceChoices: [(String, String)] {
        var items = [("", String(localized: "全部来源", table: "Rules"))]
        if !nodesOnly { items.append(("personal", String(localized: "我的代理"))) }
        return items + sources.map { ($0.key, $0.label) }
    }

    var body: some View {
        let rows = results
        let selected = choice ?? rule.exit
        let valid = selected.flatMap { exit -> PersonalRule.Exit? in
            guard rows.contains(where: { $0.entries.contains(exit) }) else { return nil }
            let outlet = model.outlet(exit)
            return outlet.invalid || outlet.checking ? nil : exit
        }
        FrostDialog(size: .standard, title: String(localized: "选择流量出口", table: "Rules"),
                    subtitle: rule.name, symbol: "network", enabled: valid != nil,
                    cancel: { dismiss() }, primary: String(localized: "使用"), submit: {
                        guard let valid else { return }
                        dismiss()
                        if rule.exit != valid { choose(valid) }
                    }) {
            WaylineSearchField(title: nodesOnly ? String(localized: "搜索代理节点", table: "Rules")
                               : String(localized: "搜索策略组、节点或个人代理", table: "Proxies"), query: $search)
            HStack {
                WaylinePicker(title: String(localized: "来源"), selection: $source, choices: sourceChoices, showsTitle: true)
                if !nodesOnly {
                    WaylinePicker(title: String(localized: "类型"), selection: $kind,
                                  choices: [(nil, String(localized: "全部类型", table: "Rules"))] + ExitKind.allCases.map { (Optional($0), $0.title) }, showsTitle: true)
                }
            }
            WaylineScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    if rows.isEmpty { Text("没有匹配的出口").foregroundStyle(.secondary) }
                    ForEach(rows) { row in
                        Text(verbatim: row.title).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        ForEach(row.entries, id: \.self) { exit in
                            let item = model.outlet(exit)
                            ExitOption(title: item.title, symbol: item.symbol, region: item.visibleRegion,
                                       kind: row.catalog?.node(named: item.title)?.transport, selected: exit == selected,
                                       status: item.checking ? String(localized: "检查中") : item.invalid ? String(localized: "失效") : nil) {
                                choice = exit
                            }
                        }
                    }
                }.padding(theme.metrics.small)
            }.frame(height: 280).waylineListContainer()
        }
    }
}

struct RuleOutletCard: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let rule: PersonalRule
    var compact = false
    var search: RuleSearch?
    var owner: PersonalRule?
    var showOwner: (() -> Void)?
    let choose: (PersonalRule.Exit) -> Void

    private var presentation: (region: ServerRegion?, detail: String) {
        let outlet = model.outlet(rule.exit)
        if rule.exit == nil { return (nil, "") }
        guard !outlet.invalid, !outlet.checking else {
            return (nil, outlet.checking ? String(localized: "正在检查出口", table: "Rules") : String(localized: "出口失效，请重新选择", table: "Rules"))
        }
        switch rule.exit {
        case .node: return (outlet.visibleRegion, outlet.detail + String(localized: " · 独立节点", table: "Rules"))
        case .personal(let id):
            if let node = model.personal.catalog?.byID[id] {
                let detail = node.transport == "代理链" ? String(localized: "我的代理 · 代理链", table: "Rules") : outlet.detail + String(localized: " · 代理服务器", table: "Rules")
                return (outlet.visibleRegion, detail)
            }
            let key = PersonalLibrary.key(id)
            guard model.personal.groups.first(where: { $0.id == key })?.mode == .select else {
                return (nil, String(localized: "个人策略组 · ", table: "Rules") + outlet.detail)
            }
            let member = model.proxies.resolved(key)
            let region = member.map { MemberIdentity($0, personal: model.personal) }?.region
            return (region, String(localized: "个人策略组 · ", table: "Rules") + outlet.detail)
        default: return (nil, outlet.detail)
        }
    }

    var body: some View {
        let outlet = model.outlet(rule.exit)
        let display = presentation
        let failure = compact ? nil : model.ruleFailure(for: rule, owner: owner)
        let blocked = failure?.isOutlet == true
        let invalid = blocked || (rule.exit != nil && outlet.invalid)
        let color = blocked ? theme.colors.error : (invalid ? theme.colors.warning : theme.colors.accent)
        HStack(spacing: theme.metrics.medium) {
            if let region = display.region {
                ServerRegionIcon(region: region, size: compact ? 26 : 30)
            } else {
                Image(systemName: outlet.checking ? "clock" : invalid ? "exclamationmark.triangle.fill" : outlet.symbol)
                    .font(theme.fonts.featureSymbol).foregroundStyle(rule.exit == .reject ? theme.colors.error : color)
                    .frame(width: 30)
            }
            VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                (search?.text(outlet.displayTitle) ?? Text(verbatim: outlet.displayTitle))
                    .font(theme.fonts.label).help(outlet.title)
                if let owner {
                    Text("跟随规则组「\(owner.name)」", tableName: "Rules")
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                } else if !blocked && !display.detail.isEmpty {
                    (search?.text(display.detail) ?? Text(verbatim: display.detail)).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                        .help(display.detail)
                }
            }.lineLimit(2).truncationMode(.middle)
            Spacer(minLength: 0)
            if let showOwner {
                Button(String(localized: "查看规则组", table: "Rules"), action: showOwner)
                    .buttonStyle(.waylineSecondary)
            } else if owner == nil && !rule.supportsQuickBlock {
                RuleExitMenu(model: model, rule: rule, choose: choose)
            }
        }
        .padding(.horizontal, compact ? theme.metrics.medium : theme.metrics.cardInset)
        .padding(.vertical, compact ? theme.metrics.small : theme.metrics.medium)
        .frame(minHeight: compact ? theme.metrics.rowHeight : 64)
        .waylineCardSurface(.compact, tint: compact || invalid ? color : nil)
    }
}
