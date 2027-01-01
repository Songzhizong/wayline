import SwiftUI
import WaylineApplication
import WaylineDomain

extension SelectionSession {
    func member(_ item: SelectionChoice, in group: ProxyGroup) -> ProxyMember? {
        group.members.first { member in
            guard let key = model.globalID(for: member) else { return false }
            return key == item.id
        }
    }

    func groups(for item: SelectionChoice) -> [ProxyGroup] {
        let snapshot = model.proxies
        return snapshot.groups.filter { group in
            guard group.mode == .select, let member = member(item, in: group) else { return false }
            return snapshot.selected(group)?.id != member.id &&
                snapshot.canChoose(member.id, in: group.id, state: model.settings.state)
        }.sorted { $0.id == request.group && $1.id != request.group }
    }

    func canSwitchOrigin(to item: SelectionChoice) -> Bool {
        guard let origin = request.group, request.fill == nil else { return false }
        return groups(for: item).contains { $0.id == origin }
    }

    var actualNode: SelectionChoice? {
        guard let chosen, chosen.choice.reference, chosen.matches, valid(chosen.choice),
              let hops = chosen.report?.hops, let first = hops.first?.identities.first,
              hops.allSatisfy({ $0.identities.first == first }) else { return nil }
        return catalog.first { $0.id == first && !$0.reference && $0.exit != nil && valid($0) }
    }
}

private extension PersonalRule {
    var isSingleService: Bool {
        serviceIDs?.count == 1 && addresses.isEmpty && applications.isEmpty &&
            ports.isEmpty && transport == .any && excludedAddresses?.isEmpty != false
    }
}

extension SelectionSession {
    // Only a single, unambiguous service or exact host can bypass the editor.
    func simpleChange(_ item: SelectionChoice) -> RuleSheet? {
        guard !model.personal.paused, !item.reference, !item.tcpOnly,
              let host = ServiceSelection.host(target), let selection = adoption(item) else { return nil }
        let library = model.personal.value
        let rows = library.editableRules
        let matches = ServiceSelection.related(rows, service: service, host: host)
        guard matches.count <= 1 else { return nil }
        if let service, services.entries[service]?.contains(where: { $0.matches(host) }) != true { return nil }
        var draft: PersonalRule
        if let match = matches.first {
            let exact = service == nil && !match.hasServices && match.addresses.count == 1 &&
                match.applications.isEmpty && match.ports.isEmpty && match.transport == .any
            guard exact || (match.isSingleService && match.serviceIDs?.first == service),
                  model.personal.coverage[match.id] == nil else { return nil }
            guard let savedRule = rows.rule(id: match.id) else { return nil }
            draft = savedRule
            draft.hasCustomExit = rows.parent(of: match.id) != nil
            draft.exit = selection.exit
        } else {
            guard var new = try? ServiceSelection.draft(target, service: service, exit: selection.exit, tcpOnly: false)
            else { return nil }
            if let service { new.name = services.name(service) }
            draft = services.resolving(new)
        }
        guard draft.issue == nil, !draft.missingServiceData else { return nil }
        return RuleSheet(rule: draft, revision: library.ruleSet.revision,
                         parent: rows.parent(of: draft.id), checkSelection: selection.isCurrent)
    }

    var destination: String { service.map(services.name) ?? ServiceSelection.host(target) ?? target.name }

    func apply(_ change: RuleSheet, to item: SelectionChoice) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        message = nil
        do {
            let personal = model.personal
            guard !personal.paused, change.revision == personal.value.ruleSet.revision,
                  applicableChoice?.id == item.id else { throw SourceIssue.stale }
            var updated = personal.value.editableRules
            var draft = change.rule
            if change.parent?.enabled != false { draft.enabled = true }
            try change.store(draft, in: &updated)
            // Evaluate the proposed order (including re-enabled rules) before writing.
            let proposed = updated
            let id = draft.id
            let enabling = !change.rule.enabled && draft.enabled
            let overlap = await Task.detached {
                RuleCoverage.firstOverlap(for: id, in: proposed, includingLater: enabling)
            }.value
            guard !personal.paused, change.revision == personal.value.ruleSet.revision,
                  change.checkSelection?() == true, valid(item) else { throw SourceIssue.stale }
            if let overlap {
                message = selectionText("与已有规则的匹配范围重叠") + " · " + overlap.name
                confirming = nil
                applying = item
                return
            }
            try await personal.saveRules(updated, revision: change.revision)
            savedRevision = personal.value.ruleSet.revision
            saved = draft.id
            confirming = nil
        } catch { message = sourceMessage(error) }
    }
}

