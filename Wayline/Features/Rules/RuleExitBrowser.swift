import SwiftUI
import WaylineApplication
import WaylineDomain

struct RuleExitRequest: Identifiable {
    let id = UUID()
    let rule: PersonalRule
    let detach: Bool
    let choose: (PersonalRule.Exit) -> Void
}

// Use the same resource IDs and filters as the DNS picker, but only offer
// destinations the rule compiler accepts. Keep the actual rule reference.
private struct RuleExitCatalog {
    var rows = [DNSOutlet]()
    var exits = [String: PersonalRule.Exit]()
    var transports = [String: String]()
    var sources = [(String, String)]()

    @MainActor init(_ model: OverviewModel) {
        let basic = String(localized: "基础选项", table: "Rules")
        for (id, exit) in [("follow", PersonalRule.Exit.unassigned), ("direct", .direct), ("reject", .reject)] {
            append(id, model.outlet(exit).title, "", basic, .builtIn, exit)
        }
        let library = model.personal.value
        let personal = String(localized: "我的代理")
        sources.append(("personal", personal))
        for id in library.groups.map(\.id) + library.outlets {
            let exit = PersonalRule.Exit.personal(id)
            let outlet = model.outlet(exit)
            let key = PersonalLibrary.key(id)
            let node = model.personal.catalog?.byID[id]
            let group = library.groups.contains { $0.id == id }
            let chain = library.chains.contains { $0.id == id }
            append(group ? "group:" + key : key, outlet.title, "personal", personal,
                   group ? .group : chain ? .chain : .node, exit, outlet.region ?? .unknown)
            if let node, !chain { transports[key] = node.transport }
        }
        for item in model.configurations where !item.blocked {
            sources.append((item.key, item.label))
            if item.key == model.profile {
                for group in model.global.groups {
                    append(group.id, group.name, item.key, item.label, .group,
                           .configurationGroup(source: item.id, name: group.name))
                }
            }
            for node in item.nodes {
                append(node.id, node.name, item.key, item.label, .node,
                       .node(source: item.id, name: node.name), model.personal.region(node))
                transports[node.id] = node.transport
            }
        }
    }

    private mutating func append(_ id: String, _ name: String, _ key: String, _ source: String,
                                 _ kind: DNSOutlet.Kind, _ exit: PersonalRule.Exit, _ region: ServerRegion = .unknown) {
        rows.append(DNSOutlet(id: id, name: name, sourceID: key, source: source, region: region, kind: kind))
        exits[id] = exit
    }
}

extension View {
    func ruleExitPage(_ request: Binding<RuleExitRequest?>, model: OverviewModel, back: String) -> some View {
        let open = request.wrappedValue != nil
        // Keep the original form mounted, including pending text and its scroll position.
        return disabled(open).opacity(open ? 0 : 1).accessibilityHidden(open)
            .overlay {
                if let page = request.wrappedValue {
                    RuleExitBrowser(model: model, request: page, back: back) { request.wrappedValue = nil }
                }
            }
    }
}

struct RuleExitBrowser: View {
    let model: OverviewModel
    let request: RuleExitRequest
    var back: String?
    let close: () -> Void
    var body: some View {
        RuleExitList(model: model, catalog: RuleExitCatalog(model), request: request, back: back, close: close)
    }
}

