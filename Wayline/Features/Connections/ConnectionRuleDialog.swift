import SwiftUI
import WaylineDomain

struct ConnectionRuleDialog: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let request: ConnectionRuleRequest
    let completed: (UUID) -> Void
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

    init(model: OverviewModel, request: ConnectionRuleRequest, completed: @escaping (UUID) -> Void) {
        self.model = model
        self.request = request
        self.completed = completed
        let rules = request.candidates.filter { !$0.supportsQuickBlock }
        let initial = rules.first { !$0.addresses.isEmpty || $0.hasServices } ?? rules.first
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
        } else {
            FrostDialog(size: .small, title: String(localized: "加入已有规则", table: "Connections"),
                        subtitle: "", symbol: "folder.badge.plus", cancel: { dismiss() },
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
        let needsEditor = !blocking && (limited || duplicate || missingData)
        let title = blocking ? String(localized: "拦截目标", table: "Connections") : String(localized: "加入已有规则", table: "Connections")
        let subtitle = blocking ? String(localized: "将所选地址加入分流规则「\(rule.name)」", table: "Connections")
            : String(localized: "每次添加一类条件，保留规则的其他设置。", table: "Connections")
        let submit = blocking ? String(localized: "确认拦截", table: "Connections") : String(localized: "加入规则", table: "Connections")
        return FrostDialog(size: .standard, title: title, subtitle: subtitle,
                           symbol: blocking ? "nosign" : "folder.badge.plus",
                           tint: blocking ? theme.colors.error : theme.colors.mint,
                           error: error, busy: saving || model.personal.busy,
                           destructive: blocking,
                           enabled: change != nil && !(blocking && duplicate), cancel: { dismiss() },
                           primary: needsEditor ? String(localized: "编辑规则", table: "Rules") : submit,
                           submit: {
            if needsEditor {
                editing = RuleSheet(rule: limited || missingData ? change?.rule ?? rule : rule, revision: request.revision, parent: request.rules.parent(of: rule.id))
            } else if let change { save(change) }
        }) {
            if !blocking { rulePicker(rule) }
            if addApp {
                if let app = request.application {
                    HStack {
                        ConnectionIcon(process: request.item.process, size: 32)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(request.item.process.label).font(theme.fonts.label)
                            Text(app.summary).font(theme.fonts.compactBody).textSelection(.enabled)
                        }
                    }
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
            if case .failure(let issue) = result {
                WaylineNotice(sourceMessage(issue))
            } else if missingData {
                let missing = (rule.serviceIDs ?? []).filter { !model.personal.value.services.contains($0) }
                WaylineNotice(String(localized: "缺少服务数据 · \(missing.joined(separator: "、"))", table: "Rules"))
            } else if change?.restoresExcluded == true {
                WaylineNotice(String(localized: "确认后将以自定义地址重新纳入所选范围，保留原排除项。", table: "Rules"))
            } else if duplicate {
                WaylineNotice(String(localized: "规则已包含所选范围，无需重复添加。", table: "Connections"), kind: .info)
            } else if limited {
                WaylineNotice(addApp
                    ? String(localized: "原规则匹配任意应用。添加后仅匹配所选应用，请在编辑器中确认。", table: "Connections")
                    : String(localized: "原规则匹配任意地址。添加后仅匹配所选范围，请在编辑器中确认。", table: "Connections"))
            }
            if model.personal.paused {
                WaylineNotice(String(localized: "分流规则已暂停，恢复后才会匹配。", table: "Connections"))
            } else if let change, let warning = request.warning(for: change.rule) {
                WaylineNotice(warning)
            }
        }
        .onChange(of: selected) { error = nil }
        .onChange(of: subnet) { error = nil }
        .onChange(of: useSubnet) { error = nil }
        .onChange(of: range) { error = nil }
        .onChange(of: addApp) { error = nil }
    }

    private func rulePicker(_ rule: PersonalRule) -> some View {
        let rules = request.candidates.filter { !$0.supportsQuickBlock }
        let choices = rules.map { $0.id.uuidString }
        let labels = Dictionary(uniqueKeysWithValues: rules.map { row in
            (row.id.uuidString, (request.rules.parent(of: row.id).map { $0.name + " › " } ?? "") + row.name)
        })
        return VStack(alignment: .leading, spacing: 10) {
            WaylineSearchPicker(title: String(localized: "分流规则"), placeholder: String(localized: "选择规则", table: "Connections"),
                                choices: choices, selection: $selected, labels: labels,
                                allowEmpty: false) { key, _ in
                guard let row = selectedRule(key) else { return AnyView(EmptyView()) }
                return AnyView(HStack {
                    Text(labels[key] ?? row.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if !row.enabled {
                        Text("已停用").font(theme.fonts.caption).foregroundStyle(theme.colors.muted).fixedSize()
                    }
                    Text(model.outlet(row.exit).title).lineLimit(1).foregroundStyle(theme.colors.muted)
                })
            }
            HStack(alignment: .firstTextBaseline) {
                WaylineStatusBadge(.init(rule.enabled ? String(localized: "已启用") : String(localized: "已停用"),
                                         rule.enabled ? .success : .neutral), style: .inline, marker: .dot).fixedSize()
                Text(summary(rule)).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if request.application != nil && !request.ranges.isEmpty {
                WaylineSegments(title: String(localized: "添加条件", table: "Connections"), values: [false, true], selection: $addApp) {
                    $0 ? String(localized: "应用程序") : String(localized: "目标地址")
                }
            }
        }
    }

    private func summary(_ rule: PersonalRule) -> String {
        let apps = rule.applications.map { ($0.value as NSString).lastPathComponent }
        let app = apps.isEmpty ? String(localized: "任意应用", table: "Rules") : apps.formatted(.list(type: .and))
        let hosts = rule.hasServices ? (rule.serviceIDs ?? []).map(model.personal.value.services.name).joined(separator: ", ") : rule.addresses.isEmpty ? String(localized: "任意地址", table: "Rules")
            : rule.addressCountTitle
        let ports = rule.ports.isEmpty ? String(localized: "任意端口", table: "Rules") : String(localized: "端口 \(rule.ports)")
        let proto = rule.transport == .any ? String(localized: "不限协议", table: "Rules") : rule.transport.rawValue
        return [app, hosts, ports, proto].joined(separator: " · ")
    }

    private var addressPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            if blocking { Text("拦截范围", tableName: "Connections").font(theme.fonts.label) }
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
            if !blocking, let ip = request.item.ip, ServerRegion.isIP(ip) {
                Toggle(String(localized: "指定 IP 网段", table: "Connections"), isOn: $useSubnet).waylineCheckbox()
                if useSubnet {
                    WaylineTextField(title: "CIDR", text: $subnet, prompt: ip.contains(":") ? "2001:db8::/48" : "192.0.2.0/24")
                    if let prefix = RuleCoverage.subnet(subnet, containing: ip) {
                        Text("将匹配整个网段 \(prefix)。", tableName: "Connections").foregroundStyle(theme.colors.accent)
                    }
                }
            }
            if !useSubnet, let hint = range?.hint {
                Label(hint, systemImage: "info.circle").font(theme.fonts.compactBody).foregroundStyle(theme.colors.accent)
            }
        }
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
