import SwiftUI
import WaylineDomain
import WaylineApplication

extension OverviewModel {
    var ruleFailure: ConfigurationComposer.RuleFailure? {
        guard case .personal(let failure) = compositionIssue else { return nil }
        return failure
    }

    func ruleFailure(for row: PersonalRule, owner: PersonalRule? = nil) -> ConfigurationComposer.RuleFailure? {
        guard let failure = ruleFailure else { return nil }
        if failure.id == row.id || row.isGroup && row.members.contains(where: { $0.id == failure.id }) {
            return failure
        }
        if failure.isOutlet, owner?.id == failure.id { return failure }
        return nil
    }
}

struct RulesView: View {
    @ViewState private var resource: PersonalSheet?
    @Environment(\.wayline) private var theme
    @Bindable var model: OverviewModel
    let compactToolbar: Bool
    let navigate: (Destination) -> Void
    @ViewState private var verification: VerificationRequest?
    @ViewState private var query = ""
    @ViewState private var searching = false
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
    private struct LibraryRequest: Identifiable {
        let id = UUID()
        var group: UUID?
        var inspect: String?
    }
    @ViewState private var libraryRequest: LibraryRequest?
    @ViewState private var sheet: RuleSheet?
    @ViewState private var clearing: PersonalRule?
    @ViewState private var expanded = Set<UUID>()
    @ViewState private var dissolving: PersonalRule?
    @ViewState private var removing: PersonalRule?
    @ViewState private var error: String?
    @ViewState private var dragScope = UUID()
    @ViewState private var drop: UUID?
    @Environment(\.waylineNotify) private var notify
    private enum Filter: String, CaseIterable {
        case all = "全部状态", enabled = "已启用", disabled = "已停用", issues = "有提示"
        case hit = "已命中", missed = "未命中"
    }
    private var personal: PersonalModel { model.personal }
    private var rows: [PersonalRule] { personal.document == nil ? [] : personal.value.editableRules }
    @ViewState private var missingBundles = Set<UUID>()
    @Environment(\.scenePhase) private var phase
    @ViewState private var readings = [UUID: RuleHits]()
    @ViewState private var loadedRevision: UUID?
    @ViewState private var refreshID = UUID()

    private var hitRevision: UUID? {
        guard !personal.paused, !locked, model.ruleFailure == nil else { return nil }
        if let local = model.local { return local.verifiedRevision }
        return personal.snapshotRevision
    }

    private struct HitRequest: Equatable {
        let revision: UUID?
        let refresh: UUID
    }

    private func loadHits(_ request: HitRequest) async {
        guard let revision = request.revision else {
            readings = [:]
            loadedRevision = nil
            return
        }
        var values: [UUID: RuleHits]
        if let local = model.local {
            values = (try? await local.engine.ruleStatistics(revision: revision)) ?? [:]
        } else {
            // Isolated preview only. Never supplement missing live measurements.
            values = [:]
            let sample: [UInt64] = [128, 1286, 0, 52, 12480]
            for (index, row) in rows.resolvedRules.filter({ !$0.isEmptyBlocklist }).enumerated() where row.participatesInRouting {
                values[row.id] = RuleHits(count: sample[index % sample.count], latest: .now.addingTimeInterval(-180))
            }
        }
        guard !Task.isCancelled, revision == hitRevision, request.refresh == refreshID else { return }
        for group in rows where group.isGroup {
            values[group.id] = RuleHits(group: group, readings: values)
        }
        readings = values
        loadedRevision = revision
    }

    private func summary(_ entry: Entry) -> RuleHitSummary {
        let rule = entry.element
        let reason: String?
        if personal.paused { reason = String(localized: "分流规则已暂停", table: "Rules") }
        else if entry.parent?.enabled == false { reason = String(localized: "规则组已停用", table: "Rules") }
        else if !rule.enabled { reason = String(localized: "已停用") }
        else if rule.isEmptyBlocklist { reason = String(localized: "暂无拦截地址", table: "Rules") }
        else if rule.isGroup && !rule.members.contains(where: \.participatesInRouting) {
            reason = String(localized: "无有效成员", table: "Rules")
        } else if let local = model.local, local.status == nil { reason = String(localized: "内核未运行", table: "Rules") }
        else if hitRevision == nil { reason = String(localized: "配置未应用", table: "Rules") }
        else { reason = nil }
        return RuleHitSummary(reading: entry.reading, reason: reason, group: rule.isGroup)
    }

    private var sortable: Bool { query.isEmpty && filter == .all && !locked }
    private var locked: Bool { personal.busy || personal.failure != nil || personal.document == nil }

