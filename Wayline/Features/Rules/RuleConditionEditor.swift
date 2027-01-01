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
    @ViewState private var addresses: RuleAddressInput
    @ViewState private var expanded = false
    @ViewState private var error: String?
    @ViewState private var saving = false

    init(model: OverviewModel, request: RuleConditionRequest) {
        self.model = model
        self.request = request
        _draft = State(initialValue: request.draft)
        _entry = State(initialValue: ApplicationEntry(text: ApplicationEntry.contents(request.draft)))
        var input = RuleAddressInput(text: request.draft.addresses.joined(separator: "\n"))
        input.edit(0)
        _addresses = State(initialValue: input)
    }

    var body: some View {
        if expanded {
            ExpandedAddresses(text: $addresses.text, excluded: excluding, name: request.rule.name) { expanded = false }
        } else { form }
    }

    private var excluding: Bool {
        if case .exclusion = request.condition { return true }
        return false
    }

    private var form: some View {
        FrostDialog(size: .large, title: request.condition.title, subtitle: request.rule.name,
                    symbol: "slider.horizontal.3", icon: AnyView(RoutingGlyph.rule.image), error: error, busy: saving || model.personal.busy,
                    shortcut: .submitAndSave, cancel: { dismiss() }, primary: String(localized: "保存"), submit: save) {
            switch request.condition {
            case .application:
                RuleApplicationField(lookup: model.ruleApplications, rule: $draft, entry: $entry, error: $error)
            case .address, .exclusion:
                RuleAddressField(input: $addresses, excluded: excluding, expand: { expanded = true })
            }
        }.interactiveDismissDisabled()
            .onChange(of: addresses.current) { error = nil }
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
                if let issue = addresses.issue { error = issue; return }
                draft.addresses = addresses.report.items
            }
            var rows = model.personal.value.editableRules
            let updated = try request.updating(draft, in: model.personal.value)
            let owner = rows.parent(of: updated.id)
            guard !updated.participates(in: owner) || !model.outlet(updated.exit).invalid else {
                error = String(localized: "请先修复失效出口或停用规则。", table: "Rules")
                return
            }
            try rows.storeRule(updated, in: owner?.id)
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
