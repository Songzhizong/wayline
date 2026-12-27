import SwiftUI
import WaylineDomain
import WaylineApplication

struct RulesView: View {
    @Environment(\.wayline) private var theme
    @Bindable var model: OverviewModel
    @ViewState private var query = ""
    @ViewState private var filter = Filter.all
    @ViewState private var selected: UUID?
    @ViewState private var hovered: UUID?
    @ViewState private var dragging: UUID?
    @ViewState private var showDetail = false
    @ViewState private var conditionSheet: RuleConditionRequest?
    @ViewState private var removal: (rule: PersonalRule, condition: RuleCondition, name: String)?
    @FocusState private var searchFocused: Bool
    @FocusState private var listFocused: Bool
    @ViewState private var showHelp = false
    @ViewState private var sheet: RuleSheet?
    @ViewState private var clearing: PersonalRule?
    @ViewState private var removing: PersonalRule?
    @ViewState private var error: String?
    @ViewState private var dragScope = UUID()
    @ViewState private var drop: UUID?
    @Environment(\.waylineNotify) private var notify
    private enum Filter: String, CaseIterable { case all = "全部状态", enabled = "已启用", disabled = "已停用", issues = "有提示" }
    private var personal: PersonalModel { model.personal }
    private var rows: [PersonalRule] { personal.document == nil ? [] : personal.value.editableRules }
    @ViewState private var missingBundles = Set<UUID>()
    @Environment(\.scenePhase) private var phase
    private var sortable: Bool { query.isEmpty && filter == .all && !locked }
    private var locked: Bool { personal.busy || personal.failure != nil || personal.document == nil }

    private func warning(_ rule: PersonalRule) -> String? {
        if model.outlet(rule.exit).invalid { return String(localized: "出口失效。请核对来源、代理链和策略组选择。不能自动改走默认分流。", table: "Rules") }
        if missingBundles.contains(rule.id) { return String(localized: "应用包已移动、不可用或身份发生变化。请编辑规则并重新绑定。", table: "Rules") }
        guard let item = personal.coverage[rule.id],
              let earlier = rows.first(where: { $0.id == item.earlier }) else { return nil }
        if item.complete {
            return String(localized: "「\(earlier.name)」排在前面，已覆盖本条规则的全部条件。如需优先使用本条规则，请调整顺序。", table: "Rules")
        }
        return String(localized: "「\(earlier.name)」排在前面，会先匹配部分相同流量。如需优先使用本条规则，请调整顺序。", table: "Rules")
    }

    private func match(_ rule: PersonalRule) -> RuleSearch? {
        switch filter {
        case .enabled where !rule.enabled, .disabled where rule.enabled: return nil
        case .issues where warning(rule) == nil: return nil
        default: break
        }
        return RuleSearch(rule: rule, query: query, outlet: model.outlet(rule.exit))
    }

    private var ruleList: some View {
        let matches: [Entry] = rows.enumerated().compactMap { index, rule in
            match(rule).map { (index, rule, $0) }
        }
        let active = matches.first { $0.element.id == selected } ?? matches.first
        return VStack(alignment: .leading, spacing: 0) {
            if let failure = personal.failure, rows.isEmpty {
                WaylineErrorState(String(localized: "无法读取个人规则", table: "Rules"), detail: failure) { reloadButton }
            } else {
                if let failure = personal.failure ?? error {
                    WaylineNotice(failure, kind: .error) { reloadButton }.padding(theme.metrics.large)
                }
                GeometryReader { frame in
                    workspace(matches, active: active, width: frame.size.width)
                }
                footer.padding(.horizontal, theme.metrics.large).padding(.bottom, theme.metrics.large)
            }
        }
        .font(theme.fonts.body)
        .foregroundStyle(theme.colors.ink)
        .toolbar {
            WaylinePageHeader(title: Destination.rules.localizedTitle) { heading }
            ToolbarItem(placement: .primaryAction) {
                Button("添加规则", systemImage: "plus") { edit(PersonalRule()) }
                    .buttonStyle(.waylinePrimary).controlSize(.regular)
                    .keyboardShortcut("n").disabled(locked)
                    .padding(.trailing, 4)
            }
            .waylineIndependentToolbarItem()
        }
        .onChange(of: rows, initial: true) { _, _ in
            if let jump = model.ruleJump, rows.contains(where: { $0.id == jump }) {
                model.ruleJump = nil
                clearFilter()
                selected = jump
                showDetail = true
            } else if !rows.contains(where: { $0.id == selected }) {
                selected = rows.first?.id
            }
        }
        .task(id: phase == .active ? personal.value.ruleSet.revision : nil) {
            guard phase == .active else { return }
            let missing = await Self.unavailableBundles(in: rows)
            if !Task.isCancelled && missingBundles != missing { missingBundles = missing }
        }
        .onChange(of: personal.value.ruleSet.revision) { _, _ in dragScope = UUID(); drop = nil; dragging = nil }
    }