    private func warning(_ rule: PersonalRule, owner: PersonalRule? = nil) -> String? {
        if let failure = model.ruleFailure(for: rule, owner: owner) { return failure.message }
        if model.outlet(rule.exit).invalid { return String(localized: "出口失效。请核对来源、代理链和策略组选择。不能自动改走默认分流。", table: "Rules") }
        if rule.missingServiceData {
            let ids = (rule.serviceIDs ?? []).filter { !personal.value.services.contains($0) }
            return String(localized: "缺少服务数据 · \(ids.joined(separator: "、"))", table: "Rules")
        }
        if missingBundles.contains(rule.id) { return String(localized: "应用包已移动、不可用或身份发生变化。请编辑规则并重新绑定。", table: "Rules") }
        guard let item = personal.coverage[rule.id],
              let earlier = rows.rule(id: item.earlier) else { return nil }
        if item.complete {
            return String(localized: "「\(earlier.name)」排在前面，已覆盖本条规则的全部条件。如需优先使用本条规则，请调整顺序。", table: "Rules")
        }
        return String(localized: "「\(earlier.name)」排在前面，会先匹配部分相同流量。如需优先使用本条规则，请调整顺序。", table: "Rules")
    }

    private func match(_ rule: PersonalRule, parent: PersonalRule? = nil, reading: RuleHits?) -> RuleSearch? {
        let enabled = rule.enabled && parent?.enabled != false
        switch filter {
        case .enabled where !enabled, .disabled where enabled: return nil
        case .hit where reading?.count ?? 0 == 0, .missed where reading?.count != 0: return nil
        case .issues where warning(rule, owner: parent) == nil: return nil
        default: break
        }
        return RuleSearch(rule: rule, query: query, services: personal.value.services, outlet: model.outlet(rule.exit))
    }

    private var filtering: Bool { !query.isEmpty || filter != .all }

    private var entries: [Entry] {
        let current = loadedRevision != nil && loadedRevision == hitRevision ? readings : [:]
        var result = [Entry]()
        for (index, rule) in rows.enumerated() {
            let search = match(rule, reading: current[rule.id])
            var children = [Entry]()
            if rule.isGroup && (expanded.contains(rule.id) || filtering) {
                for member in rule.members {
                    if let hit = match(member, parent: rule, reading: current[member.id]) {
                        children.append(Entry(offset: index, element: member, reading: current[member.id], search: hit, parent: rule))
                    }
                }
            }
            if let search {
                result.append(Entry(offset: index, element: rule, reading: current[rule.id], search: search, parent: nil))
            } else if !children.isEmpty, let context = RuleSearch(rule: rule, query: "", outlet: model.outlet(rule.exit)) {
                result.append(Entry(offset: index, element: rule, reading: current[rule.id], search: context, parent: nil, contextOnly: true))
            }
            result += children
        }
        return result
    }

    @ViewBuilder private func repair(_ failure: ConfigurationComposer.RuleFailure, row: PersonalRule) -> some View {
        switch failure.reason {
        case .group(let key, _, .selection):
            Button(String(localized: "重新选择成员", table: "Rules")) {
                model.proxyJump = key
                navigate(.proxies)
            }
        case .group(let key, _, _) where personal.value.groups.contains(where: { PersonalLibrary.key($0.id) == key }):
            Button(String(localized: "编辑策略组", table: "Rules")) {
                guard let index = personal.value.groups.firstIndex(where: { PersonalLibrary.key($0.id) == key }) else { return }
                reveal(row.id)
                resource = PersonalSheet(action: .edit(.groups, index), revision: personal.value.revision)
            }
        case .chain(let id, _, _):
            Button(String(localized: "编辑代理链", table: "Rules")) {
                guard let chain = personal.value.chains.first(where: { $0.id == id }) else { return }
                reveal(row.id)
                resource = PersonalSheet(action: .chain(chain), revision: personal.value.revision)
            }
        case .condition, .services:
            Button(String(localized: "编辑规则", table: "Rules")) { reveal(row.id); edit(row) }
        default:
            RuleExitMenu(model: model, rule: row) { next in
                reveal(row.id)
                setExit(next, for: row)
            }
        }
    }

