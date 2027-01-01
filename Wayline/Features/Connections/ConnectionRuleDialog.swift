import SwiftUI
import WaylineDomain

struct ConnectionRuleDialog: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let request: ConnectionRuleRequest
    let completed: (UUID) -> Void
    let verify: ((VerificationRequest) -> Void)?
    @ViewState private var showingMatch = false
    @ViewState private var selected: String
    @ViewState private var range: RuleAddressRange?
    @ViewState private var addApp: Bool
    @ViewState private var useSubnet = false
    @ViewState private var subnet = ""
    @ViewState private var disconnect = false
    @ViewState private var saving = false
    @ViewState private var error: String?
    @ViewState private var editing: RuleSheet?
    @ViewState private var didSaveEdit = false

    init(model: OverviewModel, request: ConnectionRuleRequest, verify: ((VerificationRequest) -> Void)? = nil, completed: @escaping (UUID) -> Void) {
        self.model = model
        self.request = request
        self.completed = completed
        self.verify = verify
        let rules = request.candidates.filter { !$0.supportsQuickBlock }
        let initial = rules.count == 1 ? rules.first : nil
        _selected = State(initialValue: initial?.id.uuidString ?? "")
        _range = State(initialValue: request.ranges.first)
        _addApp = State(initialValue: request.action == .join && request.ranges.isEmpty)
    }

    private var blocking: Bool { request.action == .block }
    private var target: PersonalRule? {
        if blocking {
            return request.rules.first(where: \.supportsQuickBlock)
        }
        return selectedRule(selected)
    }

    private func selectedRule(_ key: String) -> PersonalRule? {
        request.candidates.first { $0.id.uuidString == key && !$0.supportsQuickBlock }
    }

    private func proposal(_ target: PersonalRule) throws -> ConnectionRuleChange {
        let addition: PersonalRule.Addition
        if addApp, let app = request.application {
            addition = .application(app, identifier: request.item.process.bundleID)
        } else if !addApp {
            addition = .address(try request.addressRange(range, subnet: useSubnet ? subnet : nil))
        } else {
            throw SourceIssue.invalid(String(localized: "此连接缺少可用的匹配条件。", table: "Connections"))
        }
        let current = model.personal.value.editableRules
        guard model.personal.value.ruleSet.revision == request.revision,
              let refreshed = current.rule(id: target.id) else { throw SourceIssue.stale }
        return try ConnectionRuleChange(rules: current, target: refreshed, addition: addition, knownAddresses: request.knownAddresses)
    }

    var body: some View {
        content.sheet(item: $editing, onDismiss: {
            if didSaveEdit { dismiss() }
        }) { sheet in
            PersonalRuleEditor(model: model, request: sheet) { id in
                didSaveEdit = true
                completed(id)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let target {
            dialog(target)
        } else if !blocking && request.candidates.contains(where: { !$0.supportsQuickBlock }) {
            FrostDialog(size: .standard, title: String(localized: "加入已有规则", table: "Connections"),
                        subtitle: request.context, symbol: "folder.badge.plus", icon: AnyView(RoutingGlyph.rule.image), tint: theme.colors.mint,
                        enabled: false, cancel: { dismiss() }, primary: String(localized: "加入规则", table: "Connections"), submit: {}) {
                rulePicker(nil)
            }
        } else {
            FrostDialog(size: .small, title: String(localized: "加入已有规则", table: "Connections"),
                        subtitle: "", symbol: "folder.badge.plus", icon: AnyView(RoutingGlyph.rule.image), cancel: { dismiss() },
                        primary: String(localized: "创建分流规则", table: "Connections"), submit: { editing = request.editor }) {
                Text("暂无可加入的普通规则。可从此连接创建规则，或通过「拦截目标」加入拦截名单。", tableName: "Connections")
            }
        }
    }

    private func dialog(_ rule: PersonalRule) -> some View {
        let result = Result { try proposal(rule) }
        let change = try? result.get()
        let missingData = change?.rule.missingServiceData == true
        let limited = change?.narrows == true
        let duplicate = change?.duplicate == true
        let title = blocking ? String(localized: "拦截目标", table: "Connections") : String(localized: "加入已有规则", table: "Connections")
        let subtitle = blocking ? String(localized: "将所选地址加入分流规则「\(rule.name)」", table: "Connections") : request.context
        let primary: String
        if blocking { primary = String(localized: "确认拦截", table: "Connections") }
        else if duplicate { primary = String(localized: "已覆盖", table: "Connections") }
        else if limited, addApp, let app = request.application {
            let label = PersonalRule.ApplicationInput.condition(app).displayValue
            primary = String(localized: "限制为 \(label)", table: "Connections")
        } else if limited { primary = String(localized: "限制目标范围", table: "Connections") }
        else { primary = addApp ? String(localized: "加入应用", table: "Connections") : String(localized: "加入地址", table: "Connections") }
        let invalid = !blocking && rule.participates(in: request.rules.parent(of: rule.id)) && model.outlet(rule.exit).invalid
        return FrostDialog(size: .standard, title: title, subtitle: subtitle,
                           symbol: blocking ? "nosign" : "folder.badge.plus",
                           icon: blocking ? nil : AnyView(RoutingGlyph.rule.image),
                           tint: blocking ? theme.colors.error : theme.colors.mint,
                           leadingAction: blocking ? nil : AnyView(editButton(rule, proposed: change?.rule)),
                           error: error, busy: saving || model.personal.busy, destructive: blocking,
                           enabled: change != nil && !duplicate && !missingData && !invalid,
                           cancel: { dismiss() }, primary: primary, submit: {
            if let change { save(change) }
        }) {
            if !blocking { rulePicker(rule) }
            if addApp {
                if let app = request.application {
                    HStack {
                        ConnectionIcon(process: request.item.process, size: 24)
                        Text(PersonalRule.ApplicationInput.condition(app).displayValue).lineLimit(1).truncationMode(.middle)
                            .font(theme.fonts.label).help(app.value)
                        Spacer()
                        Text(app.scopeTitle).foregroundStyle(theme.colors.muted)
                    }.padding(theme.metrics.medium).waylineCardSurface(.compact)
                }
            } else if !request.ranges.isEmpty {
                addressPicker
            }
            if blocking {
                Text("适用于所有应用和端口，覆盖所有代理模式。", tableName: "Connections")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                if !duplicate && request.item.ended == nil && model.connections.active.contains(where: { $0.id == request.item.id }) {
                    Toggle(String(localized: "同时断开当前连接", table: "Connections"), isOn: $disconnect).waylineCheckbox()
                }
            }
            if !blocking, let change, !duplicate { impact(rule, change: change) }
            if case .failure(let issue) = result {
                WaylineNotice(sourceMessage(issue))
            } else if missingData {
                let missing = (rule.serviceIDs ?? []).filter { !model.personal.value.services.contains($0) }
                WaylineNotice(String(localized: "缺少服务数据 · \(missing.joined(separator: "、"))", table: "Rules"))
            } else if invalid {
                WaylineNotice(String(localized: "请先修复失效出口。", table: "Rules"))
            } else if change?.restoresExcluded == true {
                WaylineNotice(String(localized: "确认后将以自定义地址重新纳入所选范围，保留原排除项。", table: "Rules"))
            } else if duplicate {
                WaylineNotice(String(localized: "规则已包含所选范围，无需重复添加。", table: "Connections"), kind: .info) {
                    if let verify {
                        Button(VerificationButton.title) {
                            let target = useSubnet ? request.item.ip.map { [$0] } : range?.addresses
                            dismiss()
                            verify(request.verification(for: rule, preferring: addApp ? [] : target))
                        }
                    }
                }
            }
            if model.personal.paused {
                WaylineNotice(String(localized: "分流规则已暂停，恢复后才会匹配。", table: "Connections"))
            } else if let change, let warning = request.warning(for: change.rule, in: model.personal.value.editableRules) {
                WaylineNotice(warning)
            }
        }
        .onChange(of: selected) { error = nil }
        .onChange(of: subnet) { error = nil }
        .onChange(of: useSubnet) { error = nil }
        .onChange(of: range) { error = nil }
        .onChange(of: addApp) { error = nil }
    }

    private func editButton(_ rule: PersonalRule, proposed: PersonalRule?) -> some View {
        Button(String(localized: "编辑规则…", table: "Rules")) {
            editing = RuleSheet(rule: proposed ?? rule, revision: request.revision, parent: request.rules.parent(of: rule.id))
        }.buttonStyle(.waylineGhost)
    }

    private func enabled(_ row: PersonalRule) -> Bool {
        row.participates(in: request.rules.parent(of: row.id))
    }

    private func rulePicker(_ rule: PersonalRule?) -> some View {
        let rules = request.candidates.filter { !$0.supportsQuickBlock }
        let choices = rules.map { $0.id.uuidString }
        let labels = Dictionary(uniqueKeysWithValues: rules.map { row in
            (row.id.uuidString, (request.rules.parent(of: row.id).map { $0.name + " › " } ?? "") + row.name)
        })
        return VStack(alignment: .leading, spacing: 10) {
            WaylineSearchPicker(title: String(localized: "分流规则"), placeholder: String(localized: "选择规则", table: "Connections"),
                                choices: choices, selection: $selected, labels: labels,
                                showsKey: false, selectsSingleResultOnSubmit: true, allowEmpty: false) { key, _ in
                guard let row = selectedRule(key) else { return AnyView(EmptyView()) }
                let exit = model.outlet(row.exit)
                return AnyView(HStack {
                    RuleIdentityIcon(rule: row, library: model.personal.value.services, size: 19)
                    Text(labels[key] ?? row.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if !enabled(row) {
                        Text("已停用").font(theme.fonts.caption).foregroundStyle(theme.colors.muted).fixedSize()
                    }
                    Text(exit.displayTitle).lineLimit(1).foregroundStyle(theme.colors.muted).help(exit.identifiedTitle)
                })
            }
            if let rule {
                let on = enabled(rule)
                HStack(alignment: .firstTextBaseline) {
                    WaylineStatusBadge(.init(on ? String(localized: "已启用") : String(localized: "已停用"),
                                             on ? .success : .neutral), style: .inline, marker: .dot).fixedSize()
                    Text(RuleMatchSummary(rule).summary(model.personal.value.services)).font(theme.fonts.compactBody)
                        .foregroundStyle(theme.colors.muted).fixedSize(horizontal: false, vertical: true)
                }
                if request.application != nil && !request.ranges.isEmpty {
                    Text("添加内容", tableName: "Connections").font(theme.fonts.label)
                    WaylineSegments(title: String(localized: "添加内容", table: "Connections"), values: [false, true], selection: $addApp) {
                        $0 ? String(localized: "应用程序") : String(localized: "目标地址")
                    }
                }
            }
        }
    }

    private func impact(_ rule: PersonalRule, change: ConnectionRuleChange) -> some View {
        let previous = RuleMatchSummary(rule)
        let updated = RuleMatchSummary(change.rule)
        let library = model.personal.value.services
        let before = addApp ? previous.applications : previous.targets(library)
        let after = addApp ? updated.applications : updated.targets(library)
        let outlet = model.outlet(rule.exit)
        let title = addApp ? String(localized: "应用范围将缩小", table: "Connections") : String(localized: "访问目标将缩小", table: "Connections")
        return VStack(alignment: .leading, spacing: theme.metrics.small) {
            VStack(alignment: .leading, spacing: theme.metrics.small) {
                HStack {
                    if change.narrows { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.colors.warning) }
                    Text(change.narrows ? title : String(localized: "加入后", table: "Connections")).font(theme.fonts.cardTitle)
                    Spacer(minLength: 0)
                    if !change.narrows {
                        let app = String(localized: "应用程序")
                        let addresses = String(localized: "自定义地址", table: "Rules")
                        let oldCount = addApp ? previous.apps.count : previous.addresses.count
                        let newCount = addApp ? updated.apps.count : updated.addresses.count
                        Text(verbatim: "\(addApp ? app : addresses)  \(oldCount) → \(newCount)").monospacedDigit()
                            .foregroundStyle(theme.colors.muted)
                    }
                }
                if change.narrows {
                    HStack {
                        Text(before)
                        Image(systemName: "arrow.right").foregroundStyle(theme.colors.muted)
                        Text(after).font(theme.fonts.label)
                    }.fixedSize(horizontal: false, vertical: true)
                    Text(addApp ? String(localized: "其他应用将不再匹配这条规则。", table: "Connections")
                                : String(localized: "其他访问目标将不再匹配这条规则。", table: "Connections"))
                        .font(theme.fonts.compactBody)
                } else {
                    Text(updated.summary(library)).fixedSize(horizontal: false, vertical: true)
                }
                Text("命中时使用 \(outlet.displayTitle)", tableName: "Connections")
                    .font(theme.fonts.compactBody).help(outlet.identifiedTitle)
            }.padding(theme.metrics.medium).waylineCardSurface(.compact, tint: change.narrows ? theme.colors.warning : theme.colors.accent)
            Button(String(localized: "查看完整匹配范围", table: "Connections"), systemImage: "eye") { showingMatch = true }
                .buttonStyle(.waylineGhost).controlSize(.small)
                .popover(isPresented: $showingMatch) {
                    RuleMatchPreview(match: updated, services: library, outlet: outlet, previous: previous) {
                        model.core.preview(change.rule, target: outlet.title)
                    }
                }
        }
    }

    private var scopeMenu: some View {
        WaylinePickerMenu(fillsWidth: true) {
            ForEach(request.ranges, id: \.self) { choice in
                Toggle(isOn: Binding(get: { range == choice && !useSubnet }, set: { value in
                    if value { range = choice; useSubnet = false }
                })) {
                    Text(verbatim: choice.title)
                    Text(choice.detail)
                }
            }
            if let ip = request.item.ip, ServerRegion.isIP(ip) {
                Divider()
                Button(String(localized: "指定 IP 网段", table: "Connections")) { useSubnet = true }
            }
        } label: {
            HStack {
                WaylineSectionIcon.domain
                Text(verbatim: (useSubnet ? request.item.ip : range?.title) ?? "").lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(useSubnet ? String(localized: "指定 IP 网段", table: "Connections") : range?.detail ?? "")
                    .foregroundStyle(theme.colors.muted).fixedSize()
            }
        }
    }

    private var addressPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            if blocking {
                Text("拦截范围", tableName: "Connections").font(theme.fonts.label)
                blockRanges
            } else {
                scopeMenu
                if let note = request.domainNote {
                    Text(note).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                }
            }
            if !blocking, let ip = request.item.ip, useSubnet {
                WaylineTextField(title: "CIDR", text: $subnet, prompt: ip.contains(":") ? "2001:db8::/48" : "192.0.2.0/24")
                if let prefix = RuleCoverage.subnet(subnet, containing: ip) {
                    Text("将匹配整个网段 \(prefix)。", tableName: "Connections").foregroundStyle(theme.colors.accent)
                }
            }
            if !useSubnet, let hint = range?.hint {
                Label(hint, systemImage: "info.circle").font(theme.fonts.compactBody).foregroundStyle(theme.colors.accent)
            }
        }
    }

    private var blockRanges: some View {
        VStack(spacing: 0) {
            ForEach(request.ranges, id: \.self) { choice in
                if choice != request.ranges.first { Divider() }
                Button { range = choice; useSubnet = false } label: {
                    HStack(spacing: 10) {
                        Image(systemName: !useSubnet && choice == range ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(!useSubnet && choice == range ? theme.colors.accent : theme.colors.muted)
                        Text(verbatim: choice.title).font(theme.fonts.label).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Text(choice.detail).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).fixedSize()
                    }.padding(.horizontal, 12).padding(.vertical, 10).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(!useSubnet && choice == range ? .isSelected : [])
                    .background(theme.colors.accent.opacity(!useSubnet && choice == range ? 0.12 : 0))
            }
        }.background(theme.materials.control).clipShape(RoundedRectangle(cornerRadius: theme.metrics.fieldRadius))
    }

    private func save(_ change: ConnectionRuleChange) {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await model.personal.saveRules(change.rows, revision: request.revision)
                if blocking && disconnect { model.connections.close([request.item.id]) }
                completed(change.rule.id)
                dismiss()
            } catch { self.error = sourceMessage(error) }
        }
    }
}