struct SelectionMemberChange: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let run: SelectionSession
    let change: RuleSheet

    var body: some View {
        let rows = run.model.personal.value.editableRules
        let group = rows.parent(of: change.rule.id)
        let current = group?.id == change.parent?.id && change.revision == run.model.personal.value.ruleSet.revision &&
            change.checkSelection?() == true
        FrostDialog(size: .standard, title: String(format: selectionText("为 %@ 更换出口"), run.destination),
            subtitle: "", symbol: "arrow.triangle.branch",
            icon: AnyView((change.rule.isGroup ? RoutingGlyph.ruleGroup : .rule).image), tint: theme.colors.mint,
            leadingAction: AnyView(Button(selectionText("编辑规则…")) {
                run.confirming = nil
                run.applying = run.chosen?.choice
            }.buttonStyle(.waylineGhost)),
            error: current ? run.message : selectionText("来源、依赖或运行环境已变化，请重新检测。"),
            busy: run.saving, enabled: current, cancel: { dismiss() },
            primary: selectionText(group?.enabled == false ? "保存" : change.rule.enabled ? "应用" : "启用并应用"), submit: {
                if let item = run.chosen?.choice { Task { await run.apply(change, to: item) } }
            }) {
            if let group, let chosen = run.chosen {
                HStack {
                    Text(selectionText("新出口")).foregroundStyle(theme.colors.muted)
                    ChoiceLabel(item: chosen.choice, model: run.model)
                    Text(chosen.choice.source).foregroundStyle(theme.colors.muted).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(chosen.response).monospacedDigit().fixedSize()
                }.padding(10).waylineCardSurface(.compact)
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(format: selectionText("仅为 %@ 设置自定义出口，保留在「%@」组内。"), run.destination, group.name))
                    let others = group.members.filter { $0.id != change.rule.id }.map(\.name)
                    let names = (1...2).contains(others.count) ? ListFormatter.localizedString(byJoining: others) : selectionText("其他成员")
                    Text(String(format: selectionText(group.enabled ? "%@保持不变。" : "该组仍停用，%@保持不变。"), names))
                        .foregroundStyle(theme.colors.muted)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private extension RuleOutlet {
    var selectionTitle: String { detail.isEmpty ? displayTitle : displayTitle + " · " + detail }
}

struct SelectionApply: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let run: SelectionSession
    let item: SelectionChoice
    @ViewState private var selected: UUID?
    @ViewState private var whole = false
    @ViewState private var inspect = false
    @ViewState private var editing: RuleSheet?
    @ViewState private var error: String?
    @ViewState private var revision: UUID?
    private var model: OverviewModel { run.model }
    private var rows: [PersonalRule] { model.personal.value.editableRules }
    private var host: String { ServiceSelection.host(run.target) ?? "" }
    private var matches: [PersonalRule] { ServiceSelection.related(rows, service: run.service, host: host) }
    private var owner: PersonalRule? { selected.flatMap { rows.parent(of: $0) } }
    private var rule: PersonalRule? { selected.flatMap { rows.rule(id: $0) } }
    private var current: Bool { revision == model.personal.value.ruleSet.revision && run.valid(item) && run.ready }

    var body: some View {
        FrostDialog(size: .standard, title: selectionText("为服务设置分流"), subtitle: "", symbol: "arrow.triangle.branch",
                    icon: AnyView(RoutingGlyph.rule.image), tint: theme.colors.mint, error: current ? error : selectionText("来源、依赖或运行环境已变化，请重新检测。"),
                    enabled: current && item.exit != nil, cancelTitle: selectionText("返回检测结果"),
                    cancel: { dismiss() }, primary: selectionText("下一步"), submit: next) {
            VStack(spacing: 12) {
                WaylineInfoRow(selectionText("目标服务"), column: 92) {
                    ServiceIcon(item: run.target, size: 22)
                    Text(run.service.map(run.services.name) ?? host)
                    Spacer()
                    if run.service != nil {
                        Button(selectionText("查看匹配范围")) { inspect = true }.buttonStyle(.waylineGhost)
                    }
                }
                Divider()
                WaylineInfoRow(selectionText("选中出口"), column: 92) {
                    ChoiceLabel(item: item, model: model, subtitle: true)
                    Spacer()
                    if let row = run.chosen, let value = row.result, value.code > 0 {
                        Text(verbatim: row.response + " · HTTP \(value.code)").fixedSize()
                    }
                }
            }.padding(12).waylineCardSurface(.compact)
            Text(selectionText(run.service == nil ? "新规则只匹配原始主机，不能限定网址路径。" : "服务规则覆盖服务库中的地址，本次只检测了一个网址。"))
                .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            if item.tcpOnly { WaylineNotice(selectionText("SSH 仅支持 TCP。请确认协议范围，未匹配的 UDP 将继续匹配后续规则。")) }
            Text(selectionText("应用范围")).font(theme.fonts.section)
            if let message = run.message { WaylineNotice(message) }
            if model.personal.paused { WaylineNotice(selectionText("分流规则已暂停，保存后不会生效。")) }
            if !matches.isEmpty {
                WaylinePicker(title: selectionText("相关规则"), selection: $selected,
                    choices: [(nil, selectionText("新建独立规则"))] + matches.map { (Optional($0.id), title($0)) })
                    .onChange(of: selected) { whole = false }
            }
            if let rule {
                Text(conditions(rule)).font(theme.fonts.compactBody).textSelection(.enabled)
                if let warning = model.personal.coverage[rule.id], let previous = rows.rule(id: warning.earlier) {
                    WaylineNotice(selectionText("前序规则可能覆盖此项") + " · " + previous.name)
                }
                if let owner {
                    let status = owner.enabled
                        ? String(format: selectionText("%d 条启用的成员规则"), owner.members.filter(\.enabled).count)
                        : String(localized: "规则组已停用", table: "Rules")
                    Text(owner.name + " · " + status)
                    VStack(spacing: 0) {
                        option(false, rule.isSingleService ? "仅为此服务设置出口" : "仅调整这条规则的全部条件", "保留组内位置、匹配条件和启停状态。")
                        Divider()
                        if !rule.hasCustomExit {
                            option(true, "更换整个组的出口", "只影响跟随规则组的成员。")
                        }
                    }.waylineCardSurface(.dialogList)
                }
                Text(selectionText("变更预览")).font(theme.fonts.section)
                WaylineInfoRow(whole ? owner?.name ?? rule.name : rule.name, column: 106) {
                    Text(model.outlet(whole ? owner?.exit : rule.exit).selectionTitle)
                    Image(systemName: "arrow.right")
                    Text(model.outlet(item.exit).selectionTitle).foregroundStyle(theme.colors.accent)
                }
                if let owner {
                    let others = (whole ? owner.followingMembers : owner.members).filter { $0.id != rule.id }.map(\.name).joined(separator: " · ")
                    if !others.isEmpty {
                        WaylineInfoRow(others, value: whole ? model.outlet(item.exit).selectionTitle : selectionText("保持不变"), column: 230)
                    }
                }
            } else {
                Text(selectionText("新规则将追加到末尾，请核对重复条件和前序覆盖。")).foregroundStyle(theme.colors.muted)
            }
        }
        .onAppear {
            if revision == nil {
                revision = model.personal.value.ruleSet.revision
                let singles = matches.filter {
                    rows.parent(of: $0.id) == nil && $0.isSingleService && $0.serviceIDs?.first == run.service
                }
                if singles.count == 1 { selected = singles[0].id }
                else if matches.count == 1, let match = matches.first {
                    // A broad rule that also includes this address needs an explicit choice.
                    let exact = run.service == nil && !match.hasServices && match.addresses.count == 1 &&
                        match.applications.isEmpty && match.ports.isEmpty && match.transport == .any
                    if (match.isSingleService && match.serviceIDs?.first == run.service) || exact { selected = match.id }
                }
            }
        }
        .sheet(isPresented: $inspect) { ServiceLibrary(model: model, inspect: run.service) }
        .sheet(item: $editing, onDismiss: { if run.saved != nil { dismiss() } }) { request in
            if request.rule.isGroup { RuleGroupEditor(model: model, request: request, completed: saved) }
            else { PersonalRuleEditor(model: model, request: request, completed: saved) }
        }
    }

    private func title(_ row: PersonalRule) -> String {
        let group = rows.parent(of: row.id)
        let position = (rows.topLevelIndex(of: row.id) ?? 0) + 1
        return ["#\(position)", group?.name, row.name].compactMap { $0 }.joined(separator: " · ")
    }

    private func conditions(_ rule: PersonalRule) -> String {
        var values = (rule.serviceIDs ?? []).map(run.services.name) + rule.addresses
        values += (rule.excludedAddresses ?? []).map { "− " + $0 }
        values += rule.applications.map(\.value)
        values += [rule.transport.localizedTitle, rule.ports]
        if !rule.enabled || owner?.enabled == false { values.append(selectionText("已停用")) }
        return values.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func option(_ value: Bool, _ title: String, _ subtitle: String) -> some View {
        Button { whole = value } label: {
            HStack {
                Image(systemName: whole == value ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(whole == value ? theme.colors.accent : theme.colors.muted)
                VStack(alignment: .leading) {
                    Text(selectionText(title)).fontWeight(.medium)
                    Text(selectionText(subtitle)).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
                Spacer(minLength: 0)
            }.padding(12).background(whole == value ? theme.colors.accent.opacity(0.1) : .clear).contentShape(Rectangle())
        }.buttonStyle(.waylineRow)
    }

    private func next() {
        guard current, let revision, let selection = run.adoption(item) else { return }
        let exit = selection.exit
        do {
            var draft: PersonalRule
            var parent: PersonalRule?
            if let rule {
                if whole, let owner { draft = owner }
                else {
                    draft = rule
                    parent = owner
                    draft.hasCustomExit = owner != nil
                }
                draft.exit = exit
            } else {
                draft = try ServiceSelection.draft(run.target, service: run.service, exit: exit, tcpOnly: item.tcpOnly)
                if let service = run.service { draft.name = run.services.name(service) }
                draft = run.services.resolving(draft)
            }
            editing = RuleSheet(rule: draft, revision: revision, parent: parent, checkSelection: selection.isCurrent)
        } catch { self.error = sourceMessage(error) }
    }

    private func saved(_ id: UUID) {
        run.savedRevision = model.personal.value.ruleSet.revision
        run.saved = id
    }
}

struct SelectionSwitch: View {
    @Environment(\.dismiss) private var dismiss
    let run: SelectionSession
    let item: SelectionChoice
    @ViewState private var key = ""
    private var groups: [ProxyGroup] { run.groups(for: item) }
    private var group: ProxyGroup? { groups.first { $0.id == key } }

    var body: some View {
        FrostDialog(size: .standard, title: selectionText("切换策略组节点"), subtitle: "",
                    symbol: "square.3.layers.3d", icon: AnyView(RoutingGlyph.group.image), enabled: group != nil && run.valid(item) && run.ready,
                    cancelTitle: selectionText("返回检测结果"), cancel: { dismiss() },
                    primary: selectionText("切换节点"), submit: confirm) {
            WaylinePicker(title: String(localized: "策略组"), selection: $key, choices: groups.map { ($0.id, $0.name) })
            if let group {
                let selected = run.model.proxies.selected(group)
                let id = selected.flatMap { run.model.globalID(for: $0) }
                let previous = run.rows.first { $0.id == id }
                let comparable = previous?.matches == true && run.chosen?.matches == true && previous?.batch == run.chosen?.batch
                VStack(spacing: 12) {
                    WaylineInfoRow(selectionText("当前节点"), column: 90) {
                        if let old = run.catalog.first(where: { $0.id == id }) { ChoiceLabel(item: old, model: run.model, subtitle: true) }
                        else { Text(run.model.proxies.selectionLabel(group)) }
                        Spacer()
                        if comparable { Text(previous?.response ?? "—") }
                    }
                    Divider()
                    WaylineInfoRow(selectionText("切换到"), column: 90) {
                        ChoiceLabel(item: item, model: run.model, subtitle: true)
                        Spacer()
                        if comparable { Text(run.chosen?.response ?? "—").fontWeight(.semibold) }
                    }
                    Divider()
                    HStack {
                        ServiceIcon(item: run.target, size: 20)
                        Text(run.target.name).lineLimit(1)
                        Spacer()
                        if comparable, let before = previous?.result, let after = run.chosen?.result {
                            Text(verbatim: "HTTP \(before.code) → HTTP \(after.code)")
                        } else if let value = run.chosen?.result, value.code > 0 {
                            Text(verbatim: "HTTP \(value.code)")
                        }
                    }
                }.padding(12).waylineCardSurface(.compact)
                WaylineNotice(selectionText("所有使用此策略组的新连接都可能改走新节点。"), title: selectionText("影响整个策略组"))
                if item.exit != nil {
                    Button(selectionText("仅为此服务设置分流…")) {
                        dismiss()
                        run.applying = item
                    }.buttonStyle(.waylineGhost)
                }
            } else if groups.isEmpty || !key.isEmpty || !run.valid(item) {
                WaylineNotice(selectionText("来源、依赖或运行环境已变化，请重新检测。"))
            }
        }.onAppear {
            if groups.count == 1 || run.canSwitchOrigin(to: item) { key = groups.first?.id ?? "" }
        }
    }

    private func confirm() {
        guard run.ready, run.valid(item), let group, let member = run.member(item, in: group) else { return }
        run.model.select(member, in: group, using: run.model.proxies)
        dismiss()
    }
}

private enum SelectionRulesKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
    var openSelectionRules: @MainActor () -> Void {
        get { self[SelectionRulesKey.self] }
        set { self[SelectionRulesKey.self] = newValue }
    }
}

struct SelectionSaved: View {
    @Environment(\.openSelectionRules) private var openRules
    @Environment(\.dismiss) private var dismiss
    let run: SelectionSession
    let id: UUID
    private var model: OverviewModel { run.model }
    @ViewState private var missing: Set<UUID>?

    var body: some View {
        let check = VerificationCheck(model, request: .init(id: id), missing: missing ?? [])
        let current = run.savedRevision == model.personal.value.ruleSet.revision
        let verified = missing != nil && current && check.issue == nil && (model.local == nil || model.effective?.ruleRevision == run.savedRevision)
        WaylineScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(check.rule.name).font(.headline)
                WaylineInfoRow(selectionText("出口"), value: check.outlet.selectionTitle)
                if !current { WaylineNotice(selectionText("规则已变更，请重新核对。")) }
                else if let message = model.local?.message { WaylineNotice(message, kind: .error, title: selectionText("已保存，应用失败")) }
                else if let issue = check.issue { WaylineNotice(issue, title: selectionText("已保存")) }
                else if verified {
                    WaylineNotice(selectionText("请回到原应用重试。"), kind: .success,
                                  title: selectionText(model.local == nil ? "模拟保存" : "已应用"))
                } else { WaylineLoadingState(selectionText("已保存，正在应用"), style: .inline) }
                if let overlap = check.overlap { WaylineNotice(overlap) }
                if let target = run.monitoredTarget {
                    HStack {
                        Text(String(format: selectionText("概览仍使用指定出口检测 %@。"), target.name))
                            .font(.callout).foregroundStyle(.secondary)
                        Button(selectionText("编辑检测设置")) { run.editingService = target }
                            .buttonStyle(.waylineGhost).fixedSize()
                    }
                }
            }.padding(.horizontal, 24)
        }
        .task(id: model.personal.value.ruleSet.revision) {
            let rules = model.personal.value.editableRules.rule(id: id).map { [$0].resolvedRules } ?? []
            let unavailable = await RulesView.unavailableBundles(in: rules)
            if !Task.isCancelled { missing = unavailable }
        }
        DialogFooter {
            HStack {
                Button(selectionText("查看规则")) {
                    model.ruleJump = id
                    dismiss()
                    openRules()
                }.buttonStyle(.waylineGhost)
                Spacer()
                if verified { Button(VerificationButton.title) {
                    model.verificationJump = .init(id: id)
                    dismiss()
                    openRules()
                }.buttonStyle(.waylineGhost) }
                Button("完成") { dismiss() }.buttonStyle(.waylinePrimary).keyboardShortcut(.defaultAction)
            }
        }
    }
}