    private var ruleList: some View {
        let matches = entries
        let active = matches.first { $0.element.id == selected } ?? matches.first { !$0.contextOnly }
        return VStack(alignment: .leading, spacing: 0) {
            if let failure = personal.failure, rows.isEmpty {
                WaylineErrorState(String(localized: "无法读取分流规则", table: "Rules"), detail: failure) { reloadButton }
            } else {
                if let failure = model.ruleFailure, let row = rows.rule(id: failure.id) {
                    WaylineNotice(failure.message, kind: .error) {
                        HStack(spacing: theme.metrics.small) {
                            Button("定位分流规则") { reveal(row.id) }
                            repair(failure, row: row).disabled(locked)
                        }
                    }
                    .buttonStyle(.waylineGhost).controlSize(.small)
                    .padding(.horizontal, theme.metrics.large).padding(.top, theme.metrics.small)
                }
                if let failure = personal.failure ?? error {
                    WaylineNotice(failure, kind: .error) { reloadButton }.padding(theme.metrics.large)
                }
                GeometryReader { frame in
                    workspace(matches, active: active, width: frame.size.width)
                }
                OtherTrafficMenu(model: model).padding(.horizontal, theme.metrics.large).padding(.bottom, theme.metrics.large)
            }
        }
        .font(theme.fonts.body)
        .foregroundStyle(theme.colors.ink)
        .toolbar {
            WaylinePageHeader(page: .rules) { heading }
            ToolbarItem(placement: .primaryAction) {
                let title = String(localized: "服务库", table: "Rules")
                Button {
                    libraryRequest = LibraryRequest()
                } label: {
                    if compactToolbar {
                        Label(title, systemImage: "square.stack.3d.up").labelStyle(.iconOnly)
                    } else {
                        Label(title, systemImage: "square.stack.3d.up")
                    }
                }
                .buttonStyle(.waylineSecondary).controlSize(.regular).help(title)
                .disabled(locked)
                .padding(.trailing, theme.metrics.toolbarActionSpacing)
            }
            .waylineIndependentToolbarItem()
            ToolbarItem(placement: .primaryAction) {
                Button(String(localized: "新建规则组", table: "Rules"), systemImage: "folder.badge.plus") {
                    var group = PersonalRule()
                    group.members = []
                    edit(group)
                }.buttonStyle(.waylineSecondary).controlSize(.regular).disabled(locked)
                    .padding(.trailing, theme.metrics.toolbarActionSpacing)
            }
            .waylineIndependentToolbarItem()
            ToolbarItem(placement: .primaryAction) {
                Button(String(localized: "新建独立规则", table: "Rules"), systemImage: "plus") { edit(PersonalRule()) }
                    .buttonStyle(.waylinePrimary).controlSize(.regular)
                    .keyboardShortcut("n").disabled(locked)
                    .padding(.trailing, 4)
            }
            .waylineIndependentToolbarItem()
        }
        .onChange(of: rows, initial: true) { _, updated in
            if let selected, updated.rule(id: selected) == nil { self.selected = updated.first?.id }
            jumpIfNeeded()
        }
        .onChange(of: model.verificationJump?.id) { jumpIfNeeded() }
        .onChange(of: model.serviceJump, initial: true) { _, id in
            guard let id else { return }
            model.serviceJump = nil
            libraryRequest = LibraryRequest(inspect: id)
        }
        .onChange(of: model.ruleJump) { jumpIfNeeded() }
        .onChange(of: query) { selectMatchingMember() }
        .onChange(of: filter) { selectMatchingMember() }
        .task(id: phase == .active ? personal.value.ruleSet.revision : nil) {
            guard phase == .active else { return }
            let missing = await Self.unavailableBundles(in: rows.resolvedRules)
            if !Task.isCancelled && missingBundles != missing { missingBundles = missing }
        }
        .onChange(of: personal.value.ruleSet.revision) { _, _ in dragScope = UUID(); drop = nil; dragging = nil }
    }

