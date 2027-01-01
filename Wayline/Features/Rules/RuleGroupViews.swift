import SwiftUI
import WaylineApplication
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
    @ViewState private var exitPage: RuleExitRequest?
    @ViewState private var picking = false
    @ViewState private var presets: [PersonalFiles.Preset] = []
    @ViewState private var removing: PersonalRule?
    @ViewState private var drop: UUID?
    @ViewState private var dragging: UUID?
    @FocusState private var focused: UUID?

    init(model: OverviewModel, request: RuleSheet, completed: @escaping (UUID) -> Void) {
        self.model = model
        _request = State(initialValue: request)
        self.completed = completed
        _group = State(initialValue: request.rule)
    }

    private var editing: Bool { model.personal.value.rules.contains { $0.id == group.id } }
    private var services: RoutingServices { model.personal.value.services }
    private var empty: Bool { group.memberCount == 0 }

    var body: some View {
        FrostDialog(size: .large, title: editing ? String(localized: "编辑规则组", table: "Rules") : String(localized: "新建规则组", table: "Rules"),
                    subtitle: "", symbol: "folder.fill", icon: AnyView(RoutingGlyph.ruleGroup.image), tint: theme.colors.mint,
                    headerAccessory: AnyView(Toggle("启用", isOn: $group.enabled).waylineSwitch(.compact)),
                    helpContent: AnyView(help), footerAccessory: AnyView(outlet),
                    error: error, busy: saving || model.personal.busy, shortcut: .submitAndSave,
                    cancel: { dismiss() }, primary: editing ? String(localized: "保存") : String(localized: "创建规则组", table: "Rules"), submit: save) {
            HStack {
                WaylineFormField(title: String(localized: "名称"), inline: true) {
                    WaylineTextField(title: String(localized: "名称"), text: $group.name, prompt: String(localized: "规则组名称", table: "Rules"))
                }
                if !presets.isEmpty { presetMenu }
            }
            VStack(alignment: .leading, spacing: theme.metrics.small) {
                HStack {
                    Text("组内规则", tableName: "Rules").font(theme.fonts.section)
                    WaylineCountBadge(group.memberCount, inline: true)
                    Spacer()
                    Button(String(localized: "添加服务", table: "Rules"), systemImage: "plus") { picking = true }
                        .buttonStyle(.waylineGhost)
                }
                if empty {
                    WaylineEmptyState(title: String(localized: "暂无组内规则", table: "Rules"),
                                      detail: String(localized: "从服务库或预置组添加成员，也可以保存后移入已有规则。", table: "Rules"), size: .compact)
                } else {
                    members
                    Text("拖动或按 ⌥↑ / ⌥↓ 调整匹配顺序", tableName: "Rules").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                }
            }
        }
        .onAppear {
            do { presets = try PersonalFiles.presets() }
            catch { self.error = sourceMessage(error) }
        }
        .sheet(isPresented: $picking) {
            ServiceLibrary(model: model, linked: Array(group.pureServiceIDs), attach: { ids in
                do { try group.appendServices(ids, from: services) }
                catch { self.error = sourceMessage(error) }
            }, addingMembers: true)
        }
        .ruleExitPage($exitPage, model: model, back: editing ? String(localized: "编辑规则组", table: "Rules") : String(localized: "新建规则组", table: "Rules"))
        .onChange(of: group) { error = nil }
        .alert(String(localized: "删除分流规则？", table: "Rules"),
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { member in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { group.members.removeAll { $0.id == member.id } }.keyboardShortcut(nil)
        } message: { member in
            Text("保存规则组后将删除「\(member.name)」。要保留规则，请在列表中将它移出组。", tableName: "Rules")
        }
    }

    private var help: some View {
        WaylineHelpPopover(title: String(localized: "组内规则", table: "Rules")) {
            Text("每个服务创建一条成员规则，默认跟随组出口，可分别排序或停用。", tableName: "Rules")
            Text("停用规则组会保留成员自身的开关。重新启用后，只有开关打开的成员恢复分流。", tableName: "Rules")
        }
    }

    private var presetMenu: some View {
        WaylinePickerMenu {
            ForEach(presets, id: \.name) { preset in
                let ids = preset.services.map(\.id)
                let missing = group.missingPresetServices(ids)
                Button {
                    do { try group.addPreset(preset.title, ids: ids, from: services) }
                    catch { self.error = sourceMessage(error) }
                } label: {
                    Text(preset.title)
                    Text(missing.isEmpty ? String(localized: "已全部添加", table: "Rules") : String(localized: "可添加 \(missing.count) 个服务", table: "Rules"))
                }.disabled(missing.isEmpty)
            }
            if !empty {
                Divider()
                Text("只追加缺少的服务，保留现有设置", tableName: "Rules")
            }
        } label: {
            Text(empty ? String(localized: "使用预置组", table: "Rules") : String(localized: "从预置组添加", table: "Rules"))
        }.fixedSize()
    }

    private var members: some View {
        let rows = group.members
        return ScrollViewReader { proxy in
            WaylineScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, member in
                        memberRow(member, index: index)
                            .waylineListRow(.comfortable, selected: focused == member.id, separator: index < rows.count - 1)
                            .overlay(alignment: (rows.firstIndex(where: { $0.id == dragging }) ?? index) < index ? .bottom : .top) {
                                if drop == member.id && dragging != member.id { theme.colors.accent.frame(height: 2) }
                            }
                            .dropDestination(for: String.self) { items, _ in
                                defer { dragging = nil; drop = nil }
                                guard let dragging, items == [request.id.uuidString] else { return false }
                                move(dragging, .target(member.id))
                                return true
                            } isTargeted: { inside in
                                if inside && dragging != nil { drop = member.id }
                                else if drop == member.id { drop = nil }
                            }
                            .id(member.id)
                    }
                }
            }
            .frame(height: CGFloat(min(6, rows.count)) * theme.metrics.list.comfortable)
            .onChange(of: focused) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .onChange(of: rows.map(\.id)) { before, after in
                if after.count > before.count, let id = after.last { proxy.scrollTo(id) }
                else if let focused, after.contains(focused) { proxy.scrollTo(focused) }
            }
        }.waylineListContainer()
    }

    private func memberControls(_ row: PersonalRule, index: Int) -> some View {
        HStack(spacing: theme.metrics.medium) {
            Image(systemName: "line.3.horizontal").foregroundStyle(theme.colors.muted)
                .frame(width: 18, height: 34).contentShape(Rectangle())
                .accessibilityLabel(String(localized: "调整顺序，") + row.name)
                .onDrag {
                    dragging = row.id
                    return NSItemProvider(object: request.id.uuidString as NSString)
                }
            Text(String(index + 1)).monospacedDigit().foregroundStyle(theme.colors.muted)
            RuleIdentityIcon(rule: row, library: services, size: 22)
            Text(verbatim: row.name).lineLimit(1).help(row.name)
            Spacer(minLength: 0)
            Toggle(String(localized: "启用 ") + row.name, isOn: Binding(get: { row.enabled }, set: { new in
                if let i = group.members.firstIndex(where: { $0.id == row.id }) { group.members[i].enabled = new }
            })).waylineSwitch(.compact).labelsHidden()
            Button {
                if editing && request.rule.members.contains(where: { $0.id == row.id }) { removing = row }
                else { group.members.removeAll { $0.id == row.id } }
            } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.waylineIcon).accessibilityLabel(String(localized: "移除\(row.name)"))
        }
        .padding(.horizontal, theme.metrics.medium).contentShape(Rectangle())
    }

    private func memberRow(_ row: PersonalRule, index: Int) -> some View {
        memberControls(row, index: index)
        .onTapGesture { focused = row.id }
        .focusable().focused($focused, equals: row.id).focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow]) { key -> KeyPress.Result in
            let up = key.key == .upArrow
            if key.modifiers.contains(.option) { move(row.id, up ? .previous : .next) }
            else {
                let next = index + (up ? -1 : 1)
                if group.members.indices.contains(next) { focused = group.members[next].id }
            }
            return .handled
        }
        .contextMenu {
            Button("上移") { move(row.id, .previous) }.disabled(index == 0)
            Button("下移") { move(row.id, .next) }.disabled(index + 1 == group.memberCount)
        }
        .accessibilityAction(named: String(localized: "上移")) { move(row.id, .previous) }
        .accessibilityAction(named: String(localized: "下移")) { move(row.id, .next) }
    }

    private func move(_ id: UUID, _ direction: RuleMove) {
        guard let updated = direction.apply(to: group.members, id: id) else { return }
        group.members = updated
        focused = id
    }

    private var outlet: some View {
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack {
                Text("组出口", tableName: "Rules").font(theme.fonts.section)
                RuleExitHelp()
                Spacer()
                CompareRuleButton(model: model, rule: $group) {
                    request.checkSelection = $0.isCurrent
                }
            }
            RuleOutletCard(model: model, rule: group, page: $exitPage) {
                request.checkSelection = nil
                group.exit = $0
            }
            GroupExitSummary(model: model, group: group, previous: editing ? request.rule.exit : nil)
        }
    }

    private func save() {
        guard !saving else { return }
        var draft = group
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let issue = draft.issue { error = issue; return }
        if draft.enabled && ((!editing || draft.exit != request.rule.exit) && model.outlet(draft.exit).invalid ||
                             [draft].exitOwners.contains(where: { $0.usesRuleExit && model.outlet($0.exit).invalid })) {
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

struct RuleGroupDetail: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let group: PersonalRule
    let search: RuleSearch
    let readings: [UUID: RuleHits]
    let toggle: (PersonalRule, Bool) -> Void
    let choose: (PersonalRule.Exit) -> Void
    let fastest: (PersonalRule.Exit) -> Void
    let add: () -> Void
    let services: () -> Void
    let select: (UUID) -> Void

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.medium) {
                if !group.enabled { disabledGroup }
                HStack {
                    Text("组出口", tableName: "Rules").font(theme.fonts.section)
                    RuleExitHelp()
                    Spacer(minLength: 0)
                    RuleSelectionButton(model: model, rule: group, choose: fastest)
                }
                RuleOutletCard(model: model, rule: group, search: search, choose: choose)
                Text("\(group.followingMembers.count) 条规则共用此出口，当前启用 \(group.enabled ? group.followingMembers.count(where: \.enabled) : 0) 条。", tableName: "Rules")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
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
                            HStack {
                                Button { select(member.id) } label: {
                                    HStack {
                                        Text(String(index + 1)).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                                        RuleIdentityIcon(rule: member, library: model.personal.value.services, size: 24)
                                        VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                                            search.text(member.name).font(theme.fonts.label)
                                            let text = RuleMatchSummary(member).summary(model.personal.value.services)
                                            search.text(text).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).help(text)
                                        }.lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 0)
                                        if let notice = model.personal.coverage[member.id] {
                                            let title = notice.complete ? String(localized: "完全覆盖", table: "Rules")
                                                : String(localized: "部分重叠", table: "Rules")
                                            Image(systemName: notice.complete ? "exclamationmark.triangle.fill" : "circle.lefthalf.filled")
                                                .foregroundStyle(notice.complete ? theme.colors.warning : theme.colors.muted)
                                                .help(title).accessibilityLabel(title)
                                        }
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).opacity(member.enabled && group.enabled ? 1 : 0.65)
                                if group.enabled && member.enabled { RuleHitCount(reading: readings[member.id]) }
                                else {
                                    Text(member.memberStatus(in: group)).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                                }
                                RuleSwitch(rule: member, owner: group, change: toggle)
                            }.padding(.vertical, theme.metrics.small).frame(minHeight: theme.metrics.rowHeight)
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

    private var disabledGroup: some View {
        let members = group.members
        let on = members.filter(\.enabled)
        let off = members.filter { !$0.enabled }
        return HStack(alignment: .top, spacing: theme.metrics.medium) {
            Image(systemName: "pause.circle").font(theme.fonts.featureSymbol)
            VStack(alignment: .leading, spacing: 4) {
                Text("整组已停用，成员均不参与分流。", tableName: "Rules").font(theme.fonts.label)
                if !on.isEmpty {
                    Text("重新启用后恢复：\(names(on))", tableName: "Rules")
                }
                if !off.isEmpty {
                    Text("保持停用：\(names(off))", tableName: "Rules")
                }
            }.font(theme.fonts.compactBody).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }.padding(theme.metrics.medium).waylineCardSurface(.compact, tint: theme.colors.muted)
    }

    private func names(_ members: [PersonalRule]) -> String {
        if members.count > 5 { return String(localized: "\(members.count) 条规则（见下方成员开关）", table: "Rules") }
        return members.map(\.name).formatted(.list(type: .and))
    }
}