private struct RuleExitList: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dialogHeight) private var height
    let model: OverviewModel
    let catalog: RuleExitCatalog
    let request: RuleExitRequest
    let back: String?
    let close: () -> Void
    @FocusState private var searching: Bool
    @ViewState private var filter = DNSOutletFilter()
    @ViewState private var choice: String?
    private var inline: Bool { back != nil }
    private var rule: PersonalRule { request.rule }
    private var types: [(DNSOutlet.Kind?, String)] {
        [(nil, String(localized: "全部类型", table: "Rules")), (.group, String(localized: "策略组")),
         (.node, String(localized: "代理节点", table: "Rules")), (.chain, String(localized: "代理链"))]
    }

    var body: some View {
        let rows = filter.matches(catalog.rows, favorites: model.nodes.favorites)
        let panel = contents(rows: rows)
        if inline {
            panel.background { WaylineWindowBackground(dialog: true) }
        } else {
            panel.frame(width: theme.metrics.editorSheet, height: min(610, theme.metrics.dialogLimit(height)))
                .dialogSurface()
        }
    }

    private func contents(rows: [DNSOutlet]) -> some View {
        let selected = rows.first { $0.id == choice }.flatMap { catalog.exits[$0.id] }
        let valid = selected.flatMap { usable($0) && ($0 != rule.exit || request.detach) ? $0 : nil }
        return VStack(spacing: theme.metrics.medium) {
            heading
            WaylineSearchField(title: String(localized: "搜索出口名称或来源", table: "Rules"), query: $filter.search, focus: $searching)
                .task { await Task.yield(); searching = true }
                .onSubmit {
                    if let valid { apply(valid) }
                    else if rows.count == 1, let row = rows.first, let exit = catalog.exits[row.id], usable(exit) {
                        select(row.id, exit)
                    }
                }
            HStack(alignment: .top, spacing: theme.metrics.large) {
                if !inline {
                    sidebar().frame(width: 166)
                    Divider()
                }
                VStack(spacing: theme.metrics.small) {
                    controls()
                    results(rows: rows)
                }
            }
            if inline {
                Text("选择后返回，保存规则后生效", tableName: "Rules")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Divider()
                HStack {
                    if rule.isGroup {
                        Text("将影响组内 \(rule.memberCount) 条规则", tableName: "Rules").foregroundStyle(theme.colors.muted)
                    }
                    Spacer()
                    DialogActions(enabled: valid != nil, cancel: close,
                                  primary: request.detach ? String(localized: "下一步", table: "Rules") : String(localized: "确认更换", table: "Rules")) {
                        if let valid { apply(valid) }
                    }
                }
            }
        }
        .padding(theme.metrics.large + 4)
        .foregroundStyle(theme.colors.ink)
        .onExitCommand(perform: close)
    }

    @ViewBuilder private var heading: some View {
        if let back {
            ZStack(alignment: .leading) {
                Text(rule.isGroup ? String(localized: "选择组出口", table: "Rules") : String(localized: "选择流量出口", table: "Rules"))
                    .font(theme.fonts.dialogTitle).frame(maxWidth: .infinity)
                Button(back, systemImage: "chevron.left", action: close)
                    .buttonStyle(.waylineGhost).keyboardShortcut(.cancelAction)
                    .lineLimit(1).frame(maxWidth: 184, alignment: .leading)
            }
        } else {
            HStack(spacing: theme.metrics.medium) {
                Image(systemName: "slider.horizontal.3").font(theme.fonts.dialogSymbol).foregroundStyle(theme.colors.accent)
                Text(rule.isGroup ? String(localized: "更换组出口", table: "Rules") : String(localized: "更换出口", table: "Rules"))
                    .font(theme.fonts.dialogTitle).fixedSize()
                Divider().frame(height: 18)
                Text(rule.name).lineLimit(1).foregroundStyle(theme.colors.muted)
                Spacer()
            }
        }
    }

    private var source: Binding<String> {
        Binding(get: { filter.sources.first ?? "" }, set: { filter.sources = $0.isEmpty ? [] : [$0] })
    }

    private func sidebar() -> some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: 4) {
                sideItem(String(localized: "我的收藏", table: "DNS"), "star", filter.favoritesOnly) { filter.favoritesOnly.toggle() }
                Divider().padding(.vertical, 8)
                Text("来源").font(theme.fonts.caption).foregroundStyle(theme.colors.muted).padding(.leading, 8)
                sideItem(String(localized: "全部来源", table: "Rules"), "square.3.layers.3d", filter.sources.isEmpty) { source.wrappedValue = "" }
                ForEach(catalog.sources, id: \.0) { key, label in
                    sideItem(label, key == "personal" ? "desktopcomputer" : "server.rack", filter.sources.contains(key)) {
                        source.wrappedValue = key
                    }
                }
            }
        }
    }

    private func sideItem(_ title: String, _ icon: String, _ active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading).padding(9)
                .background(active ? theme.colors.accent.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).help(title).accessibilityAddTraits(active ? .isSelected : [])
    }

    private func controls() -> some View {
        let regions = Dictionary(catalog.rows.filter { $0.kind == .node }.map { ($0.regionID, $0.region.regionLabel) },
                                 uniquingKeysWith: { a, _ in a }).sorted { $0.value < $1.value }
        let all = String(localized: "全部地区", table: "Rules")
        let regional = filter.kind == nil || filter.kind == .node
        return HStack {
            if inline {
                let title = String(localized: "全部来源", table: "Rules")
                WaylinePicker(title: title, selection: source, choices: [("", title)] + catalog.sources)
                WaylinePicker(title: types[0].1, selection: $filter.kind, choices: types)
            } else {
                Picker(types[0].1, selection: $filter.kind) {
                    ForEach(types, id: \.0) { kind, title in Text(title).tag(kind) }
                }.labelsHidden().pickerStyle(.segmented)
            }
            WaylinePicker(title: all, selection: Binding(get: { regional ? filter.regions.first ?? "" : "" },
                                                         set: { filter.regions = $0.isEmpty ? [] : [$0] }),
                          choices: [("", all)] + regions.map { ($0.key, $0.value) })
                .frame(width: 138).disabled(!regional)
            if inline {
                Button { filter.favoritesOnly.toggle() } label: {
                    Image(systemName: filter.favoritesOnly ? "star.fill" : "star")
                }.buttonStyle(.waylineSecondary).accessibilityLabel(String(localized: "我的收藏", table: "DNS"))
            }
        }
    }

    private func results(rows: [DNSOutlet]) -> some View {
        let sections = Dictionary(grouping: rows, by: \.sourceID)
        return ScrollViewReader { scroll in
            WaylineScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if rows.isEmpty {
                        Text("没有匹配的出口").foregroundStyle(theme.colors.muted).padding(.vertical)
                        Button(String(localized: "清除筛选", table: "Rules")) { filter = .init() }
                    }
                    ForEach([""] + catalog.sources.map(\.0), id: \.self) { key in
                        if let items = sections[key], let first = items.first {
                            Text(first.source).font(theme.fonts.section).padding(.vertical, 8)
                            ForEach(items) { row in
                                if let exit = catalog.exits[row.id] {
                                    option(row, exit: exit, transport: catalog.transports[row.id])
                                        .clipShape(UnevenRoundedRectangle(
                                            topLeadingRadius: row.id == first.id ? 9 : 0,
                                            bottomLeadingRadius: row.id == items.last?.id ? 9 : 0,
                                            bottomTrailingRadius: row.id == items.last?.id ? 9 : 0,
                                            topTrailingRadius: row.id == first.id ? 9 : 0))
                                        .id(row.id)
                                }
                            }
                        }
                    }
                }
            }
            .onAppear {
                if let id = rows.first(where: { catalog.exits[$0.id] == rule.exit })?.id { scroll.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func usable(_ exit: PersonalRule.Exit) -> Bool {
        let item = model.outlet(exit)
        return !item.invalid && !item.checking
    }

    private func select(_ id: String, _ exit: PersonalRule.Exit) {
        if inline { apply(exit) } else { choice = id }
    }

    private func apply(_ exit: PersonalRule.Exit) {
        close()
        if request.detach || exit != rule.exit { request.choose(exit) }
    }

    private func option(_ row: DNSOutlet, exit: PersonalRule.Exit, transport: String?) -> some View {
        let item = model.outlet(exit)
        let selected = choice == row.id || (inline && exit == rule.exit)
        let favorite = model.nodes.favorites.contains(row.id)
        let subtitle = description(row, item: item, exit: exit, transport: transport)
        return HStack(spacing: 8) {
            Button { select(row.id, exit) } label: {
                HStack(spacing: 10) {
                    icon(row, item: item, exit: exit).frame(width: 25)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.displayTitle).font(theme.fonts.label)
                        if !subtitle.isEmpty {
                            Text(subtitle).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        }
                    }.lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if item.invalid || item.checking {
                        Text(item.checking ? String(localized: "检查中") : String(localized: "失效")).foregroundStyle(theme.colors.warning)
                    } else if model.nodes.tested.contains(row.id) {
                        MemberDelay(text: model.nodes.delayText(row.id),
                                    level: model.nodes.latencyLevel(row.id, speed: model.settings.settings.kernel.speedTest),
                                    inline: true)
                    }
                    if !inline && exit == rule.exit { Text("当前", tableName: "Rules").foregroundStyle(theme.colors.muted) }
                }
                .frame(minHeight: subtitle.isEmpty ? 34 : 44).contentShape(Rectangle())
            }
            .buttonStyle(.waylineRow).disabled(item.invalid || item.checking)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                if !inline && usable(exit) && (request.detach || exit != rule.exit) { apply(exit) }
            })
            if row.kind != .builtIn {
                Button { Task { await model.nodes.toggleFavorite(row.id) } } label: {
                    Image(systemName: favorite ? "star.fill" : "star").foregroundStyle(favorite ? Color.orange : theme.colors.muted)
                }.buttonStyle(.waylineIcon).disabled(!model.nodes.ready)
                    .accessibilityLabel(favorite ? String(localized: "取消收藏", table: "Rules") : String(localized: "收藏", table: "Rules"))
            }
            if !inline || selected {
                Image(systemName: "checkmark").foregroundStyle(theme.colors.accent).opacity(selected ? 1 : 0)
            }
        }
        .padding(.horizontal, 10)
        .background(selected ? theme.colors.accent.opacity(0.15) : theme.colors.card)
        .overlay(alignment: .bottom) { Divider().padding(.leading, 44) }
        .help([item.title, subtitle].joined(separator: " "))
    }

    @ViewBuilder private func icon(_ row: DNSOutlet, item: RuleOutlet, exit: PersonalRule.Exit) -> some View {
        if row.kind == .node {
            ServerRegionIcon(region: row.region, size: 23)
        } else {
            Image(systemName: row.kind == .chain ? "link" : exit == .direct ? "arrow.right" : exit == .reject ? "nosign" : item.symbol)
                .font(theme.fonts.settingSymbol)
                .foregroundStyle(exit == .direct ? theme.colors.success : exit == .reject ? theme.colors.error :
                                    row.kind == .group ? theme.colors.indigo : theme.colors.accent)
        }
    }

    private func description(_ row: DNSOutlet, item: RuleOutlet, exit: PersonalRule.Exit, transport: String?) -> String {
        if row.kind == .node {
            return [row.region.regionLabel, transport, row.source].compactMap { $0 }.joined(separator: " · ")
        }
        if row.kind == .group, !item.invalid, !item.checking {
            let selection = model.proxies
            if let group = selection.groups.first(where: { "group:" + $0.id == row.id }) {
                let current = selection.selected(group).map { group.displayName($0) }
                return [group.mode.localizedTitle, current].compactMap { $0 }.joined(separator: " · ")
            }
        }
        if case .personal(let id) = exit {
            if let chain = model.personal.value.chains.first(where: { $0.id == id }), let catalog = model.personal.catalog {
                let relays = chain.relays.compactMap { catalog.endpoint($0)?.name }.joined(separator: " / ")
                return [relays, catalog.endpoint(chain.exit)?.name].compactMap { $0 }.joined(separator: " → ")
            }
        }
        return item.detail
    }
}