    var body: some View {
        let request = HitRequest(revision: phase == .background ? nil : hitRevision, refresh: refreshID)
        ruleList
        .task(id: request) { await loadHits(request) }
        .sheet(item: $verification) { request in
            VerificationDialog(model: model, request: request, missing: missingBundles) { action in
                verification = nil
                switch action {
                case .locate(let id): reveal(id)
                case .edit(let id):
                    guard let row = rows.rule(id: id), !locked else { return }
                    reveal(id)
                    edit(row)
                case .overview: navigate(.overview)
                case .settings: navigate(.settings)
                case .wait: break
                case .connection(let id): model.connectionJump = id; navigate(.connections)
                case .proxy(let key): model.proxyJump = key; navigate(.proxies)
                }
            }
        }
        .sheet(item: $resource) { request in
            PersonalDialog(model: personal, sheet: request) { _ in }
        }
        .sheet(item: $libraryRequest) { request in
            ServiceLibrary(model: model, group: request.group, inspect: request.inspect, reveal: reveal)
        }
        .sheet(item: $sheet) { request in
            if request.rule.isGroup {
                RuleGroupEditor(model: model, request: request, completed: reveal)
            } else {
                PersonalRuleEditor(model: model, request: request, completed: reveal)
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
            if case .exclusion = item.condition {
                Text("移除后，关联服务可再次匹配此范围。", tableName: "Rules")
            } else if item.rule.supportsQuickBlock {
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
        .alert(String(localized: "解散规则组？", table: "Rules"), isPresented: Binding(get: { dissolving != nil }, set: { if !$0 { dissolving = nil } }),
               presenting: dissolving) { group in
            Button("取消", role: .cancel) {}
            Button(String(localized: "解散规则组", table: "Rules")) {
                guard rows.contains(personal.value.services.resolving(group)) else { return }
                update(select: group.members.first?.id) { try $0.dissolveGroup(group.id) }
            }
        } message: { group in
            Text("「\(group.name)」的成员将原地变为独立规则，保留组出口。组已停用时，所有成员保持停用。", tableName: "Rules")
        }
        .alert(removing?.isGroup == true ? String(localized: "删除规则组及全部成员？", table: "Rules") : String(localized: "删除分流规则？", table: "Rules"),
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { row in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                guard !row.supportsQuickBlock, rows.rule(id: row.id) == personal.value.services.resolving(row) else { return }
                update(select: rows.parent(of: row.id)?.id) { try $0.removeRule(row.id) }
            }.keyboardShortcut(nil)
        } message: { row in
            if row.isGroup {
                Text("将删除「\(row.name)」及其中的 \(row.memberCount) 条规则。要保留成员，请选择解散规则组。", tableName: "Rules")
            } else {
                Text("删除「\(row.name)」后，相关流量将继续匹配后续规则。", tableName: "Rules")
            }
        }
    }

    private func selectMatchingMember() {
        guard filtering, let selected else { return }
        let results = entries
        guard results.contains(where: { $0.contextOnly && $0.element.id == selected }),
              let hit = results.first(where: { $0.parent?.id == selected }) else { return }
        self.selected = hit.element.id
        expanded.insert(selected)
    }

    private func jumpIfNeeded() {
        if let request = model.verificationJump, rows.rule(id: request.id) != nil {
            model.verificationJump = nil
            reveal(request.id)
            verification = request
            return
        }
        guard let id = model.ruleJump, rows.rule(id: id) != nil else { return }
        model.ruleJump = nil
        reveal(id)
    }

    private func reveal(_ id: UUID) {
        if let parent = rows.parent(of: id) { expanded.insert(parent.id) }
        if !entries.contains(where: { $0.element.id == id }) { clearFilter() }
        selected = id
        showDetail = true
        error = nil
    }

    nonisolated static func unavailableBundles(in rules: [PersonalRule]) async -> Set<UUID> {
        var missing = Set<UUID>()
        for rule in rules {
            if Task.isCancelled { break }
            if rule.bundlePaths?.contains(where: { !RuleApplications.available($0, id: rule.bundleIdentifiers?[$0]) }) == true {
                missing.insert(rule.id)
            }
        }
        return missing
    }

    private func clearFilter() {
        searching = false
        query = ""
        filter = .all
    }
    private func edit(_ rule: PersonalRule, after: UUID? = nil, ports: Bool = false, in group: PersonalRule? = nil) {
        let revision = personal.value.ruleSet.revision
        if rule.supportsQuickBlock {
            conditionSheet = RuleConditionRequest(rule: rule, revision: revision, condition: .address(nil), draft: PersonalRule())
        } else {
            let owner = group ?? rows.parent(of: after ?? rule.id)
            var draft = rule
            if let owner { draft.exit = owner.exit }
            sheet = RuleSheet(rule: draft, revision: revision, after: after, editingPorts: ports, parent: owner)
        }
    }

    private var heading: some View {
        HStack(spacing: theme.metrics.small) {
            Toggle("启用分流规则", isOn: Binding(get: { !personal.paused }, set: { _ in personal.toggleRules() }))
                .waylineToolbarSwitch().disabled(locked || rows.isEmpty)
            if personal.paused { WaylineStatusBadge(.init(String(localized: "已暂停"), .warning), style: .inline, marker: .symbol) }
            Button { showHelp.toggle() } label: {
                Image(systemName: "questionmark.circle")
            }.buttonStyle(.waylineIcon).controlSize(.regular).accessibilityLabel(String(localized: "分流规则帮助", table: "Rules")).help(String(localized: "分流规则帮助", table: "Rules"))
                .popover(isPresented: $showHelp) {
                    WaylineHelpPopover(title: String(localized: "分流规则")) {
                        Text("拦截名单优先。独立规则和规则组从 1 开始按顺序匹配，命中后停止。组内规则共用组出口，可分别启停。", tableName: "Rules")
                        Text("单击规则查看详情，右键选择「编辑规则…」进行编辑。按 ⌥↑ 或 ⌥↓ 调整优先级，右键可移至顶部或底部。搜索或筛选时请先清除条件再排序。", tableName: "Rules")
                        Text("未命中规则或命中「跟随默认分流」时，按「其他流量」分流。暂停规则后，全部已接管流量都按此设置分流。", tableName: "Rules")
                    }
                }
        }
    }

    private struct Entry {
        let offset: Int
        let element: PersonalRule
        let reading: RuleHits?
        let search: RuleSearch
        let parent: PersonalRule?
        var contextOnly = false
    }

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
                        Button("分流规则", systemImage: "chevron.left") { showDetail = false }
                            .buttonStyle(.waylineGhost).padding(.leading, theme.metrics.medium)
                    }
                    detail(active)
                }
            } else if !compact {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { shortcuts(active).id(active?.element.id) }
    }

    private var reloadButton: some View {
        Button("重新读取") { error = nil; personal.reload() }
            .buttonStyle(.waylineSecondary).controlSize(.small).waylineLoading(personal.busy)
    }

    @ViewBuilder private var emptyState: some View {
        if personal.document == nil {
            WaylineLoadingState(String(localized: "正在读取分流规则…", table: "Rules"), delayed: true)
        } else {
            WaylineEmptyState(title: String(localized: "没有匹配的规则", table: "Rules"), detail: String(localized: "尝试其他关键词或状态。", table: "Rules"), reset: .init { clearFilter() })
        }
    }

    @ViewBuilder private func detail(_ entry: Entry) -> some View {
        let row = entry.element
        if row.isGroup {
            RuleGroupDetail(model: model, group: row, priority: entry.offset, hits: summary(entry), search: entry.search,
                            verify: { verification = .init(id: row.id) }, edit: { edit(row) }, choose: { setExit($0, for: row) },
                            add: { edit(PersonalRule(), in: row) }, services: { libraryRequest = LibraryRequest(group: row.id) }, select: reveal) {
                actions(entry, includeEdit: false)
            }.id(row.id).disabled(locked)
        } else {
            memberDetail(entry)
        }
    }

