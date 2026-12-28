import SwiftUI
import WaylinePersistence
import WaylineDomain

struct RuleGroupEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    @ViewState private var request: RuleSheet
    let completed: (UUID) -> Void
    @ViewState private var group: PersonalRule
    @ViewState private var error: String?
    @ViewState private var saving = false
    @ViewState private var choseExit = false

    init(model: OverviewModel, request: RuleSheet, completed: @escaping (UUID) -> Void) {
        self.model = model
        _request = State(initialValue: request)
        self.completed = completed
        _group = State(initialValue: request.initialRule(in: model))
    }

    var body: some View {
        let editing = model.personal.value.rules.contains { $0.id == group.id }
        FrostDialog(size: .standard, title: editing ? String(localized: "编辑规则组", table: "Rules") : String(localized: "新建规则组", table: "Rules"),
                    subtitle: "", symbol: "folder", tint: theme.colors.mint,
                    headerAccessory: AnyView(Toggle("启用", isOn: $group.enabled).waylineSwitch(.compact)),
                    error: error, busy: saving || model.personal.busy, shortcut: .submitAndSave,
                    cancel: { dismiss() }, primary: String(localized: "保存"), submit: save) {
            if !editing && request.rule.members.isEmpty {
                Menu(String(localized: "使用预置组", table: "Rules")) {
                    ForEach((try? PersonalFiles.presets()) ?? [], id: \.name) { preset in
                        Button(preset.title) {
                            do {
                                var next = group
                                next.name = preset.title
                                next.enabled = false
                                if !choseExit { next.exit = .unassigned }
                                next.members = []
                                try next.appendServices(preset.services.map(\.id), from: model.personal.value.services)
                                group = next
                            } catch { self.error = sourceMessage(error) }
                        }
                    }
                }.fixedSize()
            }
            if !editing && !group.members.isEmpty {
                Text(group.members.map(\.name).joined(separator: " · ")).foregroundStyle(.secondary)
            }
            WaylineFormField(title: String(localized: "名称"), inline: true) {
                WaylineTextField(title: String(localized: "名称"), text: $group.name, prompt: String(localized: "规则组名称", table: "Rules"))
            }
            VStack(alignment: .leading, spacing: theme.metrics.small) {
                HStack {
                    Text("组出口", tableName: "Rules").font(theme.fonts.section)
                    RuleExitHelp()
                    Spacer()
                    CompareRuleButton(model: model, rule: $group) {
                        request.checkSelection = $0.isCurrent
                        choseExit = true
                    }
                }
                RuleOutletCard(model: model, rule: group, compact: true) {
                    choseExit = true
                    request.checkSelection = nil
                    group.exit = $0
                }
                Text("组内所有规则共用此出口。", tableName: "Rules").foregroundStyle(theme.colors.muted)
            }
        }
        .onChange(of: group) { error = nil }
    }

    private func save() {
        guard !saving else { return }
        var draft = group
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let issue = draft.issue { error = issue; return }
        if draft.enabled && model.outlet(draft.exit).invalid {
            error = String(localized: "请先修复失效出口。", table: "Rules")
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                var rows = model.personal.value.editableRules
                try request.store(draft, in: &rows)
                try await model.personal.saveRules(rows, revision: request.revision)
                completed(draft.id)
                dismiss()
            } catch {
                self.error = request.checkSelection?() == false
                    ? selectionText("来源、依赖或运行环境已变化，请重新检测。") : sourceMessage(error)
            }
        }
    }
}

