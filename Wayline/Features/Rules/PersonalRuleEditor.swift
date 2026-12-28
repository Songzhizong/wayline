import SwiftUI
import WaylineDomain

struct RuleSheet: Identifiable {
    let id = UUID()
    let rule: PersonalRule
    let revision: UUID
    var after: UUID?
    var fromConnection = false
    var ranges: [RuleAddressRange] = []
    var editingPorts = false
    var parent: PersonalRule?
    var detachFrom: UUID?
    var checkSelection: (@MainActor () -> Bool)?

    @MainActor func store(_ rule: PersonalRule, in rows: inout [PersonalRule]) throws {
        guard checkSelection?() != false else { throw SourceIssue.stale }
        if let group = detachFrom {
            guard rows.parent(of: rule.id)?.id == group else { throw SourceIssue.stale }
            try rows.moveRule(rule.id, to: nil)
        }
        try rows.storeRule(rule, in: parent?.id, after: after)
        if let parent, rule.exit != parent.exit,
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
    @ViewState private var hosts: String
    @ViewState private var exclusions: String
    @ViewState private var expanded = false
    @ViewState private var picking = false
    @ViewState private var inspecting: ServiceInspection?
    @ViewState private var viewingGroup = false
    @ViewState private var removedService = false
    @ViewState private var selectedRange: RuleAddressRange?
    @ViewState private var error: String?
    @ViewState private var saving = false
    @ViewState private var includeApp = true
    @ViewState private var includeHost = true
    @ViewState private var includePort = true
    private var personal: PersonalModel { model.personal }

    init(model: OverviewModel, request: RuleSheet, completed: @escaping (UUID) -> Void) {
        self.model = model
        _request = State(initialValue: request)
        self.completed = completed
        _draft = State(initialValue: request.initialRule(in: model))
        _entry = State(initialValue: ApplicationEntry(text: ApplicationEntry.contents(request.rule)))
        if request.fromConnection {
            _includeApp = State(initialValue: !request.rule.applications.isEmpty)
            _includeHost = State(initialValue: !request.rule.addresses.isEmpty)
            _selectedRange = State(initialValue: request.ranges.first)
            _includePort = State(initialValue: false)
        }
        _exclusions = State(initialValue: (request.rule.excludedAddresses ?? []).joined(separator: "\n"))
        _hosts = State(initialValue: request.rule.addresses.joined(separator: "\n"))
    }

    private func resolved(_ input: PersonalRule) -> PersonalRule {
        var rule = input
        if !includeApp {
            rule.bundlePaths = nil
            rule.bundleIdentifiers = nil
            rule.processes = []
            rule.processPatterns = nil
        }
        if !includeHost { rule.addresses = [] }
        else if hosts != input.addresses.joined(separator: "\n") { rule.addresses = RuleInputReport.addresses(hosts) }
        if !includePort { rule.ports = "" }
        if !includeHost { rule.serviceIDs = nil }
        let excluded = RuleInputReport.addresses(exclusions)
        rule.excludedAddresses = rule.hasServices && !excluded.isEmpty ? excluded : nil
        rule.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if rule.name.isEmpty {
            rule.name = rule.serviceIDs?.first.map(personal.value.services.name) ?? rule.addresses.first ?? rule.applications.first.map { ($0.value as NSString).lastPathComponent }
                ?? (rule.ports.isEmpty ? rule.transport.localizedTitle : String(localized: "端口 \(rule.ports)"))
        }
        return personal.value.services.resolving(rule)
    }

    @Environment(\.wayline) private var theme
    @Environment(\.dialogHeight) private var available
    @FocusState private var focus: RuleEditorField?
    @ViewState private var showingPreview = false
    @ViewState private var review: PersonalRule?
    @ViewState private var broadened: PersonalRule?

    var body: some View {
        let limit = theme.metrics.dialogLimit(available)
        let height = draft.hasServices ? CGFloat(42) : min(78, max(54, (limit - 528) / 2))
        let busy = saving || personal.busy
        ScrollViewReader { scroll in
            FrostDialog(size: .large, title: editorTitle,
                        subtitle: "", symbol: "slider.horizontal.3", tint: theme.colors.mint,
                        headerAccessory: AnyView(Toggle("启用", isOn: $draft.enabled).waylineSwitch(.compact)),
                        helpContent: AnyView(help), footerAccessory: AnyView(exitField),
                        leadingAction: AnyView(previewButton), error: error, busy: busy, shortcut: .save,
                        cancel: { dismiss() }, primary: String(localized: "保存"), submit: save) {
                WaylineFormField(title: String(localized: "名称"), inline: true) {
                    WaylineTextField(title: String(localized: "名称"), text: $draft.name, prompt: String(localized: "留空自动命名", table: "Rules"))
                }
                VStack(alignment: .leading, spacing: theme.metrics.medium) {
                    HStack {
                        Text("匹配条件").font(theme.fonts.cardTitle)
                        Spacer()
                        Text("同栏匹配任一项，各栏同时满足", tableName: "Rules").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    }
                    RuleApplicationField(lookup: model.ruleApplications, rule: $draft, entry: $entry,
                                         error: $error, height: height, focus: $focus,
                                         include: request.fromConnection ? $includeApp : nil)
                        .id(RuleEditorField.apps)
                    addresses(height: height).id(RuleEditorField.hosts)
                    ports.id(RuleEditorField.ports)
                }
            }
            .background {
                RuleEditorKeys { field in
                    guard !busy, review == nil, included(field) else { return false }
                    focus = field
                    return true
                }
            }
            .onChange(of: focus) { _, field in
                if let field { scroll.scrollTo(field) }
            }
            .onAppear {
                focus = request.editingPorts ? .ports : includeApp ? .apps : .hosts
            }
            .onChange(of: entry.text) { error = nil }
            .sheet(isPresented: $picking) {
                ServiceLibrary(model: model, linked: draft.serviceIDs ?? [], attach: { ids in
                    draft.serviceIDs = (draft.serviceIDs ?? []) + ids
                    includeHost = true
                })
            }
            .sheet(item: $inspecting) { selection in
                ServiceLibrary(model: model, inspect: selection.id)
            }
            .onChange(of: exclusions) { error = nil }
            .onChange(of: hosts) { error = nil }
            .onChange(of: draft) { error = nil }
            .onChange(of: [includeApp, includeHost, includePort]) { error = nil }
            .alert(String(localized: "移除最后一个服务后将不再限制目标地址。", table: "Rules"),
                   isPresented: Binding(get: { broadened != nil }, set: { if !$0 { broadened = nil } }),
                   presenting: broadened) { rule in
                Button("取消", role: .cancel) {}
                Button("保存") { persist(rule) }
            }
            .popover(item: $review) { rule in
                VStack(alignment: .leading, spacing: 12) {
                    Text("请核对新识别的应用和通配范围", tableName: "Rules").font(theme.fonts.section)
                    RuleRecognitionList(items: rule.applications.map(\.summary))
                    HStack {
                        Spacer()
                        Button(String(localized: "返回编辑", table: "Rules")) { review = nil }.buttonStyle(.waylineSecondary)
                        Button(String(localized: "确认并保存", table: "Rules")) {
                            review = nil
                            confirmDestination(rule)
                        }.buttonStyle(.waylinePrimary).keyboardShortcut("s").disabled(busy)
                    }
                }.padding(theme.metrics.large)
            }
        }
    }

    private func included(_ field: RuleEditorField) -> Bool {
        switch field {
        case .apps: includeApp
        case .hosts: includeHost
        case .ports: includePort
        }
    }

    private var editorTitle: String {
        if request.fromConnection { return String(localized: "创建分流规则", table: "Connections") }
        if personal.value.editableRules.rule(id: draft.id) != nil {
            return String(localized: "编辑分流规则", table: "Rules")
        }
        if let group = request.parent {
            return String(localized: "在「\(group.name)」中新建规则", table: "Rules")
        }
        return String(localized: "添加分流规则", table: "Rules")
    }

    private func selectRange(_ choice: RuleAddressRange) {
        let previous = selectedRange?.addresses ?? []
        var values = PersonalRule.values(hosts)
        if values.starts(with: previous) { values.removeFirst(previous.count) }
        let selected = choice.addresses
        values.removeAll { selected.contains($0) }
        hosts = (selected + values).joined(separator: "\n")
        selectedRange = choice
        includeHost = true
    }

    private func addresses(height: CGFloat) -> some View {
        let report = RuleInputReport(hosts: includeHost ? hosts : "")
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                RuleFieldLabel(field: .hosts, include: request.fromConnection ? $includeHost : nil)
                Spacer()
                Button(String(localized: "关联服务", table: "Rules"), systemImage: "plus") { picking = true }
                    .buttonStyle(.waylineGhost)
                if request.ranges.count > 1 {
                    Spacer()
                    WaylinePickerMenu(style: .compact) {
                        ForEach(request.ranges, id: \.self) { choice in
                            Button { selectRange(choice) } label: {
                                if includeHost && selectedRange == choice && PersonalRule.values(hosts).starts(with: choice.addresses) {
                                    Label(choice.menuTitle, systemImage: "checkmark")
                                } else { Text(verbatim: choice.menuTitle) }
                            }
                        }
                    } label: { Text("选择域名范围", tableName: "Connections") }
                }
            }
            if includeHost, let ids = draft.serviceIDs {
                ServiceTags(services: personal.value.services, ids: ids, inspect: { inspecting = ServiceInspection(id: $0) }) { id in
                    draft.removeService(id)
                    if !draft.hasServices { exclusions = ""; expanded = false; removedService = true }
                }
                Text("自定义地址", tableName: "Rules").font(theme.fonts.label)
            }
            RuleTextField(title: String(localized: "目标地址"), hint: "example.org; *.example.org; 192.0.2.0/24",
                          text: $hosts, field: .hosts, focus: $focus, issue: report.issue)
                .frame(height: height).disabled(!includeHost)
            if !draft.hasServices || !hosts.isEmpty { RuleFeedback(report: report) }
            if includeHost && draft.hasServices { exclusionField(height) }
            if includeHost, let selectedRange, let hint = selectedRange.hint,
               PersonalRule.values(hosts).starts(with: selectedRange.addresses) {
                Text(hint).font(theme.fonts.compactBody).foregroundStyle(theme.colors.accent)
            }
        }
    }

    private func exclusionField(_ height: CGFloat) -> some View {
        let input = RuleInputReport(hosts: exclusions)
        return DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                RuleTextField(title: String(localized: "已排除地址", table: "Rules"), hint: "login.example.org; 192.0.2.12",
                              text: $exclusions, issue: input.issue).frame(height: height)
                if !exclusions.isEmpty { RuleFeedback(report: input) }
                Text("IP 排除仅在连接已有目标 IP 时生效。要从服务范围中排除某个域名，请直接添加该域名。", tableName: "Rules")
                    .font(theme.fonts.compactBody).foregroundStyle(.secondary)
            }
        } label: {
            HStack {
                Text("已排除地址", tableName: "Rules").font(theme.fonts.label)
                WaylineCountBadge(RuleInputReport.addresses(exclusions).count, inline: true)
                Spacer()
                Text("仅对关联服务生效", tableName: "Rules").foregroundStyle(.secondary)
            }
        }.padding(9).waylineCardSurface(.compact)
    }

    private var portIssue: String? {
        var check = PersonalRule()
        check.name = "端口"
        check.exit = .direct
        check.ports = draft.ports
        return includePort && !draft.ports.isEmpty ? check.issue : nil
    }

    private var ports: some View {
        WaylineFormField(title: nil) {
            HStack(spacing: theme.metrics.medium) {
                RuleFieldLabel(field: .ports, include: request.fromConnection ? $includePort : nil)
                WaylineField(focused: focus == .ports, issue: portIssue) {
                    TextField(String(localized: "任意端口", table: "Rules"), text: $draft.ports)
                        .focused($focus, equals: .ports).accessibilityLabel("目标端口")
                        .help(String(localized: "用 / 分隔端口，用 - 表示范围，如 80/443/8000-8100", table: "Rules"))
                }.disabled(!includePort)
                Text("协议").font(theme.fonts.label).fixedSize().padding(.leading, 12)
                WaylineSegments(title: String(localized: "协议"), values: PersonalRule.Transport.allCases,
                                selection: $draft.transport, subdued: true) { $0.localizedTitle }
                    .frame(width: 218)
            }
        }
    }

    private var editedGroup: PersonalRule? {
        guard var group = request.parent else { return nil }
        group.exit = draft.exit
        return group
    }

    private var exitField: some View {
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack {
                Text("流量出口", tableName: "Rules").font(theme.fonts.cardTitle)
                RuleExitHelp()
                Spacer()
                CompareRuleButton(model: model, rule: $draft) { request.checkSelection = $0.isCurrent }
            }
            RuleOutletCard(model: model, rule: draft, compact: true, owner: request.parent,
                           showOwner: request.parent.map { _ in { viewingGroup = true } }) { request.checkSelection = nil; draft.exit = $0 }
                .popover(isPresented: $viewingGroup) {
                    if let group = editedGroup {
                        WaylineHelpPopover(title: group.name, width: 380) {
                            Text("组内所有规则共用此出口。", tableName: "Rules")
                            RuleOutletCard(model: model, rule: group, compact: true) { request.checkSelection = nil; draft.exit = $0 }
                        }
                    }
                }
            if let group = request.parent, draft.exit != group.exit {
                Text("保存时将同时更改整个规则组的出口。", tableName: "Rules").foregroundStyle(theme.colors.warning)
            }
        }
    }

    private var previewButton: some View {
        Button("匹配预览", systemImage: "eye") {
            showingPreview = true
        }.buttonStyle(.waylineGhost).controlSize(.regular)
            .popover(isPresented: $showingPreview) {
                WaylineHelpPopover(title: String(localized: "匹配预览"), width: 430) {
                    RulePreview(text: preview() ?? String(localized: "请先检查匹配条件并选择出口。", table: "Rules"))
                }
            }
    }

    private var help: some View {
        WaylineHelpPopover(title: String(localized: "匹配条件")) {
            Text("至少设置一个条件。留空表示任意，同一栏内匹配任一项即可，已设置的各栏需同时满足。", tableName: "Rules")
            if request.fromConnection { Text("勾选要沿用的连接条件，协议可单独设置。", tableName: "Rules") }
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
        if includeHost && RuleInputReport(hosts: hosts).issue != nil { return nil }
        var copy = draft
        var input = entry
        if includeApp {
            guard (try? input.apply(to: &copy, using: model.ruleApplications)) != nil, input.pending.isEmpty else { return nil }
        }
        if includeHost && draft.hasServices && RuleInputReport(hosts: exclusions).issue != nil { return nil }
        let rule = resolved(copy)
        guard rule.issue == nil else { return nil }
        if rule.missingServiceData {
            let missing = (rule.serviceIDs ?? []).filter { !personal.value.services.contains($0) }
            return String(localized: "缺少服务数据 · \(missing.joined(separator: "、"))", table: "Rules")
        }
        return model.core.preview(rule, target: model.outlet(request.parent?.exit ?? rule.exit).title)
    }

    private func save() {
        guard !saving && !personal.busy else { return }
        var copy = draft
        var needsReview = false
        if includeApp {
            var input = entry
            do {
                needsReview = try input.apply(to: &copy, using: model.ruleApplications)
            } catch {
                focus = .apps
                self.error = RuleInputReport(entry, rule: draft).issue == nil ? sourceMessage(error) : nil
                return
            }
            if !input.pending.isEmpty {
                draft = copy
                entry = input
                focus = .apps
                error = String(localized: "请选择或移除未确定的应用。", table: "Rules")
                return
            }
        }
        if includeHost, RuleInputReport(hosts: hosts).issue != nil {
            focus = .hosts
            error = nil
            return
        }
        if includeHost, draft.hasServices, let issue = RuleInputReport(hosts: exclusions).issue {
            expanded = true
            error = issue
            return
        }
        let rule = resolved(copy)
        if let issue = rule.issue {
            if issue == portIssue { focus = .ports; error = nil }
            else { error = issue }
            return
        }
        let changingGroup = request.parent.map { $0.enabled && $0.exit != rule.exit } ?? false
        if model.outlet(rule.exit).invalid && (rule.enabled || changingGroup) {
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