    private func setExit(_ exit: PersonalRule.Exit, for row: PersonalRule) {
        var next = row
        next.exit = exit
        replace(next, old: row)
    }

    private func memberDetail(_ entry: Entry) -> some View {
        let row = entry.element
        let showOwner: (() -> Void)? = entry.parent.map { owner in { reveal(owner.id) } }
        return RuleDetail(model: model, rule: row, search: entry.search, priority: entry.offset, hits: summary(entry),
                          owner: entry.parent, showOwner: showOwner, warning: warning(row, owner: entry.parent),
                          verify: { verification = .init(id: row.id) }, edit: { edit(row) }, ports: { edit(row, ports: true) },
                          change: { condition in
            do {
                conditionSheet = try RuleConditionRequest(rule: row, revision: personal.value.ruleSet.revision,
                                                          condition: condition, draft: condition.draft(in: row))
            } catch { notify(sourceMessage(error), .error) }
        }, remove: { condition, name in
            removal = (row, condition, name)
        }, choose: { setExit($0, for: row) }) {
            actions(entry, includeEdit: false)
        }.id(row.id).disabled(locked)
    }

    private func startSearch() {
        showDetail = false
        searching = true
        Task { @MainActor in searchFocused = true }
    }

    private func shortcuts(_ active: Entry?) -> some View {
        ZStack {
            Button(String(localized: "搜索规则", table: "Rules"), action: startSearch).keyboardShortcut("f")
            if let active, !active.element.supportsQuickBlock, !searchFocused, !locked {
                let row = active.element
                Button(String(localized: "上移规则", table: "Rules")) { move(selected ?? row.id, .previous) }.keyboardShortcut(.upArrow, modifiers: .option)
                    .disabled(!sortable || atStart(active))
                Button(String(localized: "下移规则", table: "Rules")) { move(selected ?? row.id, .next) }.keyboardShortcut(.downArrow, modifiers: .option)
                    .disabled(!sortable || atEnd(active))
                if !row.isGroup {
                    Button("复制规则") { edit(row.copy(), after: row.id) }.keyboardShortcut("d")
                }
            }
        }.frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }

    // Keep the native field editor at its final size while the search bar opens.
    private struct SearchReveal: ViewModifier {
        @Environment(\.wayline) private var theme
        let width: CGFloat

        func body(content: Content) -> some View {
            content.mask {
                Rectangle()
                    .padding(-theme.metrics.fieldRingWidth)
                    .scaleEffect(x: width, y: 1, anchor: .trailing)
            }
        }
    }

    private func ruleToolbar(count: Int, active: Entry?, compact: Bool) -> some View {
        let title = String(localized: "搜索规则", table: "Rules")
        return ZStack(alignment: .trailing) {
            if searching {
                WaylineSearchField(title: title, query: Binding(get: { query }, set: {
                    guard query != $0 else { return }
                    query = $0
                    if query.isEmpty { searchFocused = true }
                }), focus: $searchFocused)
                .onSubmit {
                    if let active { select(active.element.id, compact: compact) }
                }
                .onChange(of: searchFocused) {
                    if !searchFocused && query.isEmpty { searching = false }
                }
                .transition(.modifier(active: SearchReveal(width: 0), identity: SearchReveal(width: 1)))
            } else {
                HStack(spacing: theme.metrics.small) {
                    WaylineCountBadge(count, inline: true, suffix: count == 1
                                      ? String(localized: " 条规则", table: "Rules") : String(localized: " 条", table: "Rules"))
                    Spacer()
                    Button(action: startSearch) { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.waylineIcon).help(title).accessibilityLabel(title)
                    Menu {
                        Picker(String(localized: "规则状态", table: "Rules"), selection: $filter) {
                            ForEach(Filter.allCases, id: \.self) { Text($0.localizedTitle).tag($0) }
                        }.pickerStyle(.inline)
                    } label: {
                        Image(systemName: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                            .foregroundStyle(filter == .all ? theme.colors.ink : theme.colors.accent)
                    }.menuStyle(.button).buttonStyle(.waylineIcon).menuIndicator(.hidden)
                        .accessibilityLabel(String(localized: "规则状态 · ", table: "Rules") + filter.localizedTitle).help(filter.localizedTitle)
                    Button { refreshID = UUID() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.waylineIcon).disabled(hitRevision == nil)
                        .help(String(localized: "刷新命中统计", table: "Rules"))
                        .accessibilityLabel(String(localized: "刷新命中统计", table: "Rules"))
                }
            }
        }
        .frame(height: theme.metrics.fieldHeight)
        .animation(.easeInOut(duration: 0.16), value: searching)
        .padding(.top, theme.metrics.medium).padding(.horizontal, theme.metrics.large)
    }

    private func navigator(_ matches: [Entry], active: Entry?, compact: Bool) -> some View {
        let ids = matches.map(\.element.id)
        let hitFilter = filter == .hit || filter == .missed
        let count = filtering ? matches.count { !$0.contextOnly } : rows.count
        return VStack(spacing: theme.metrics.small) {
            ruleToolbar(count: count, active: active, compact: compact)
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
                            move(selected ?? active.element.id, key.key == .upArrow ? .previous : .next)
                        } else if let index = ids.firstIndex(of: active.element.id) {
                            let next = index + (key.key == .upArrow ? -1 : 1)
                            if ids.indices.contains(next) { selected = ids[next] }
                        }
                        return .handled
                    }
                    // When hits change, follow explicit selection only, not a moving result index.
                    .onChange(of: hitFilter ? selected : nil, initial: true) { _, id in
                        if let id, ids.contains(id) { proxy.scrollTo(id) }
                    }
                    .onChange(of: hitFilter ? nil : active.flatMap { ids.firstIndex(of: $0.element.id) }, initial: true) { _, index in
                        if let index { proxy.scrollTo(ids[index]) }
                    }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onExitCommand(perform: searching ? {
            searching = false
            query = ""
        } : nil)
    }