struct RuleGroupDetail<Actions: View>: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let group: PersonalRule
    let priority: Int
    let hits: RuleHitSummary
    let search: RuleSearch
    let verify: () -> Void
    let edit: () -> Void
    let choose: (PersonalRule.Exit) -> Void
    let add: () -> Void
    let services: () -> Void
    let select: (UUID) -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.medium) {
                HStack(spacing: theme.metrics.small) {
                    VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                        search.text(group.name).font(theme.fonts.contentTitle).lineLimit(2).help(group.name)
                        HStack(spacing: theme.metrics.small) {
                            WaylineStatusBadge(group.enabled ? .init(String(localized: "已启用"), .success) : .init(String(localized: "已停用"), .neutral),
                                               style: .inline, marker: .dot)
                            Divider().frame(height: 14)
                            Text("优先级 \(priority)", tableName: "Rules").monospacedDigit()
                            Divider().frame(height: 14)
                            hits
                        }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    }
                    Spacer(minLength: 0)
                    VerificationButton(perform: verify)
                    Button(action: edit) {
                        ViewThatFits(in: .horizontal) {
                            Label(String(localized: "编辑规则组", table: "Rules"), systemImage: "pencil").fixedSize()
                            Image(systemName: "pencil")
                        }
                    }.buttonStyle(.waylineSecondary).layoutPriority(-1).help(String(localized: "编辑规则组", table: "Rules"))
                    Menu(content: actions) { Image(systemName: "ellipsis") }
                        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.waylineIcon).controlSize(.small)
                        .accessibilityLabel(String(localized: "更多规则操作", table: "Rules")).help(String(localized: "更多规则操作", table: "Rules"))
                }
                theme.listDivider
                HStack {
                    Text("组出口", tableName: "Rules").font(theme.fonts.section)
                    RuleExitHelp()
                    RuleSelectionButton(model: model, rule: group, choose: choose)
                }
                RuleOutletCard(model: model, rule: group, search: search, choose: choose)
                Text("组内所有规则共用此出口。", tableName: "Rules").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                if let failure = model.ruleFailure(for: group) {
                    WaylineNotice(failure.message, kind: .error) {
                        if failure.id != group.id {
                            Button("定位分流规则") { select(failure.id) }
                        }
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { memberHeading.fixedSize(); Spacer(minLength: 0); memberActions.fixedSize() }
                    VStack(alignment: .leading, spacing: theme.metrics.small) {
                        memberHeading
                        memberActions.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }.padding(.top, theme.metrics.small)
                if group.memberCount == 0 {
                    WaylineEmptyState(title: String(localized: "暂无组内规则", table: "Rules"), symbol: "folder",
                                      detail: String(localized: "添加新规则，或右键点击已有规则将其移入此组。", table: "Rules"), size: .standard)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(group.members.enumerated()), id: \.element.id) { index, member in
                            if index > 0 { theme.listDivider }
                            Button { select(member.id) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                                        search.text(member.name).font(theme.fonts.label)
                                        Text(summary(member)).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                                    }.lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 0)
                                    if !member.enabled {
                                        Text("已停用").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                                    }
                                    Image(systemName: "chevron.right").foregroundStyle(theme.colors.muted)
                                }.padding(.vertical, theme.metrics.small).frame(minHeight: theme.metrics.rowHeight).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal, theme.metrics.large).waylineCardSurface(.compact)
                }
            }.padding(theme.metrics.large)
        }
    }

    private var memberHeading: some View {
        HStack {
            Text("组内规则", tableName: "Rules").font(theme.fonts.section)
            WaylineCountBadge(group.memberCount, inline: true)
        }
    }

    private var memberActions: some View {
        HStack {
            Button(String(localized: "从服务库添加", table: "Rules"), systemImage: "square.stack.3d.up", action: services)
                .buttonStyle(.waylineGhost)
            Button(String(localized: "新建规则", table: "Rules"), systemImage: "plus", action: add)
                .buttonStyle(.waylinePrimary)
        }
    }

    private func summary(_ member: PersonalRule) -> String {
        var parts = [String]()
        if !member.applications.isEmpty {
            parts.append(member.applications.map { ($0.value as NSString).lastPathComponent }.joined(separator: ", "))
        }
        if member.hasServices {
            parts.append(member.serviceSummary(model.personal.value.services))
        } else if let address = member.addresses.first {
            parts.append(member.addresses.count == 1 ? address : member.addressCountTitle)
        }
        if !member.ports.isEmpty { parts.append(member.ports) }
        if member.transport != .any { parts.append(member.transport.localizedTitle) }
        return parts.joined(separator: " · ")
    }
}
