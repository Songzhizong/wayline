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

    var otherTrafficLabel: String {
        switch mode {
        case .rule: String(localized: "按配置规则分流", table: "Rules") + " · " + label(profile)
        case .direct: String(localized: "全部直连", table: "Rules")
        case .global: global.label
        }
    }

    func outlet(_ exit: PersonalRule.Exit?) -> RuleOutlet {
        func sourceLabel(_ id: UUID) -> String? {
            guard let store = personal.sources, let item = store.items.first(where: { $0.id == id }) else { return nil }
            return store.displayLabel(for: item)
        }
        switch exit {
        case .unassigned:
            return RuleOutlet(title: String(localized: "跟随其他流量", table: "Rules"), symbol: "arrow.triangle.branch",
                              detail: String(localized: "\(otherTrafficLabel) · 跳过后续个人规则", table: "Rules"))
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
            var parts = [label(profile)]
            if let target, let member = route.member(target) {
                if exit == .defaultProxy { parts.append(member.name) }
                if case .group(let key, _) = member, let group = route.selection.groups.first(where: { $0.id == key }) {
                    parts.append(group.mode.localizedTitle)
                    if group.mode == .select { parts.append(route.resolve(target).label) }
                }
            } else { parts.append(String(localized: "默认代理不可用", table: "Rules")) }
            return RuleOutlet(title: title, symbol: "square.3.layers.3d", invalid: target == nil, detail: parts.joined(separator: " · "))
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
                // An available member does not make a group with a broken source usable.
                // A catalog built before its sources load is still provisional.
                let broken = personal.catalog?.invalidGroups.contains(group.id) == true
                let checking = broken && personal.resolvingReferences
                let snapshot = proxies
                let unavailable = group.members.isEmpty || (group.mode == .select && snapshot.selected(group) == nil)
                let detail = broken && !checking
                    ? String(localized: "策略组「\(group.name)」的成员引用失效。", table: "Rules")
                    : snapshot.selectionLabel(group)
                return RuleOutlet(title: group.name, symbol: "square.3.layers.3d",
                                  invalid: !checking && (unavailable || broken), detail: detail, checking: checking)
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
        case .node: String(localized: "固定节点", table: "Rules")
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
                    Text("跟随其他流量：命中后直接按「其他流量」分流，跳过后续个人规则。", tableName: "Rules")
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
    var owner: PersonalRule?
    var showOwner: (() -> Void)?
    var separate: ((PersonalRule.Exit) -> Void)?
    let choose: (PersonalRule.Exit) -> Void
    @ViewState private var search: Scope?

    private struct Scope: Identifiable {
        let id = UUID()
        let nodesOnly: Bool
        let choose: (PersonalRule.Exit) -> Void
    }

    var body: some View {
        WaylinePickerMenu(style: .compact) {
            if let owner {
                if let separate {
                    Menu {
                        options(select: separate)
                    } label: {
                        Text("移出组，仅更换「\(rule.name)」出口", tableName: "Rules")
                    }
                }
                Menu {
                    options(select: choose)
                } label: {
                    Text("更换整组出口（\(owner.memberCount) 条）· \(owner.name)", tableName: "Rules")
                }
                if let showOwner {
                    Divider()
                    Button(String(localized: "查看规则组", table: "Rules"), action: showOwner)
                }
            } else { options(select: choose) }
        } label: {
            Text(rule.exit == nil ? String(localized: "选择流量出口", table: "Rules") : String(localized: "更换出口", table: "Rules"))
        }
        .fixedSize()
        .sheet(item: $search) { scope in
            RuleExitChoices(model: model, rule: rule, nodesOnly: scope.nodesOnly, choose: scope.choose)
        }
    }

    @ViewBuilder private func options(select: @escaping (PersonalRule.Exit) -> Void) -> some View {
        let personal = [ExitKind.server, .chain, .group].flatMap { $0.entries(in: model) }
        let nodes = model.configurations.contains { !$0.blocked && !$0.nodes.isEmpty }
        let hasGroups = !ExitKind.configuration.entries(in: model).isEmpty
        if nodes || hasGroups || personal.count > 5 {
            Button(String(localized: "搜索全部出口…", table: "Rules"), systemImage: "magnifyingglass") { search = Scope(nodesOnly: false, choose: select) }
            Divider()
        }
        if model.current != nil || rule.exit == .defaultProxy { option(.defaultProxy, select: select) }
        option(.unassigned, select: select)
        option(.direct, select: select)
        option(.reject, select: select)
        if !personal.isEmpty {
            Section(String(localized: "我的代理")) {
                if personal.count <= 5 {
                    ForEach(personal, id: \.self) { option($0, select: select) }
                } else {
                    submenu(.server, select: select)
                    submenu(.chain, select: select)
                    submenu(.group, select: select)
                }
            }
        }
        if nodes || hasGroups {
            Section(String(localized: "配置资源", table: "Rules")) {
                submenu(.configuration, select: select)
                if nodes {
                    Button(String(localized: "代理节点…", table: "Rules"), systemImage: ExitKind.node.symbol) { search = Scope(nodesOnly: true, choose: select) }
                }
            }
        }
    }

    @ViewBuilder private func submenu(_ kind: ExitKind, select: @escaping (PersonalRule.Exit) -> Void) -> some View {
        let entries = kind.entries(in: model)
        if !entries.isEmpty {
            Menu {
                ForEach(entries, id: \.self) { option($0, select: select) }
            } label: { Label(kind.title, systemImage: kind.symbol) }
        }
    }

    private func option(_ exit: PersonalRule.Exit, select: @escaping (PersonalRule.Exit) -> Void) -> some View {
        let outlet = model.outlet(exit)
        return Toggle(isOn: Binding(get: { rule.exit == exit }, set: { if $0 { select(exit) } })) {
            Label(outlet.title, systemImage: outlet.symbol)
            if !outlet.detail.isEmpty { Text(outlet.detail) }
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
    }

    private var sources: [ConfigurationCatalog] { model.configurations.filter { !$0.blocked } }

    private func matches(_ name: String) -> Bool {
        search.isEmpty || name.localizedCaseInsensitiveContains(search)
    }

    private var results: [Results] {
        var rows = [Results]()
        let personal = String(localized: "我的代理")
        if !nodesOnly && (source.isEmpty || source == "personal") {
            let types: [ExitKind] = [.server, .chain, .group].filter { kind == nil || kind == $0 }
            let exits = types.flatMap { $0.entries(in: model) }.filter {
                matches(personal) || matches(model.outlet($0).title)
            }
            if !exits.isEmpty { rows.append(Results(id: "personal", title: personal, entries: exits)) }
        }
        for item in sources where source.isEmpty || source == item.key {
            var exits = [PersonalRule.Exit]()
            let all = matches(item.label)
            if !nodesOnly && item.key == model.profile && (kind == nil || kind == .configuration) {
                exits = ExitKind.configuration.entries(in: model).filter { all || matches(model.outlet($0).title) }
            }
            if nodesOnly || kind == nil || kind == .node {
                exits += item.nodes.compactMap { node -> PersonalRule.Exit? in
                    all || matches(node.name) ? .node(source: item.id, name: node.name) : nil
                }
            }
            if !exits.isEmpty { rows.append(Results(id: item.key, title: item.label, entries: exits)) }
        }
        return rows
    }

    private func type(_ exit: PersonalRule.Exit) -> String {
        switch exit {
        case .node: return ExitKind.node.title
        case .configurationGroup(_, let name):
            let title = ExitKind.configuration.title
            if let group = model.proxies.groups.first(where: { !$0.id.hasPrefix("personal:") && $0.name.utf8.elementsEqual(name.utf8) }) {
                return title + " · " + group.mode.localizedTitle
            }
            return title
        case .personal(let id):
            if let group = model.personal.groups.first(where: { $0.id == PersonalLibrary.key(id) }) {
                return ExitKind.group.title + " · " + group.mode.localizedTitle
            }
            return model.personal.value.chains.contains { $0.id == id } ? ExitKind.chain.title : ExitKind.server.title
        default: return ""
        }
    }

    @ViewBuilder private func selectedLabel(_ exit: PersonalRule.Exit?, in rows: [Results]) -> some View {
        if let exit, let row = rows.first(where: { $0.entries.contains(exit) }) {
            let outlet = model.outlet(exit)
            VStack(alignment: .leading, spacing: 2) {
                Text(outlet.displayTitle).font(theme.fonts.label).help(outlet.title)
                Text(row.title + " · " + type(exit)).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }.lineLimit(1).truncationMode(.middle).accessibilityElement(children: .combine)
        }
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
        func useSelection() {
            guard let valid else { return }
            dismiss()
            if rule.exit != valid { choose(valid) }
        }
        return FrostDialog(size: .large, title: String(localized: "选择流量出口", table: "Rules"),
                    subtitle: rule.name, symbol: "slider.horizontal.3", leadingAction: AnyView(selectedLabel(selected, in: rows)), enabled: valid != nil,
                    cancel: { dismiss() }, primary: String(localized: "使用"), submit: useSelection) {
            WaylineSearchField(title: nodesOnly ? String(localized: "搜索代理节点", table: "Rules")
                               : String(localized: "搜索出口名称或来源", table: "Rules"), query: $search, autofocus: true)
                .onSubmit {
                    guard rows.count == 1, rows[0].entries.count == 1 else { return }
                    let found = rows[0].entries[0]
                    let outlet = model.outlet(found)
                    guard !outlet.invalid, !outlet.checking else { return }
                    if choice == found { useSelection() }
                    else { choice = found }
                }
            HStack {
                WaylinePicker(title: String(localized: "来源"), selection: $source, choices: sourceChoices, showsTitle: true)
                if !nodesOnly {
                    WaylinePicker(title: String(localized: "类型"), selection: $kind,
                                  choices: [(nil, String(localized: "全部类型", table: "Rules"))] + ExitKind.allCases.map { (Optional($0), $0.title) }, showsTitle: true)
                }
            }
            ScrollViewReader { proxy in
                WaylineScrollView {
                    LazyVStack(alignment: .leading, spacing: 5, pinnedViews: [.sectionHeaders]) {
                        if rows.isEmpty { Text("没有匹配的出口").foregroundStyle(.secondary) }
                        ForEach(rows) { row in
                            Section {
                                ForEach(row.entries, id: \.self) { exit in
                                    let item = model.outlet(exit)
                                    ExitOption(title: item.title, symbol: item.symbol, region: item.visibleRegion,
                                               kind: type(exit), selected: exit == selected,
                                               status: item.checking ? String(localized: "检查中") : item.invalid ? String(localized: "失效") : nil) {
                                        choice = exit
                                    }.id(exit)
                                }
                            } header: {
                                HStack {
                                    Text(verbatim: row.title).font(theme.fonts.label)
                                    if row.id == model.profile {
                                        Text("当前配置", tableName: "Rules").font(theme.fonts.caption).foregroundStyle(theme.colors.mint)
                                    }
                                    Spacer()
                                }.padding(6).waylineCardSurface(.compact).background(theme.colors.card)
                            }
                        }
                    }.padding(theme.metrics.small)
                }
                .onAppear {
                    if let selected { proxy.scrollTo(selected, anchor: .center) }
                }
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
    var separate: ((PersonalRule.Exit) -> Void)?
    let choose: (PersonalRule.Exit) -> Void

    private var presentation: (region: ServerRegion?, detail: String) {
        let outlet = model.outlet(rule.exit)
        if rule.exit == nil { return (nil, "") }
        guard !outlet.invalid, !outlet.checking else {
            if outlet.checking { return (nil, String(localized: "正在检查出口", table: "Rules")) }
            if case .personal(let id) = rule.exit, model.personal.catalog?.invalidGroups.contains(PersonalLibrary.key(id)) == true {
                return (nil, outlet.detail)
            }
            let reason: String
            if case .configurationGroup = rule.exit { reason = String(localized: "请检查原配置和组成员", table: "Rules") }
            else { reason = String(localized: "出口失效，请重新选择", table: "Rules") }
            return (nil, [reason, outlet.detail].filter { !$0.isEmpty }.joined(separator: " · "))
        }
        switch rule.exit {
        case .node: return (outlet.visibleRegion, outlet.detail + String(localized: " · 固定节点", table: "Rules"))
        case .personal(let id):
            if model.personal.catalog?.byID[id] != nil {
                if let chain = model.personal.value.chains.first(where: { $0.id == id }) {
                    let target: String?
                    switch chain.exit {
                    case .personal(let id): target = model.personal.catalog?.byID[id]?.name
                    case .node(_, let name): target = name
                    }
                    return (outlet.visibleRegion, String(localized: "我的代理 · 代理链", table: "Rules") + (target.map { " → " + $0 } ?? ""))
                }
                let detail = outlet.detail + String(localized: " · 代理服务器", table: "Rules")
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
        let ownerLabel = owner.map { String(localized: "跟随规则组「\($0.name)」", table: "Rules") }
        let detail = [ownerLabel, display.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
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
                if !detail.isEmpty {
                    (search?.text(detail) ?? Text(verbatim: detail)).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                        .help(detail)
                }
            }.lineLimit(2).truncationMode(.middle)
            Spacer(minLength: 0)
            if !rule.supportsQuickBlock {
                RuleExitMenu(model: model, rule: rule, owner: owner, showOwner: showOwner, separate: separate, choose: choose)
            }
        }
        .padding(.horizontal, compact ? theme.metrics.medium : theme.metrics.cardInset)
        .padding(.vertical, compact ? theme.metrics.small : theme.metrics.medium)
        .frame(minHeight: compact ? theme.metrics.rowHeight : 64)
        .waylineCardSurface(.compact, tint: color)
    }
}