    private func select(_ id: UUID, compact: Bool) {
        if let parent = rows.parent(of: id) { expanded.insert(parent.id) }
        selected = id
        searchFocused = false
        listFocused = !compact
        showDetail = compact
    }

    private func atStart(_ entry: Entry) -> Bool {
        if let parent = entry.parent { return parent.members.first?.id == entry.element.id }
        return entry.offset == 1
    }

    private func atEnd(_ entry: Entry) -> Bool {
        if let parent = entry.parent { return parent.members.last?.id == entry.element.id }
        return entry.offset == rows.count - 1
    }

    @ViewBuilder private func actions(_ entry: Entry, includeEdit: Bool) -> some View {
        let row = entry.element
        Button(VerificationButton.title, systemImage: VerificationButton.symbol) { verification = .init(id: row.id) }
        Divider()
        if row.supportsQuickBlock {
            Button(RuleCondition.address(nil).title) { edit(row) }
            Divider()
            Button(String(localized: "清空名单…", table: "Rules"), role: .destructive) { clearing = row }
                .disabled(row.addresses.isEmpty)
        } else {
            if row.isGroup {
                if includeEdit { Button(String(localized: "编辑规则组", table: "Rules")) { edit(row) } }
                Button(String(localized: "新建组内规则", table: "Rules")) { edit(PersonalRule(), in: row) }
                Button(String(localized: "解散规则组…", table: "Rules")) { dissolving = row }
            } else {
                if includeEdit { Button(String(localized: "编辑规则…", table: "Rules")) { edit(row) } }
                Button(String(localized: "复制规则…", table: "Rules")) { edit(row.copy(), after: row.id) }
                let groups = rows.filter { $0.isGroup && $0.id != entry.parent?.id }
                if !groups.isEmpty {
                    Menu(String(localized: "移入规则组", table: "Rules")) {
                        ForEach(groups) { group in
                            Button(group.name + " · " + model.outlet(group.exit).displayTitle) {
                                update(select: row.id) { try $0.moveRule(row.id, to: group.id) }
                            }
                        }
                    }
                }
                if entry.parent != nil {
                    Button(String(localized: "移出规则组", table: "Rules")) {
                        update(select: row.id) { try $0.moveRule(row.id, to: nil) }
                    }
                }
            }
            Divider()
            let atTop = atStart(entry)
            let atBottom = atEnd(entry)
            Button(String(localized: "移至顶部", table: "Rules")) { move(row.id, .first) }.disabled(!sortable || atTop)
            Button("上移") { move(row.id, .previous) }.disabled(!sortable || atTop)
            Button("下移") { move(row.id, .next) }.disabled(!sortable || atBottom)
            Button(String(localized: "移至底部", table: "Rules")) { move(row.id, .last) }.disabled(!sortable || atBottom)
            Divider()
            Button(row.isGroup ? String(localized: "删除规则组…", table: "Rules") : String(localized: "删除规则…", table: "Rules"), role: .destructive) { removing = row }
        }
    }

    private func droppingBelow(_ entry: Entry) -> Bool {
        let siblings = entry.parent?.members ?? rows
        guard let from = siblings.firstIndex(where: { $0.id == dragging }),
              let to = siblings.firstIndex(where: { $0.id == entry.element.id }) else { return false }
        return from < to
    }