    var body: some View {
        ruleList
        .sheet(item: $sheet) { request in
            PersonalRuleEditor(model: model, request: request) { id in
                if let row = rows.first(where: { $0.id == id }), match(row) == nil { clearFilter() }
                selected = id
                showDetail = true
                error = nil
            }
        }
        .sheet(item: $conditionSheet) { request in
            RuleConditionEditor(model: model, request: request)
        }
        .alert(String(localized: "移除匹配条件？", table: "Rules"), isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { item in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                do { replace(try item.condition.replacing(in: item.rule, with: nil), old: item.rule) }
                catch { notify(sourceMessage(error), .error) }
            }.keyboardShortcut(nil)
        } message: { item in
            if item.rule.supportsQuickBlock {
                Text("从拦截名单移除「\(item.name)」。名单为空时不会拦截任何连接。", tableName: "Rules")
            } else {
                Text("从「\(item.rule.name)」移除「\(item.name)」。清空某类条件后，该类将不再限制匹配范围。", tableName: "Rules")
            }
        }
        .alert(String(localized: "清空拦截名单？", table: "Rules"), isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }),
               presenting: clearing) { row in
            Button("取消", role: .cancel) {}
            Button(String(localized: "清空名单", table: "Rules"), role: .destructive) {
                var next = row
                next.addresses = []
                replace(next, old: row)
            }.keyboardShortcut(nil)
        } message: { row in
            Text("将移除全部 \(row.addresses.count) 个地址，保留名单及其设置。空名单不会拦截任何连接。", tableName: "Rules")
        }
        .alert(String(localized: "删除个人规则？", table: "Rules"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { row in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                guard !row.supportsQuickBlock, rows.contains(row) else { return }
                save(rows.filter { $0.id != row.id })
            }.keyboardShortcut(nil)
        } message: { row in Text("删除「\(row.name)」后，相关流量将继续匹配后续规则。", tableName: "Rules") }
    }

    nonisolated private static func unavailableBundles(in rules: [PersonalRule]) async -> Set<UUID> {
        var missing = Set<UUID>()
        for rule in rules {
            if Task.isCancelled { break }
            if rule.bundlePaths?.contains(where: { !RuleApplications.available($0, id: rule.bundleIdentifiers?[$0]) }) == true {
                missing.insert(rule.id)
            }
        }
        return missing
    }

    private func clearFilter() { query = ""; filter = .all }
    private func edit(_ rule: PersonalRule, after: UUID? = nil, ports: Bool = false) {
        let revision = personal.value.ruleSet.revision
        if rule.supportsQuickBlock {
            conditionSheet = RuleConditionRequest(rule: rule, revision: revision, condition: .address(nil), draft: PersonalRule())
        } else {
            sheet = RuleSheet(rule: rule, revision: revision, after: after, editingPorts: ports)
        }
    }

    private var heading: some View {
        HStack(spacing: theme.metrics.small) {
            Toggle("启用个人规则", isOn: Binding(get: { !personal.paused }, set: { _ in personal.toggleRules() }))
                .waylineToolbarSwitch().disabled(locked || rows.isEmpty)
            if personal.paused { WaylineStatusBadge(.init(String(localized: "已暂停"), .warning), style: .inline, marker: .symbol) }
            Button { showHelp.toggle() } label: {
                Image(systemName: "questionmark.circle")
            }.buttonStyle(.waylineIcon).controlSize(.regular).accessibilityLabel(String(localized: "个人规则帮助", table: "Rules")).help(String(localized: "个人规则帮助", table: "Rules"))
                .popover(isPresented: $showHelp) {
                    WaylineHelpPopover(title: String(localized: "个人规则")) {
                        Text("启用的拦截名单优先匹配。普通规则从 1 开始，按顺序匹配，命中后停止。拖动左侧手柄可调整顺序，搜索或筛选时保留原序号。", tableName: "Rules")
                        Text("单击规则查看详情，右键选择「编辑规则…」进行编辑。按 ⌥↑ 或 ⌥↓ 调整优先级，右键可移至顶部或底部。搜索或筛选时请先清除条件再排序。", tableName: "Rules")
                        Text("未匹配的流量按「其他流量」设置分流。暂停个人规则时，这项设置适用于全部已接管的流量。", tableName: "Rules")
                    }
                }
        }
    }

    private typealias Entry = (offset: Int, element: PersonalRule, search: RuleSearch)

    private func workspace(_ matches: [Entry], active: Entry?, width: CGFloat) -> some View {
        let compact = width < 650
        let showList = !compact || !showDetail || active == nil
        return HStack(spacing: 0) {
            if showList {
                navigator(matches, active: active, compact: compact)
                    .frame(width: compact ? nil : min(320, max(260, width * 0.28)))
                if !compact { Divider() }
            }
            if let active, !compact || showDetail {
                VStack(alignment: .leading, spacing: 0) {
                    if compact {
                        Button("个人规则", systemImage: "chevron.left") { showDetail = false }
                            .buttonStyle(.waylineGhost).padding(.leading, theme.metrics.medium)
                    }
                    detail(active)
                }
            } else if !compact {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { shortcuts(active) }
    }

    private var reloadButton: some View {
        Button("重新读取") { error = nil; personal.reload() }
            .buttonStyle(.waylineSecondary).controlSize(.small).waylineLoading(personal.busy)
    }

    @ViewBuilder private var emptyState: some View {
        if personal.document == nil {
            WaylineLoadingState(String(localized: "正在读取个人规则…", table: "Rules"), delayed: true)
        } else {
            WaylineEmptyState(title: String(localized: "没有匹配的规则", table: "Rules"), detail: String(localized: "尝试其他关键词或状态。", table: "Rules"), reset: .init { clearFilter() })
        }
    }

    private func detail(_ entry: Entry) -> some View {
        let row = entry.element
        return RuleDetail(model: model, rule: row, search: entry.search, priority: entry.offset, warning: warning(row),
                          edit: { edit(row) }, ports: { edit(row, ports: true) },
                          change: { condition in
            do {
                conditionSheet = try RuleConditionRequest(rule: row, revision: personal.value.ruleSet.revision,
                                                          condition: condition, draft: condition.draft(in: row))
            } catch { notify(sourceMessage(error), .error) }
        }, remove: { condition, name in
            removal = (row, condition, name)
        }, choose: { exit in
            var next = row
            next.exit = exit
            replace(next, old: row)
        }) {
            actions(entry, includeEdit: false)
        }.id(row.id).disabled(locked)
    }

    private func shortcuts(_ active: Entry?) -> some View {
        ZStack {
            Button(String(localized: "搜索规则", table: "Rules")) {
                showDetail = false
                Task { @MainActor in searchFocused = true }
            }.keyboardShortcut("f")
            if let active, !active.element.supportsQuickBlock, !searchFocused, !locked {
                let row = active.element
                Button(String(localized: "上移规则", table: "Rules")) { move(row.id, .previous) }.keyboardShortcut(.upArrow, modifiers: .option)
                    .disabled(!sortable || active.offset == 1)
                Button(String(localized: "下移规则", table: "Rules")) { move(row.id, .next) }.keyboardShortcut(.downArrow, modifiers: .option)
                    .disabled(!sortable || active.offset == rows.count - 1)
                Button("复制规则") { edit(row.copy(), after: row.id) }.keyboardShortcut("d")
            }
        }.frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }

    private func navigator(_ matches: [Entry], active: Entry?, compact: Bool) -> some View {
        let ids = matches.map(\.element.id)
        return VStack(spacing: theme.metrics.small) {
            HStack(spacing: theme.metrics.small) {
                WaylineSearchField(title: String(localized: "搜索规则", table: "Rules"), query: $query, focus: $searchFocused)
                    .onSubmit {
                        if let active { select(active.element.id, compact: compact) }
                    }
                WaylineCountBadge(matches.count, inline: true, suffix: matches.count == 1
                                  ? String(localized: " 条规则", table: "Rules") : String(localized: " 条", table: "Rules"))
                Menu {
                    Picker(String(localized: "规则状态", table: "Rules"), selection: $filter) {
                        ForEach(Filter.allCases, id: \.self) { Text($0.localizedTitle).tag($0) }
                    }.pickerStyle(.inline)
                } label: {
                    Image(systemName: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                        .foregroundStyle(filter == .all ? theme.colors.ink : theme.colors.accent)
                }.menuStyle(.button).buttonStyle(.waylineIcon).menuIndicator(.hidden)
                    .accessibilityLabel(String(localized: "规则状态 · ", table: "Rules") + filter.localizedTitle).help(filter.localizedTitle)
            }.padding(.top, theme.metrics.medium).padding(.horizontal, theme.metrics.large)
            if !matches.isEmpty && filter != .all {
                HStack {
                    Text(filter.localizedTitle)
                    Spacer()
                    WaylineClearFilters(reset: clearFilter)
                }.font(theme.fonts.compactBody).padding(.horizontal, theme.metrics.large)
            }
            if matches.isEmpty {
                if compact { emptyState }
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    WaylineScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(matches, id: \.element.id) { entry in
                                record(entry, chosen: active?.element.id == entry.element.id, compact: compact)
                                    .padding(.bottom, entry.element.supportsQuickBlock && matches.count > 1 ? 4 : 0)
                                    .id(entry.element.id)
                            }
                        }.padding(.horizontal, theme.metrics.medium)
                    }
                    .focusable().focused($listFocused).focusEffectDisabled()
                    .onKeyPress(keys: [.upArrow, .downArrow, .return]) { key in
                        guard let active, !locked else { return .ignored }
                        if key.key == .return {
                            if compact { showDetail = true } else { edit(active.element) }
                        } else if key.modifiers.contains(.option) {
                            move(active.element.id, key.key == .upArrow ? .previous : .next)
                        } else if let index = ids.firstIndex(of: active.element.id) {
                            let next = index + (key.key == .upArrow ? -1 : 1)
                            if ids.indices.contains(next) { selected = ids[next] }
                        }
                        return .handled
                    }
                    .onChange(of: active?.offset, initial: true) { _, _ in
                        if let id = active?.element.id { proxy.scrollTo(id) }
                    }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func select(_ id: UUID, compact: Bool) {
        selected = id
        searchFocused = false
        listFocused = !compact
        showDetail = compact
    }

    @ViewBuilder private func actions(_ entry: Entry, includeEdit: Bool) -> some View {
        let row = entry.element
        if row.supportsQuickBlock {
            Button(RuleCondition.address(nil).title) { edit(row) }
            Divider()
            Button(String(localized: "清空名单…", table: "Rules"), role: .destructive) { clearing = row }
                .disabled(row.addresses.isEmpty)
        } else {
            if includeEdit { Button(String(localized: "编辑规则…", table: "Rules")) { edit(row) } }
            Button(String(localized: "复制规则…", table: "Rules")) { edit(row.copy(), after: row.id) }
            Divider()
            let atTop = entry.offset == 1
            let atBottom = entry.offset == rows.count - 1
            Button(String(localized: "移至顶部", table: "Rules")) { move(row.id, .first) }.disabled(!sortable || atTop)
            Button("上移") { move(row.id, .previous) }.disabled(!sortable || atTop)
            Button("下移") { move(row.id, .next) }.disabled(!sortable || atBottom)
            Button(String(localized: "移至底部", table: "Rules")) { move(row.id, .last) }.disabled(!sortable || atBottom)
            Divider()
            Button(String(localized: "删除规则…", table: "Rules"), role: .destructive) { removing = row }
        }
    }

    @ViewBuilder private func record(_ entry: Entry, chosen: Bool, compact: Bool) -> some View {
        let row = entry.element
        let outlet = model.outlet(row.exit)
        let issue = warning(row)
        let below = drop == row.id && (rows.firstIndex { $0.id == dragging } ?? entry.offset) < entry.offset
        let content = HStack(spacing: 5) {
            HStack(spacing: 5) {
                if row.supportsQuickBlock {
                    let hint = String(localized: "内置规则，优先匹配", table: "Rules")
                    Image(systemName: "lock.fill").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        .frame(width: 24).help(hint).accessibilityLabel(hint)
                } else {
                    Text(String(entry.offset)).monospacedDigit().foregroundStyle(theme.colors.muted)
                        .font(theme.fonts.compactBody).frame(minWidth: 24)
                        .opacity(sortable && hovered == row.id ? 0 : 1)
                        .overlay { handle(row) }
                }
                RuleGlyph(row).icon(size: 26).padding(.trailing, 3)
                    .opacity(row.enabled ? 1 : 0.55)
                VStack(alignment: .leading, spacing: 4) {
                    entry.search.text(row.name).font(theme.fonts.secondaryNavigation).help(row.name)
                    if let subtitle = entry.search.subtitle {
                        Text(subtitle).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    } else if row.supportsQuickBlock {
                        Text(row.addressCountTitle).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    } else {
                        HStack(spacing: 3) {
                            if outlet.visibleRegion == nil {
                                Image(systemName: "arrow.up.right").font(theme.fonts.caption)
                            }
                            HStack(spacing: 5) {
                                if let region = outlet.visibleRegion { ServerRegionIcon(region: region, size: 14) }
                                entry.search.text(outlet.displayTitle)
                            }.font(theme.fonts.caption)
                        }.foregroundStyle(theme.colors.muted).help(outlet.title)
                    }
                }.lineLimit(1).truncationMode(.middle).opacity(row.enabled ? 1 : 0.55)
                Spacer(minLength: 0)
                if let issue {
                    Image(systemName: "exclamationmark.triangle.fill").font(theme.fonts.caption).foregroundStyle(theme.colors.warning)
                        .help(issue).accessibilityLabel(issue)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { select(row.id, compact: compact) }
            Toggle(String(localized: "启用 ") + row.name, isOn: Binding(get: { row.enabled }, set: { flag in
                var next = row
                next.enabled = flag
                replace(next, old: row, selectAfterSave: false)
            })).waylineSwitch(.compact).labelsHidden()
        }
        .padding(.horizontal, theme.metrics.small)
        .frame(minHeight: theme.metrics.rowHeight)
        .waylineListRow(selected: chosen, radius: theme.metrics.fieldRadius)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = row.id } else if hovered == row.id { hovered = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityAction { select(row.id, compact: compact) }
        .contextMenu { actions(entry, includeEdit: true) }
        .disabled(locked)
        if row.supportsQuickBlock {
            content
        } else {
            content
                .overlay(alignment: below ? .bottom : .top) {
                    if drop == row.id, dragging != row.id { theme.colors.accent.frame(height: 2) }
                }
                .dropDestination(for: String.self) { values, _ in
                    defer { dragging = nil; drop = nil }
                    guard values == [dragScope.uuidString], let dragging, sortable, dragging != row.id else { return false }
                    move(dragging, .target(row.id))
                    return true
                } isTargeted: { inside in
                    if inside && sortable && dragging != nil { drop = row.id }
                    else if drop == row.id { drop = nil }
                }
        }
    }

    @ViewBuilder private func handle(_ row: PersonalRule) -> some View {
        if sortable {
            HStack(spacing: 2) {
                ForEach(0..<2) { _ in
                    VStack(spacing: 2) {
                        ForEach(0..<3) { _ in Circle().frame(width: 3, height: 3) }
                    }
                }
            }.foregroundStyle(theme.colors.muted).opacity(hovered == row.id ? 1 : 0)
                .frame(width: 17, height: 38).contentShape(Rectangle())
                .help(String(localized: "拖动排序，或按 ⌥↑ / ⌥↓", table: "Rules"))
                .accessibilityElement().accessibilityLabel(String(localized: "调整顺序，") + row.name)
                .accessibilityAction(named: String(localized: "上移")) { move(row.id, .previous) }
                .accessibilityAction(named: String(localized: "下移")) { move(row.id, .next) }
                .onDrag {
                    dragging = row.id
                    dragScope = UUID()
                    return NSItemProvider(object: dragScope.uuidString as NSString)
                }
        } else {
            Color.clear.frame(width: 17, height: 38).help(String(localized: "清除搜索与筛选后可排序", table: "Rules"))
        }
    }

    private func move(_ id: UUID, _ direction: RuleMove) {
        guard sortable, let next = direction.apply(to: rows, id: id) else { return }
        selected = id
        save(next)
    }

    private var footer: some View {
        Menu {
            Picker("默认代理模式", selection: $model.mode) {
                ForEach(RoutingMode.allCases, id: \.self) { mode in
                    Text(mode.localizedTitle).tag(mode).disabled(mode == .rule && model.profile.isEmpty)
                }
            }.pickerStyle(.inline)
            Divider()
            ConfigurationOptions(title: String(localized: "当前配置"), choices: model.choices, selection: $model.profile,
                                 reset: "", label: { model.label($0) })
            if model.mode == .global { GlobalExitMenu(model: model) }
        } label: {
            HStack(spacing: theme.metrics.medium) {
                WaylineSectionIcon.groups
                Text("其他流量").font(theme.fonts.section).fixedSize()
                if !personal.paused && !rows.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        Text("未命中个人规则时使用", tableName: "Rules")
                            .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }.layoutPriority(-1)
                }
                Spacer(minLength: 0)
                WaylinePickerLabel(style: .inline) {
                    if model.mode == .global {
                        let route = model.global
                        let label = route.result.memberLabel(personal: model.personal, title: String(localized: "全局 · ", table: "Rules") + route.label)
                        if label.region == nil {
                            Image(systemName: route.result.usable ? "square.3.layers.3d" : "exclamationmark.triangle")
                                .foregroundStyle(route.result.usable ? theme.colors.accent : theme.colors.warning)
                        }
                        label.font(theme.fonts.label)
                    } else {
                        Image(systemName: "square.3.layers.3d").foregroundStyle(theme.colors.accent)
                        Text(fallback).font(theme.fonts.label)
                    }
                }
            }.padding(.horizontal, theme.metrics.large).frame(height: theme.metrics.rowHeight)
                .waylineCardSurface(.compact)
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel(String(localized: "其他流量 · ", table: "Rules") + fallback)
    }

    private var fallback: String {
        switch model.rulePlan.tail {
        case .configuration: String(localized: "规则 · ", table: "Rules") + model.label(model.profile)
        case .global: String(localized: "全局 · ", table: "Rules") + model.global.label
        case .direct: String(localized: "直连")
        }
    }

    private func replace(_ row: PersonalRule, old: PersonalRule, selectAfterSave: Bool = true) {
        guard let index = rows.firstIndex(of: old) else { return }
        if row.enabled && model.outlet(row.exit).invalid { notify(String(localized: "请先修复失效出口。", table: "Rules"), .error); return }
        var next = rows
        next[index] = row
        save(next)
        if selectAfterSave { selected = row.id }
    }

    private func save(_ rows: [PersonalRule]) {
        let revision = personal.value.ruleSet.revision
        Task {
            do { try await personal.saveRules(rows, revision: revision); error = nil }
            catch { self.error = sourceMessage(error) }
        }
    }
}
