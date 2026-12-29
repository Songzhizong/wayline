import SwiftUI
import WaylineDomain

struct RuleSheet: Identifiable {
    let id = UUID()
    let rule: PersonalRule
    let revision: UUID
    var after: UUID?
    var connection: ConnectionRuleRequest?
    var ranges: [RuleAddressRange] = []
    var editingPorts = false
    var parent: PersonalRule?
    var detachFrom: UUID?
    var checkSelection: (@MainActor () -> Bool)?
    private(set) var enabledBeforeDetach: Bool?

    mutating func changeExit(_ exit: PersonalRule.Exit?, for draft: inout PersonalRule, detach: Bool) {
        if let parent {
            if detach && detachFrom == nil && !parent.enabled {
                enabledBeforeDetach = draft.enabled
                draft.enabled = false
            } else if !detach, let enabledBeforeDetach {
                draft.enabled = enabledBeforeDetach
                self.enabledBeforeDetach = nil
            }
            detachFrom = detach ? parent.id : nil
        }
        checkSelection = nil
        draft.exit = exit
    }

    @MainActor func store(_ rule: PersonalRule, in rows: inout [PersonalRule]) throws {
        guard checkSelection?() != false else { throw SourceIssue.stale }
        if let group = detachFrom {
            guard rows.parent(of: rule.id)?.id == group else { throw SourceIssue.stale }
            try rows.moveRule(rule.id, to: nil)
        }
        try rows.storeRule(rule, in: detachFrom == nil ? parent?.id : nil, after: after)
        if detachFrom == nil, let parent, rule.exit != parent.exit,
           let i = rows.firstIndex(where: { $0.id == parent.id }) {
            rows[i].exit = rule.exit
        }
    }

    @MainActor func initialRule(in model: OverviewModel) -> PersonalRule {
        guard rule.exit == nil, parent == nil, model.global.ruleTarget(.defaultProxy) != nil else { return rule }
        var initial = rule
        initial.exit = .defaultProxy
        return initial
    }
}

