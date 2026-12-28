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
        switch exit {
        case .unassigned: return RuleOutlet(title: String(localized: "未指定出口", table: "Rules"), symbol: "arrow.triangle.branch")
        case nil: return RuleOutlet(title: String(localized: "请选择出口", table: "Rules"), symbol: "arrow.triangle.branch", invalid: true)
        case .direct: return RuleOutlet(title: String(localized: "直连"), symbol: "arrow.left.arrow.right")
        case .reject: return RuleOutlet(title: String(localized: "拒绝"), symbol: "minus.circle.fill")
        case .node(let source, let name):
            let store = personal.sources
            let label = store?.items.first { $0.id == source }.flatMap { store?.displayLabel(for: $0) }
            let key = PersonalRule.Exit.node(source: source, name: name)
            let checking = personal.checkingNodes.contains(key)
            return RuleOutlet(title: name, symbol: "network", invalid: label == nil || personal.missingNodes.contains(key),
                              detail: label ?? String(localized: "来源缺失"), checking: checking, region: .identify(name: name))
        case .personal(let id):
            if let server = personal.catalog?.byID[id] {
                return RuleOutlet(title: server.name, symbol: server.transport == "代理链" ? "point.3.connected.trianglepath.dotted" : "network",
                                  invalid: personal.catalog?.missing.contains(id) == true, detail: server.source,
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

struct RuleExitChoices: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    let model: OverviewModel
    let selection: PersonalRule.Exit?
    let context: String
    let choose: (PersonalRule.Exit) -> Void
    @ViewState private var search = ""
    @ViewState private var source: UUID?
    @ViewState private var nodes: [String] = []
    @ViewState private var notice: String?
    @ViewState private var loading = false
    private var store: SubscriptionStore? { model.personal.sources }

    private struct SourceVersion: Equatable {
        let id: UUID?
        let cache: UUID?
        let revision: Int?
        let available: Bool
    }

    private var version: SourceVersion {
        let item = store?.items.first { $0.id == source }
        return SourceVersion(id: source, cache: item?.cacheID, revision: source.flatMap { store?.revisions[$0] },
                             available: item != nil && store?.loadFailed == false)
    }

    init(model: OverviewModel, selection: PersonalRule.Exit?, context: String, choose: @escaping (PersonalRule.Exit) -> Void) {
        self.model = model
        self.selection = selection
        self.context = context
        self.choose = choose
        if case .node(let id, _) = selection, model.personal.sources?.items.contains(where: { $0.id == id }) == true {
            _source = State(initialValue: id)
        }
    }

    var body: some View {
        let request = version
        VStack(alignment: .leading, spacing: 10) {
            if !context.isEmpty { Text(String(localized: "更换出口 · ", table: "Rules") + context).font(.headline).lineLimit(1) }
            WaylinePicker(title: String(localized: "来源"), selection: $source, choices: [(nil, String(localized: "我的代理与内置出口", table: "Rules"))] + (store?.items ?? []).map {
                (Optional($0.id), store?.displayLabel(for: $0) ?? $0.name)
            }, showsTitle: true)
            WaylineSearchField(title: String(localized: "搜索出口", table: "Rules"), query: $search)
            if loading { WaylineLoadingState(String(localized: "正在读取出口…", table: "Rules"), style: .local, delayed: true) }
            if let notice { WaylineNotice(notice, kind: .error, inline: true) }
            WaylineScrollView(parentInset: theme.metrics.large) {
                LazyVStack(alignment: .leading, spacing: 5) {
                    if let source {
                        let matches = nodes.filter { matchesSearch($0) }
                        if !loading && notice == nil && matches.isEmpty { emptyResults }
                        ForEach(matches, id: \.self) { name in
                            option(.node(source: source, name: name))
                        }
                    } else {
                        let sections = matchingSections
                        if sections.isEmpty { emptyResults }
                        ForEach(sections, id: \.title) { section in
                            Text(section.title).font(.caption).foregroundStyle(.secondary)
                            ForEach(section.exits, id: \.self) { option($0) }
                        }
                    }
                }
            }.frame(height: 245)
        }.padding(theme.metrics.large).frame(width: 340)
        .onExitCommand { dismiss() }
        .onChange(of: source) { _, _ in search = "" }
        .task(id: request) {
            nodes = []
            notice = nil
            loading = false
            guard let source = request.id else { return }
            guard request.available, let store, let item = store.items.first(where: { $0.id == source }) else {
                notice = String(localized: "来源不可用，请切换到其他来源。", table: "Rules")
                return
            }
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            do {
                let doc = try await store.document(for: item, cacheForEditing: false)
                guard !Task.isCancelled, request == version else { return }
                guard !doc.mergeBlocked, !doc.damagedOverrides else { throw SourceIssue.invalid(String(localized: "请先修复此配置。", table: "Rules")) }
                nodes = doc.personalEndpoints.map(\.title)
            } catch { if !Task.isCancelled { notice = sourceMessage(error) } }
        }
    }

    private func matchesSearch(_ name: String) -> Bool { search.isEmpty || name.localizedCaseInsensitiveContains(search) }

    private var emptyResults: some View {
        WaylineEmptyState(title: search.isEmpty ? String(localized: "暂无独立节点", table: "Rules") : String(localized: "没有匹配的出口"), size: .compact,
                          reset: search.isEmpty ? nil : .init(searchOnly: true) { search = "" })
    }

    private var matchingSections: [(title: String, exits: [PersonalRule.Exit])] {
        let library = model.personal.value
        let sections: [(String, [PersonalRule.Exit])] = [
            (String(localized: "内置出口"), [.direct, .reject, .unassigned]),
            (String(localized: "代理服务器"), library.endpoints.map(PersonalRule.Exit.personal)),
            (String(localized: "代理链"), library.chains.map { .personal($0.id) }),
            (String(localized: "个人策略组"), library.groups.map { .personal($0.id) })
        ]
        return sections.compactMap { title, exits in
            let matches = search.isEmpty ? exits : exits.filter { matchesSearch(model.outlet($0).title) }
            return matches.isEmpty ? nil : (title, matches)
        }
    }

    private func option(_ exit: PersonalRule.Exit) -> some View {
        let outlet = model.outlet(exit)
        return ExitOption(title: outlet.title, symbol: outlet.symbol, region: outlet.visibleRegion, selected: exit == selection,
                          status: outlet.checking ? String(localized: "检查中") : outlet.invalid ? String(localized: "失效") : nil) { choose(exit) }
    }
}

struct RuleOutletCard: View {
    @Environment(\.wayline) private var theme
    @ViewState private var open = false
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
                let detail = node.transport == "代理链" ? String(localized: "我的代理 · 代理链", table: "Rules") : node.source + String(localized: " · 代理服务器", table: "Rules")
                return (outlet.visibleRegion, detail)
            }
            let key = PersonalLibrary.key(id)
            guard model.personal.groups.first(where: { $0.id == key })?.mode == .select else {
                return (nil, String(localized: "个人策略组 · ", table: "Rules") + outlet.detail)
            }
            let member = model.proxies.resolved(key)
            let region = member.map { MemberIdentity($0, personal: model.personal) }?.region
            return (region, String(localized: "个人策略组 · ", table: "Rules") + outlet.detail)
        default: return (nil, "")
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
                Button { open = true } label: {
                    WaylinePickerLabel(style: .compact) { Text(rule.exit == nil ? String(localized: "选择出口") : String(localized: "更换出口", table: "Rules")) }
                }.buttonStyle(WaylinePickerButtonStyle(style: .compact)).fixedSize()
                    .popover(isPresented: $open) {
                        RuleExitChoices(model: model, selection: rule.exit, context: rule.name) { next in
                            open = false
                            if next != rule.exit { choose(next) }
                        }
                    }
            }
        }
        .padding(.horizontal, compact ? theme.metrics.medium : theme.metrics.cardInset)
        .padding(.vertical, compact ? theme.metrics.small : theme.metrics.medium)
        .frame(minHeight: compact ? theme.metrics.rowHeight : 64)
        .waylineCardSurface(.compact, tint: compact || invalid ? color : nil)
        .contentShape(Rectangle())
        .onTapGesture { if owner == nil && !rule.supportsQuickBlock { open = true } }
    }
}
