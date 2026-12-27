import SwiftUI
import WaylineDomain

struct RuleConditionRequest: Identifiable {
    let id = UUID()
    let rule: PersonalRule
    let revision: UUID
    let condition: RuleCondition
    let draft: PersonalRule

    func updating(_ draft: PersonalRule, in library: PersonalLibrary) throws -> PersonalRule {
        guard library.ruleSet.revision == revision,
              let current = library.editableRules.rule(id: rule.id) else { throw SourceIssue.stale }
        return try condition.replacing(in: current, with: draft)
    }
}

struct RuleConditionEditor: View {
    @Environment(\.dismiss) private var dismiss
    let model: OverviewModel
    let request: RuleConditionRequest
    @ViewState private var draft: PersonalRule
    @ViewState private var entry: ApplicationEntry
    @ViewState private var addresses: String
    @ViewState private var error: String?
    @ViewState private var saving = false

    init(model: OverviewModel, request: RuleConditionRequest) {
        self.model = model
        self.request = request
        _draft = State(initialValue: request.draft)
        _entry = State(initialValue: ApplicationEntry(text: ApplicationEntry.contents(request.draft)))
        _addresses = State(initialValue: request.draft.addresses.joined(separator: "\n"))
    }

    var body: some View {
        FrostDialog(size: .large, title: request.condition.title, subtitle: request.rule.name,
                    symbol: "slider.horizontal.3", error: error, busy: saving || model.personal.busy,
                    shortcut: .submitAndSave, cancel: { dismiss() }, primary: String(localized: "保存"), submit: save) {
            switch request.condition {
            case .application:
                RuleApplicationField(lookup: model.ruleApplications, rule: $draft, entry: $entry, error: $error, height: 112)
            case .address, .exclusion:
                if case .exclusion = request.condition {
                    Text("IP 排除仅在连接已有目标 IP 时生效。要从服务范围中排除某个域名，请直接添加该域名。", tableName: "Rules")
                }
                RuleTextField(title: request.condition.title, hint: "example.org; *.example.org", text: $addresses)
                    .frame(height: 124)
                Text("支持域名、IP 和网段。多项用分号或换行分隔。", tableName: "Rules").foregroundStyle(.secondary)
            }
        }.interactiveDismissDisabled()
    }

    private func save() {
        do {
            switch request.condition {
            case .application:
                if try entry.apply(to: &draft, using: model.ruleApplications) || !entry.pending.isEmpty {
                    error = entry.pending.isEmpty ? String(localized: "请核对应用和通配范围，确认后再次保存。", table: "Rules") : String(localized: "请处理未确定的应用。", table: "Rules")
                    return
                }
            case .address, .exclusion:
                draft.addresses = PersonalRule.values(addresses)
            }
            var rows = model.personal.value.editableRules
            let updated = try request.updating(draft, in: model.personal.value)
            guard !updated.enabled || !model.outlet(updated.exit).invalid else {
                error = String(localized: "请先修复失效出口或停用规则。", table: "Rules")
                return
            }
            try rows.storeRule(updated, in: rows.parent(of: updated.id)?.id)
            saving = true
            Task {
                defer { saving = false }
                do {
                    try await model.personal.saveRules(rows, revision: request.revision)
                    dismiss()
                } catch { self.error = sourceMessage(error) }
            }
        } catch { self.error = sourceMessage(error) }
    }
}