struct PersonalRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    let model: OverviewModel
    @ViewState private var request: RuleSheet
    let completed: (UUID) -> Void
    @ViewState private var draft: PersonalRule
    @ViewState private var entry = ApplicationEntry()
    @ViewState private var custom: RuleAddressInput
    @ViewState private var excluded: RuleAddressInput
    @ViewState private var enlarged: Bool?
    @ViewState private var portsShown: Bool
    private var hosts: String { custom.current }
    private var exclusions: String { excluded.current }
    @ViewState private var picking = false
    @ViewState private var inspecting: ServiceInspection?
    @ViewState private var viewingGroup = false
    @ViewState private var removedService = false
    @ViewState private var error: String?
    @ViewState private var saving = false
    @ViewState private var replacingScope: ConnectionRuleScope?
    @ViewState private var original: PersonalRule
    private var personal: PersonalModel { model.personal }

    init(model: OverviewModel, request: RuleSheet, completed: @escaping (UUID) -> Void) {
        self.model = model
        _request = State(initialValue: request)
        self.completed = completed
        _original = State(initialValue: model.personal.value.editableRules.rule(id: request.rule.id) ?? request.rule)
        _draft = State(initialValue: request.initialRule(in: model))
        _entry = State(initialValue: ApplicationEntry(text: ApplicationEntry.contents(request.rule)))
        _excluded = State(initialValue: RuleAddressInput(text: (request.rule.excludedAddresses ?? []).joined(separator: "\n"), collapsed: true))
        _custom = State(initialValue: RuleAddressInput(text: request.rule.addresses.joined(separator: "\n")))
        _portsShown = State(initialValue: request.editingPorts || !request.rule.ports.isEmpty || request.rule.transport != .any)
    }

    private func resolved(_ input: PersonalRule) -> PersonalRule {
        var rule = input
        if hosts != input.addresses.joined(separator: "\n") { rule.addresses = custom.report.items }
        let excluded = excluded.report.items
        rule.excludedAddresses = rule.hasServices && !excluded.isEmpty ? excluded : nil
        rule.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if rule.name.isEmpty {
            rule.name = rule.serviceIDs?.first.map(personal.value.services.name) ?? rule.addresses.first ?? rule.applications.first.map { (PersonalRule.ApplicationInput.condition($0).displayValue as NSString).lastPathComponent }
                ?? (rule.ports.isEmpty ? rule.transport.localizedTitle : String(localized: "端口 \(rule.ports)"))
        }
        return personal.value.services.resolving(rule)
    }

    @Environment(\.wayline) private var theme
    @FocusState private var focus: RuleEditorField?
    @ViewState private var showingPreview = false
    @ViewState private var comparing = false
    @ViewState private var coverage: RuleCoverage.Warning?
    @ViewState private var review: PersonalRule?
    @ViewState private var broadened: PersonalRule?

    var body: some View {
        if let enlarged {
            ExpandedAddresses(text: enlarged ? $excluded.text : $custom.text, excluded: enlarged, name: draft.name) {
                self.enlarged = nil
                // The sheet recreates its scroll view. Return to the editor the
                // user expanded, even when both address lists are in text mode.
                Task { @MainActor in
                    await Task.yield()
                    focus = enlarged ? .exclusions : .hosts
                }
            }
        } else { form }
    }

    private var form: some View {
        let busy = saving || personal.busy
        return ScrollViewReader { scroll in
            FrostDialog(size: .large, title: editorTitle,
                        subtitle: request.connection?.context ?? "", symbol: "slider.horizontal.3", tint: theme.colors.mint,
                        headerAccessory: AnyView(Toggle("启用", isOn: $draft.enabled).waylineSwitch(.compact)),
                        helpContent: AnyView(help), footerAccessory: AnyView(exitField),
                        error: error, busy: busy, enabled: canSave, shortcut: .save,
                        cancel: { dismiss() }, primary: String(localized: "保存"), submit: save) {
                VStack(alignment: .leading, spacing: theme.metrics.small) {
                    WaylineFormField(title: String(localized: "名称"), inline: true) {
                        WaylineTextField(title: String(localized: "名称"), text: $draft.name, prompt: String(localized: "留空自动命名", table: "Rules"))
                    }
                    if let connection = request.connection { scopePicker(connection) }
                }
                VStack(alignment: .leading, spacing: request.connection == nil ? theme.metrics.medium : theme.metrics.small) {
                    if request.connection == nil { Text("匹配条件").font(theme.fonts.cardTitle) }
                    RuleApplicationField(lookup: model.ruleApplications, rule: $draft, entry: $entry,
                                         error: $error, focus: $focus)
                        .id(RuleEditorField.apps)
                    Divider()
                    addresses
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        WaylineDisclosureHeader(expanded: portsShown, toggle: { portsShown.toggle() }) {
                            Text("端口与协议", tableName: "Rules")
                            Text(match.network.isEmpty ? String(localized: "不限", table: "Rules") : match.network)
                                .lineLimit(1).foregroundStyle(theme.colors.muted).frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        if portsShown { ports }
                    }.id(RuleEditorField.ports)
                }
            }
            .background {
                RuleEditorKeys { field in
                    guard !busy, review == nil else { return false }
                    switch field {
                    case .apps:
                        if entry.editing?.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { entry.cancelLine() }
                        entry.editing = nil
                        entry.batch = true
                    case .hosts: custom.showBatch()
                    case .exclusions: excluded.showBatch()
                    case .ports: portsShown = true
                    }
                    Task { @MainActor in await Task.yield(); focus = field; scroll.scrollTo(field) }
                    return true
                }
            }
            .onChange(of: focus) { _, field in
                if let field {
                    scroll.scrollTo(field, anchor: field == .hosts || field == .exclusions ? .center : nil)
                }
            }
            .onAppear {
                if request.editingPorts {
                    request.editingPorts = false
                    focus = .ports
                }
            }
            .onChange(of: portsShown ? match.network : nil) { _, network in
                // A new change summary or validation message can shorten the scroll area.
                if network != nil { scroll.scrollTo(RuleEditorField.ports, anchor: .bottom) }
            }
            .onChange(of: excluded.editing) { _, i in
                if i != nil { scroll.scrollTo(RuleEditorField.exclusions, anchor: .center) }
            }
            .onChange(of: custom.editing) { _, i in
                if i != nil { scroll.scrollTo(RuleEditorField.hosts, anchor: .center) }
            }
            .onChange(of: coverage != nil) { _, shown in
                guard shown else { return }
                if focus == .ports { scroll.scrollTo(RuleEditorField.ports, anchor: .bottom) }
                else if excluded.editing != nil { scroll.scrollTo(RuleEditorField.exclusions, anchor: .center) }
                else if custom.editing != nil { scroll.scrollTo(RuleEditorField.hosts, anchor: .center) }
            }
            .onChange(of: entry.text) { error = nil }
            .sheet(isPresented: $picking) {
                ServiceLibrary(model: model, linked: draft.serviceIDs ?? [], attach: { ids in
                    draft.serviceIDs = (draft.serviceIDs ?? []) + ids
                })
            }
            .sheet(item: $inspecting) { selection in
                ServiceLibrary(model: model, inspect: selection.id)
            }
            .onChange(of: exclusions) { error = nil }
            .onChange(of: hosts) { error = nil }
            .onChange(of: draft) { error = nil }
            .alert(String(localized: "移除最后一个服务后将不再限制目标地址。", table: "Rules"),
                   isPresented: Binding(get: { broadened != nil }, set: { if !$0 { broadened = nil } }),
                   presenting: broadened) { rule in
                Button("取消", role: .cancel) {}
                Button("保存") { persist(rule) }
            }
            .popover(item: $review) { rule in
                let confirm = {
                    guard !saving, !personal.busy, review != nil else { return }
                    review = nil
                    confirmDestination(rule)
                }
                WaylineHelpPopover(title: String(localized: "请核对新识别的应用和通配范围", table: "Rules"), width: 448) {
                    RuleRecognitionList(items: rule.applications.map(\.summary))
                    HStack {
                        Spacer()
                        Button(String(localized: "返回编辑", table: "Rules")) { review = nil }.buttonStyle(.waylineSecondary)
                        Button(String(localized: "确认并保存", table: "Rules"), action: confirm)
                            .buttonStyle(.waylinePrimary).disabled(busy)
                    }
                }
                .onKeyPress(.return) { confirm(); return .handled }
            }
        }
    }

    private func selectedScope(_ connection: ConnectionRuleRequest) -> ConnectionRuleScope? {
        let current = match
        guard current.network.isEmpty, current.excluded.isEmpty, entry.pending.isEmpty, custom.issue == nil,
              excluded.issue == nil, (try? entry.inputs(for: draft)) != nil else { return nil }
        return connection.scopes.first { choice in
            current.apps == (choice.usesApp ? request.rule.applications.map(PersonalRule.ApplicationInput.condition) : [])
                && current.addresses == (choice.address.map { [$0] } ?? [])
                && current.services == (choice.service.map { [$0] } ?? [])
        }
    }

    private func use(_ scope: ConnectionRuleScope) {
        scope.apply(to: &draft, original: request.rule)
        original = draft
        custom = RuleAddressInput(text: draft.addresses.joined(separator: "\n"))
        excluded = RuleAddressInput(collapsed: true)
        entry = ApplicationEntry(text: ApplicationEntry.contents(draft))
        removedService = false
        portsShown = false
        error = nil
    }

    private func scopePicker(_ connection: ConnectionRuleRequest) -> some View {
        let current = selectedScope(connection)
        let library = personal.value.services
        let app = connection.application
        let choices = connection.scopes.filter { item in
            guard let id = item.service else { return true }
            guard let address = item.evidence, let rows = library.entries[id], !library.retired.contains(id) else { return false }
            return RuleCoverage.includes(address, in: rows.map(\.text))
        }
        let related = choices.filter { $0.service != nil }
        return VStack(alignment: .leading, spacing: theme.metrics.small) {
            if !choices.isEmpty {
                WaylineFormField(title: String(localized: "匹配范围", table: "Connections"), inline: true) {
                    WaylinePickerMenu(fillsWidth: true) {
                        ForEach(choices.filter { $0.service == nil }, id: \.self) { item in
                            scopeOption(item, current: current, app: app)
                        }
                        if !related.isEmpty {
                            Section(String(localized: "相关服务", table: "Connections")) {
                                ForEach(related, id: \.self) { item in
                                    scopeOption(item, current: current, app: app)
                                }
                            }
                        }
                    } label: {
                        Text(current?.title(app: app, library: library) ?? String(localized: "自定义匹配条件", table: "Connections"))
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            if let note = connection.domainNote {
                Text(note).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
            if app == nil && connection.ranges.isEmpty && match.empty {
                WaylineNotice(String(localized: "未获取到可直接使用的应用或目标信息。请手动添加匹配条件。", table: "Connections"))
            } else if app == nil && match.apps.isEmpty {
                WaylineNotice(String(localized: "未能识别来源应用，当前规则适用于所有应用。", table: "Connections"))
            } else if case .name(let name) = app, match.apps.contains(.condition(.name(name))) {
                Text("按进程名匹配，其他同名进程也可能匹配。", tableName: "Connections")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
        }
        .alert(String(localized: "替换自定义匹配条件？", table: "Connections"),
               isPresented: Binding(get: { replacingScope != nil }, set: { if !$0 { replacingScope = nil } }),
               presenting: replacingScope) { choice in
            Button("取消", role: .cancel) {}
            Button(String(localized: "替换条件", table: "Connections")) { use(choice) }
        } message: { choice in
            let label = choice.title(app: app, library: library)
            Text("将改为「\(label)」，替换当前应用、访问目标、排除地址和端口协议设置。名称和出口保留。", tableName: "Connections")
        }
    }

    private func scopeOption(_ item: ConnectionRuleScope, current: ConnectionRuleScope?, app: PersonalRule.Application?) -> some View {
        Toggle(isOn: Binding(get: { item == current }, set: { selected in
            guard selected else { return }
            if current == nil && (!match.empty || !entry.empty || !entry.pending.isEmpty || !hosts.isEmpty || custom.issue != nil) {
                replacingScope = item
            } else { use(item) }
        })) {
            Text(item.title(app: app, library: personal.value.services))
            if let value = item.evidence { Text("包含 \(value)", tableName: "Connections") }
        }
    }

    private var editorTitle: String {
        if request.connection != nil { return String(localized: "创建分流规则", table: "Connections") }
        if personal.value.editableRules.rule(id: draft.id) != nil {
            return String(localized: "编辑分流规则", table: "Rules")
        }
        if let group = request.parent {
            return String(localized: "在「\(group.name)」中新建规则", table: "Rules")
        }
        return String(localized: "新建分流规则", table: "Rules")
    }

    private var addresses: some View {
        let ranges = request.connection?.ranges ?? request.ranges
        let first = custom.report.items.first
        let empty = !draft.hasServices && custom.text.isEmpty && custom.editing == nil && !custom.batch
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                RuleEditorField.hosts.icon.frame(width: 24)
                Text("访问目标", tableName: "Rules").font(theme.fonts.label)
                Spacer()
                if empty { Text("任意目标", tableName: "Rules").foregroundStyle(theme.colors.muted) }
                else { serviceButton }
                if ranges.count > 1, custom.canReplaceFirst(in: ranges) {
                    WaylinePickerMenu(style: .compact) {
                        ForEach(ranges, id: \.self) { choice in
                            Button(choice.menuTitle) { custom.replaceFirst(with: choice) }
                        }
                    } label: { Text("选择地址范围", tableName: "Connections") }
                }
            }
            if empty {
                HStack {
                    Button(String(localized: "添加地址", table: "Rules"), systemImage: "plus") { custom.edit(0) }
                    Button(String(localized: "选择服务", table: "Rules"), systemImage: "plus") { picking = true }
                    Spacer()
                    Button(String(localized: "批量输入", table: "Rules")) { custom.showBatch() }.buttonStyle(.waylineGhost)
                }.buttonStyle(.waylineSecondary)
            } else {
                if let ids = draft.serviceIDs {
                    ServiceTags(services: personal.value.services, ids: ids, inspect: { inspecting = ServiceInspection(id: $0) }) { id in
                        draft.removeService(id)
                        if !draft.hasServices { excluded = RuleAddressInput(collapsed: true); removedService = true }
                    }
                }
                RuleAddressField(input: $custom, excluded: false, expand: { enlarged = false }, focus: $focus).id(RuleEditorField.hosts)
                if draft.hasServices {
                    RuleAddressField(input: $excluded, excluded: true, expand: { enlarged = true }, focus: $focus).id(RuleEditorField.exclusions)
                }
            }
            if let choice = ranges.first(where: { $0.editorAddress == first }) {
                if let hint = choice.hint {
                    Text(hint).font(theme.fonts.compactBody).foregroundStyle(theme.colors.accent)
                } else if let first, ServerRegion.isIP(first) {
                    Text("此 IP 可能由多个网站共用。", tableName: "Connections")
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                }
            }
        }
    }

    private var serviceButton: some View {
        Button(String(localized: "关联服务", table: "Rules"), systemImage: "plus") { picking = true }.buttonStyle(.waylineGhost)
    }

    private var portIssue: String? {
        var check = PersonalRule()
        check.name = "端口"
        check.exit = .direct
        check.ports = draft.ports
        return !draft.ports.isEmpty ? check.issue : nil
    }

    private var ports: some View {
        WaylineFormField(title: nil) {
            HStack(spacing: theme.metrics.medium) {
                RuleFieldLabel(field: .ports)
                WaylineField(focused: focus == .ports, issue: portIssue) {
                    TextField(String(localized: "任意端口", table: "Rules"), text: $draft.ports)
                        .focused($focus, equals: .ports).accessibilityLabel("目标端口")
                        .help(String(localized: "用 / 分隔端口，用 - 表示范围，如 80/443/8000-8100", table: "Rules"))
                }
                Text("协议").font(theme.fonts.label).fixedSize().padding(.leading, 12)
                WaylineSegments(title: String(localized: "协议"), values: PersonalRule.Transport.allCases,
                                selection: $draft.transport) { $0.localizedTitle }
                    .frame(width: 218)
            }
            if let item = request.connection?.item, (1...65535).contains(item.port) {
                let transport = PersonalRule.Transport(rawValue: item.transport) ?? .any
                let value = (transport == .any ? "" : transport.localizedTitle + " ") + String(item.port)
                Button(String(localized: "使用原连接的 \(value)", table: "Connections")) {
                    draft.ports = String(item.port)
                    draft.transport = transport
                }.buttonStyle(.waylineGhost).controlSize(.small)
            }
        }
    }

    private var separating: Bool { request.parent != nil && request.detachFrom != nil }

    private var separateExit: ((PersonalRule.Exit) -> Void)? {
        guard let owner = request.parent, owner.members.contains(where: { $0.id == draft.id }) else { return nil }
        return { exit in request.changeExit(exit, for: &draft, detach: true) }
    }

    private var editedGroup: PersonalRule? {
        guard var group = request.parent else { return nil }
        var member = draft
        if draft.name.isEmpty { member.name = request.rule.name }
        if let i = group.members.firstIndex(where: { $0.id == member.id }) { group.members[i] = member }
        else { group.members.append(member) }
        group.exit = draft.exit
        return group
    }

    private var exitField: some View {
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack {
                Text("流量出口", tableName: "Rules").font(theme.fonts.cardTitle)
                RuleExitHelp()
                Spacer()
                CompareRuleButton(model: model, rule: $draft, group: !separating && request.parent != nil) { request.checkSelection = $0.isCurrent }
            }
            RuleOutletCard(model: model, rule: draft, compact: true, owner: separating ? nil : request.parent,
                           showOwner: request.parent.map { _ in { viewingGroup = true } },
                           separate: separateExit) { exit in
                request.changeExit(exit, for: &draft, detach: separating)
            }
            .popover(isPresented: $viewingGroup) {
                if let group = editedGroup {
                    WaylineHelpPopover(title: group.name, width: 420) {
                        GroupExitImpact(model: model, group: group, previous: request.parent?.exit)
                    }
                }
            }
            if let group = request.parent {
                if separating {
                    HStack {
                        Text("保存后移出「\(group.name)」，作为独立规则排在原组之后。", tableName: "Rules")
                            .font(theme.fonts.compactBody).foregroundStyle(theme.colors.warning)
                        Spacer()
                        Button(String(localized: "继续跟随规则组", table: "Rules")) {
                            request.changeExit(group.exit, for: &draft, detach: false)
                        }
                            .buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
                    }
                } else if draft.exit != group.exit, let updated = editedGroup {
                    GroupExitSummary(model: model, group: updated, previous: group.exit)
                }
            }
            Divider()
            previewButton
        }
    }

    private var match: RuleMatchSummary {
        let apps = (try? entry.inputs(for: draft)) ?? []
        var row = draft
        row.addresses = custom.report.items
        row.excludedAddresses = row.hasServices ? excluded.report.items : nil
        return RuleMatchSummary(row, applications: apps)
    }

    private var canSave: Bool {
        draft.exit != nil && (!match.empty || !entry.empty || !entry.pending.isEmpty)
    }

    private var previewButton: some View {
        let summary = match
        let old = RuleMatchSummary(original)
        let invalid = (try? entry.inputs(for: draft)) == nil || !entry.pending.isEmpty
            || custom.issue != nil || draft.hasServices && excluded.issue != nil || portIssue != nil
        let change = old.empty || invalid || summary.empty ? nil : summary.change(from: old)
        let warning = change != nil && summary.removesRestriction(from: old)
        let message = invalid ? String(localized: "请检查匹配条件", table: "Rules") :
            summary.empty ? String(localized: "请至少添加一个匹配条件", table: "Rules") : summary.summary(personal.value.services)
        let candidate = invalid || summary.empty ? nil : proposal(summary)
        return VStack(alignment: .leading, spacing: 3) {
            if let coverage, let candidate, let earlier = personal.value.editableRules.rule(id: coverage.earlier) {
                draftWarning(coverage, earlier: earlier, candidate: candidate)
            }
            HStack(spacing: 8) {
                Image(systemName: warning ? "exclamationmark.triangle.fill" : "eye")
                    .foregroundStyle(warning ? theme.colors.warning : theme.colors.accent)
                VStack(alignment: .leading, spacing: 2) {
                    if let change {
                        Text(change).foregroundStyle(warning ? theme.colors.warning : theme.colors.muted)
                            .lineLimit(1).truncationMode(.middle).help(change)
                    }
                    Text(message).lineLimit(2).truncationMode(.middle).help(message)
                }.font(theme.fonts.compactBody)
                Spacer(minLength: 0)
                Button(change == nil ? String(localized: "匹配预览") : String(localized: "查看变化", table: "Rules")) {
                    showingPreview = true
                }.buttonStyle(.waylineGhost).controlSize(.small).fixedSize().disabled(invalid || summary.empty)
                    .popover(isPresented: $showingPreview) {
                        RuleMatchPreview(match: summary, services: personal.value.services, outlet: model.outlet(draft.exit),
                                         previous: change == nil ? nil : old, expression: preview)
                    }
            }
        }.task(id: candidate) { await checkCoverage(candidate) }
    }

    private struct Proposal: Equatable {
        let rule: PersonalRule
        let detach: UUID?
        let services: UUID?
    }

    private func proposal(_ summary: RuleMatchSummary) -> Proposal? {
        guard draft.enabled, draft.exit != nil, request.revision == personal.value.ruleSet.revision,
              summary.apps.allSatisfy({ if case .condition = $0 { true } else { false } }) else { return nil }
        var row = draft
        var input = entry
        guard (try? input.apply(to: &row, using: model.ruleApplications)) != nil, input.pending.isEmpty else { return nil }
        let rule = resolved(row)
        guard !rule.missingServiceData else { return nil }
        return Proposal(rule: rule, detach: request.detachFrom, services: personal.value.services.revision)
    }

    private func checkCoverage(_ candidate: Proposal?) async {
        coverage = nil
        guard let candidate else { return }
        // Do not start a full comparison for each intermediate keystroke.
        try? await Task.sleep(for: .milliseconds(160))
        guard !Task.isCancelled else { return }
        guard let rows = projected(candidate.rule) else { return }
        let task = Task.detached(priority: .utility) { [rows] () -> RuleCoverage.Warning? in
            guard candidate.rule.issue == nil, !Task.isCancelled else { return nil }
            return RuleCoverage.warnings(rows, only: candidate.rule.id)[candidate.rule.id]
        }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if !Task.isCancelled { coverage = result }
    }

    private func draftWarning(_ issue: RuleCoverage.Warning, earlier: PersonalRule, candidate: Proposal) -> some View {
        HStack {
            let title = issue.complete ? String(localized: "已被「\(earlier.name)」完全覆盖", table: "Rules")
                : String(localized: "与「\(earlier.name)」部分重叠", table: "Rules")
            Label(title, systemImage: issue.complete ? "exclamationmark.triangle.fill" : "info.circle")
                .lineLimit(1).truncationMode(.middle).help(title)
                .foregroundStyle(issue.complete ? theme.colors.warning : theme.colors.muted)
            Spacer(minLength: 0)
            Button(String(localized: "对照规则", table: "Rules")) { comparing = true }
                .buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
                .popover(isPresented: $comparing) {
                    if let rows = projected(candidate.rule) {
                        RuleComparison(model: model, rows: rows, earlier: rows.rule(id: earlier.id) ?? earlier,
                                       current: candidate.rule, evidence: issue.complete ? .complete : .partial)
                    }
                }
        }.font(theme.fonts.compactBody)
    }

    private func projected(_ rule: PersonalRule) -> [PersonalRule]? {
        var rows = personal.value.editableRules
        guard (try? request.store(rule, in: &rows)) != nil else { return nil }
        return rows
    }

    private var help: some View {
        WaylineHelpPopover(title: String(localized: "匹配条件")) {
            Text("至少设置一个条件。留空表示任意，同一栏内匹配任一项即可，已设置的各栏需同时满足。", tableName: "Rules")
            Text("应用程序  ⌘1", tableName: "Rules").font(theme.fonts.label)
            Text("用分号或换行分隔，也可拖入应用或可执行文件。整个应用包含包内辅助进程，需能识别连接来源。", tableName: "Rules")
            Text("用 Editor.app 或 id:com.example.Editor 查找应用。名称含分号时用双引号包住整项。", tableName: "Rules")
            Text("* 匹配任意个字符，? 匹配一个字符。路径通配区分大小写，不跨 /。开头加 = 可精确匹配原文。", tableName: "Rules")
            Text("目标地址  ⌘2", tableName: "Rules").font(theme.fonts.label)
            Text("用分号或换行分隔域名、IP 或网段。*.example.org 仅匹配子域名，+.example.org 同时匹配根域名和子域名。", tableName: "Rules")
            Text("目标端口  ⌘3", tableName: "Rules").font(theme.fonts.label)
            Text("用 / 分隔端口，用 - 表示范围，如 80/443/8000-8100。协议可单独设置。回车换行，⌘S 保存。", tableName: "Rules")
        }
    }

    private func preview() -> String? {
        if custom.issue != nil { return nil }
        var copy = draft
        var input = entry
        guard (try? input.apply(to: &copy, using: model.ruleApplications)) != nil, input.pending.isEmpty else { return nil }
        if draft.hasServices && excluded.issue != nil { return nil }
        let rule = resolved(copy)
        guard rule.issue == nil else { return nil }
        if rule.missingServiceData {
            let missing = (rule.serviceIDs ?? []).filter { !personal.value.services.contains($0) }
            return String(localized: "缺少服务数据 · \(missing.joined(separator: "、"))", table: "Rules")
        }
        return model.core.preview(rule, target: model.outlet(rule.exit).title)
    }

    private func save() {
        guard !saving && !personal.busy, review == nil else { return }
        var copy = draft
        var needsReview = false
        var input = entry
        do {
            needsReview = try input.apply(to: &copy, using: model.ruleApplications)
        } catch {
            if entry.editing == nil {
                entry.batch = true
                focus = .apps
            }
            self.error = sourceMessage(error)
            return
        }
        if !input.pending.isEmpty {
            draft = copy
            entry = input
            focus = .apps
            error = String(localized: "请选择或移除未确定的应用。", table: "Rules")
            return
        }
        if let issue = custom.issue {
            custom.collapsed = false
            error = issue
            return
        }
        if draft.hasServices, let issue = excluded.issue {
            excluded.collapsed = false
            error = issue
            return
        }
        let rule = resolved(copy)
        if let issue = rule.issue {
            if issue == portIssue { portsShown = true; focus = .ports; error = nil }
            else { error = issue }
            return
        }
        let owner = separating ? nil : request.parent
        let changingGroup = owner.map { $0.enabled && $0.exit != rule.exit } == true
        if (rule.participates(in: owner) || changingGroup) && model.outlet(rule.exit).invalid {
            error = String(localized: "出口不可用，请更换出口或停用此规则。", table: "Rules")
            return
        }
        error = nil
        if needsReview { review = rule }
        else { confirmDestination(rule) }
    }

    private func confirmDestination(_ rule: PersonalRule) {
        if (removedService || draft.hasServices || request.rule.hasServices) && !rule.hasServices && rule.addresses.isEmpty { broadened = rule }
        else { persist(rule) }
    }

    private func persist(_ rule: PersonalRule) {
        saving = true
        Task {
            defer { saving = false }
            do {
                var rows = personal.value.editableRules
                try request.store(rule, in: &rows)
                try await personal.saveRules(rows, revision: request.revision)
                completed(rule.id)
                dismiss()
            } catch {
                self.error = request.checkSelection?() == false
                    ? selectionText("来源、依赖或运行环境已变化，请重新检测。") : sourceMessage(error)
            }
        }
    }
}