    @ViewBuilder private func record(_ entry: Entry, chosen: Bool, compact: Bool) -> some View {
        let row = entry.element
        let issue = warning(row, owner: entry.parent)
        let below = drop == row.id && droppingBelow(entry)
        let content = HStack(spacing: 5) {
            HStack(spacing: 5) {
                if row.supportsQuickBlock {
                    let hint = String(localized: "内置规则，优先匹配", table: "Rules")
                    RuleGlyph.reject.icon(size: 18)
                        .opacity(row.enabled ? 1 : 0.55)
                        .frame(width: 24).help(hint)
                        .accessibilityElement(children: .ignore).accessibilityLabel(hint)
                } else {
                    ZStack {
                        if entry.parent == nil {
                            Text(String(entry.offset)).monospacedDigit().foregroundStyle(theme.colors.muted)
                                .font(theme.fonts.compactBody).opacity(sortable && hovered == row.id ? 0 : 1)
                        }
                        handle(row)
                    }.frame(width: 24)
                }
                title(entry)
                Spacer(minLength: 0)
                if let issue {
                    let blocked = model.ruleFailure(for: row, owner: entry.parent) != nil
                    Image(systemName: "exclamationmark.triangle.fill").font(theme.fonts.caption)
                        .foregroundStyle(blocked ? theme.colors.error : theme.colors.warning)
                        .help(issue).accessibilityLabel(issue)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { select(row.id, compact: compact) }
            VStack(spacing: theme.metrics.titleGap) {
                Toggle(String(localized: "启用 ") + row.name, isOn: Binding(get: { row.enabled }, set: { flag in
                    var next = row
                    next.enabled = flag
                    replace(next, old: row, selectAfterSave: false)
                })).waylineSwitch(.compact).labelsHidden()
                RuleHitCount(reading: entry.reading)
            }
        }
        .padding(.horizontal, theme.metrics.small)
        .padding(.leading, entry.parent == nil ? 0 : 22)
        .frame(minHeight: entry.parent == nil ? theme.metrics.rowHeight : theme.metrics.secondaryHeight)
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
                    guard values == [dragScope.uuidString], let dragging, sortable, dragging != row.id,
                          rows.parent(of: dragging)?.id == entry.parent?.id else { return false }
                    move(dragging, .target(row.id))
                    return true
                } isTargeted: { inside in
                    if inside, sortable, let dragging, rows.parent(of: dragging)?.id == entry.parent?.id { drop = row.id }
                    else if drop == row.id { drop = nil }
                }
        }
    }

    private func title(_ entry: Entry) -> some View {
        let row = entry.element
        let outlet = model.outlet(row.exit)
        return VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
            HStack(spacing: 4) {
                entry.search.text(row.name).font(theme.fonts.secondaryNavigation).help(row.name)
                if row.isGroup {
                    let open = expanded.contains(row.id) || filtering
                    Button {
                        if open {
                            expanded.remove(row.id)
                            if let selected, rows.parent(of: selected)?.id == row.id { self.selected = row.id }
                        } else { expanded.insert(row.id) }
                    } label: {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(theme.fonts.caption).frame(width: 20, height: 20).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(filtering)
                        .accessibilityLabel(open ? String(localized: "收起规则组", table: "Rules") : String(localized: "展开规则组", table: "Rules"))
                }
            }
            if let failure = model.ruleFailure(for: row, owner: entry.parent) {
                Text(verbatim: failure.detail).font(theme.fonts.caption).foregroundStyle(theme.colors.error)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true).help(failure.message)
            } else if let subtitle = entry.search.subtitle {
                Text(subtitle).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            } else if row.hasServices {
                HStack(spacing: 4) {
                    if entry.parent == nil { Text(outlet.displayTitle).help(outlet.title); Text("·") }
                    Text(row.serviceSummary(personal.value.services))
                }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            } else if row.supportsQuickBlock {
                Text(row.addressCountTitle).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            } else if entry.parent == nil {
                HStack(spacing: 4) {
                    Text(outlet.displayTitle).help(outlet.title)
                    if row.isGroup {
                        Text(row.memberCount == 1 ? String(localized: "· 1 条规则", table: "Rules")
                             : String(localized: "· \(row.memberCount) 条规则", table: "Rules")).fixedSize()
                    }
                }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            }
        }.lineLimit(1).truncationMode(.middle).opacity(row.enabled && entry.parent?.enabled != false ? 1 : 0.55)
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

    private func replace(_ row: PersonalRule, old: PersonalRule, selectAfterSave: Bool = true) {
        guard rows.rule(id: old.id) == personal.value.services.resolving(old) else { return }
        if row.enabled && model.outlet(row.exit).invalid { notify(String(localized: "请先修复失效出口。", table: "Rules"), .error); return }
        update { try $0.storeRule(row, in: rows.parent(of: row.id)?.id) }
        if selectAfterSave { selected = row.id }
    }

    private func update(select id: UUID? = nil, _ mutate: (inout [PersonalRule]) throws -> Void) {
        var next = rows
        do {
            try mutate(&next)
            save(next, select: id)
        } catch { notify(sourceMessage(error), .error) }
    }

    private func save(_ rows: [PersonalRule], select id: UUID? = nil) {
        let revision = personal.value.ruleSet.revision
        Task {
            do {
                try await personal.saveRules(rows, revision: revision)
                error = nil
                if let id { reveal(id) }
            } catch { self.error = sourceMessage(error) }
        }
    }
}

private struct OtherTrafficMenu: View {
    @Environment(\.wayline) private var theme
    @Bindable var model: OverviewModel
    @ViewState private var showHelp = false

    private var rules: String { String(localized: "按配置规则分流", table: "Rules") }
    private var follow: String { String(localized: "统一走默认代理", table: "Rules") }
    private var direct: String { String(localized: "全部直连", table: "Rules") }
    private var custom: String { String(localized: "指定其他出口", table: "Rules") }

