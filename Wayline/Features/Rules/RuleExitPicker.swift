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
                    Text("直连会绕过代理，拒绝连接会阻断流量。", tableName: "Rules")
                    Text("选择节点会固定到该节点。策略组跟随组内选择，配置策略组仅在原配置下可用。", tableName: "Rules")
                }
            }
    }
}

struct RuleOutletCard: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let rule: PersonalRule
    var page: Binding<RuleExitRequest?>?
    @ViewState private var sheet: RuleExitRequest?
    private var compact: Bool { page != nil }
    var search: RuleSearch?
    var owner: PersonalRule?
    var showOwner: (() -> Void)?
    var separate: ((PersonalRule.Exit) -> Void)?
    let choose: (PersonalRule.Exit) -> Void

    private func open(detach: Bool = false) {
        let target = detach ? rule : owner ?? rule
        let request = RuleExitRequest(rule: target, detach: detach, choose: detach ? separate ?? choose : choose)
        if let page { page.wrappedValue = request } else { sheet = request }
    }

    @ViewBuilder private var card: some View {
        if rule.supportsQuickBlock {
            content
        } else if let owner {
            Menu {
                if separate != nil {
                    Button { open(detach: true) } label: {
                        Text("移出组，仅更换「\(rule.name)」出口", tableName: "Rules")
                    }
                }
                Button { open() } label: {
                    Text("更换整组出口（\(owner.memberCount) 条）· \(owner.name)", tableName: "Rules")
                }
                if let showOwner {
                    Divider()
                    Button(String(localized: "查看规则组", table: "Rules"), action: showOwner)
                }
            } label: { content }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
        } else {
            Button { open() } label: { content }.buttonStyle(.plain)
        }
    }

    var body: some View {
        card.sheet(item: $sheet) { request in
            RuleExitBrowser(model: model, request: request) { sheet = nil }
        }
    }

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
                    let target = model.personal.catalog?.endpoint(chain.exit)?.name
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

    private var content: some View {
        let outlet = model.outlet(rule.exit)
        let display = presentation
        let ownerLabel = owner.map { String(localized: "跟随规则组「\($0.name)」", table: "Rules") }
        let detail = [ownerLabel, display.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let failure = compact ? nil : model.ruleFailure(for: rule, owner: owner)
        let blocked = failure?.isOutlet == true
        let invalid = blocked || (rule.exit != nil && outlet.invalid)
        let color = blocked ? theme.colors.error : (invalid ? theme.colors.warning : theme.colors.accent)
        return HStack(spacing: theme.metrics.medium) {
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
                Text(rule.exit == nil ? String(localized: "选择流量出口", table: "Rules") : String(localized: "更换出口", table: "Rules"))
                    .font(theme.fonts.button).fixedSize()
                Image(systemName: "chevron.right").font(theme.fonts.caption)
            }
        }
        .padding(.horizontal, compact ? theme.metrics.medium : theme.metrics.cardInset)
        .padding(.vertical, compact ? theme.metrics.small : theme.metrics.medium)
        .frame(minHeight: compact ? theme.metrics.rowHeight : 64)
        .waylineCardSurface(.compact, tint: rule.exit == nil ? nil : color)
        .contentShape(Rectangle())
    }
}