    var body: some View {
        let route = model.global
        let label = summary(route)
        HStack(spacing: theme.metrics.small) {
            WaylineSectionIcon.groups
            Text("其他流量").font(theme.fonts.section).fixedSize()
            Button { showHelp.toggle() } label: {
                Image(systemName: "questionmark.circle")
            }
            .buttonStyle(.waylineIcon)
            .accessibilityLabel(String(localized: "其他流量帮助", table: "Rules"))
            .help(String(localized: "其他流量帮助", table: "Rules"))
            .popover(isPresented: $showHelp) { helpContent }
            Menu {
                option(String(localized: "按配置规则分流（推荐）", table: "Rules"), selected: model.mode == .rule) {
                    model.mode = .rule
                }.disabled(model.profile.isEmpty)
                option(follow, selected: model.mode == .global && route.pin == nil) {
                    choose(nil, route)
                }.disabled(!route.resolve(route.automatic).usable)
                option(direct, selected: model.mode == .direct) { model.mode = .direct }
                Divider()
                Menu(custom) { outlets(route) }
                Divider()
                Menu("当前配置") {
                    ConfigurationOptions(title: String(localized: "当前配置"), choices: model.choices,
                                         selection: $model.profile, reset: "", label: model.label)
                }
            } label: {
                WaylinePickerLabel(style: .inline) {
                    Spacer(minLength: 0)
                    if model.mode == .global && !route.result.usable {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(theme.colors.warning)
                    }
                    label.font(theme.fonts.label)
                }
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .accessibilityLabel(String(localized: "其他流量 · ", table: "Rules") + label.title)
            .help(label.title)
        }
        .padding(.horizontal, theme.metrics.large).frame(height: theme.metrics.rowHeight)
        .waylineCardSurface(.compact)
    }

    private func summary(_ route: GlobalRoute) -> MemberLabel {
        switch model.mode {
        case .rule: MemberLabel(rules + " · " + model.label(model.profile))
        case .direct: MemberLabel(direct)
        case .global:
            route.result.memberLabel(personal: model.personal,
                title: (route.pin == nil ? follow : custom) + " · " + route.label)
        }
    }

    private func option(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { selected }, set: { if $0 { action() } }))
    }

    private func choose(_ id: String?, _ route: GlobalRoute) {
        if !model.chooseExit(id, for: route.profile, from: route.profile) {
            model.settings.errorMessage = String(localized: "配置或出口已变化，请重新打开选择器。", table: "Proxies")
        }
    }

    @ViewBuilder private func outlets(_ route: GlobalRoute) -> some View {
        let chains = Set(model.personal.value.chains.map { PersonalLibrary.key($0.id) })
        choices(String(localized: "当前配置策略组", table: "Proxies"), route.groups, route)
        Button(String(localized: "代理节点…", table: "Rules")) { model.requestExit(route, scope: .nodes) }
            .disabled(route.sources.allSatisfy { $0.nodes.isEmpty })
        Section(String(localized: "我的代理")) {
            choices(String(localized: "代理服务器"), route.personal.filter { $0.node != nil && !chains.contains($0.id) }, route)
            choices(String(localized: "代理链"), route.personal.filter { chains.contains($0.id) }, route)
            choices(String(localized: "个人策略组"), route.personal.filter { $0.node == nil }, route)
        }
        Divider()
        Button(String(localized: "搜索全部出口…", table: "Rules")) { model.requestExit(route, scope: .all) }
    }

    private func choices(_ title: String, _ entries: [ProxyMember], _ route: GlobalRoute) -> some View {
        Menu(title) {
            ForEach(entries) { entry in
                Toggle(isOn: Binding(get: { model.mode == .global && route.pin == entry.id },
                                     set: { if $0 { choose(entry.id, route) } })) {
                    MemberIdentity(entry, personal: model.personal).label().menuItem
                }.disabled(!route.resolve(entry.id).usable)
            }
        }.disabled(entries.isEmpty)
    }

    private var helpContent: some View {
        WaylineHelpPopover(title: String(localized: "「其他流量」怎么分流？", table: "Rules"), width: 480) {
            Grid(alignment: .leading, horizontalSpacing: theme.metrics.large, verticalSpacing: theme.metrics.medium) {
                explanation(rules, String(localized: "由当前配置决定哪些走代理、哪些直连。", table: "Rules"))
                Divider()
                explanation(follow, String(localized: "都走当前配置的默认代理，跟随默认组的节点选择。", table: "Rules"))
                Divider()
                explanation(direct, String(localized: "都不经过代理。", table: "Rules"))
                Divider()
                explanation(custom, String(localized: "都走指定的节点、策略组、代理服务器或代理链。", table: "Rules"))
            }
            Text("此设置适用于未命中规则或命中「跟随默认分流」的流量。暂停规则后，适用于全部已接管流量。", tableName: "Rules")
                .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
        }
    }

    private func explanation(_ title: String, _ detail: String) -> some View {
        GridRow {
            Text(title).fontWeight(.medium).fixedSize()
            Text(detail).fixedSize(horizontal: false, vertical: true)
        }
    }
}
