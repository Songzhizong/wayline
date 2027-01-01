import SwiftUI
import WaylineApplication
import WaylineDomain

struct ScopeChoices: View {
    let sources: [ConfigurationCatalog]
    @Binding var scope: NodeScope

    var body: some View {
        ForEach(sources) { source in
            if !source.blocked && (!source.nodes.isEmpty || !source.providers.isEmpty) {
                VStack(alignment: .leading, spacing: 8) {
                    if !source.nodes.isEmpty {
                        Toggle(source.label + String(localized: " · \(source.nodes.count) 个独立节点", table: "Subscriptions"), isOn: Binding(
                            get: { scope.nodes.contains(source.id) },
                            set: { value in
                                if value { scope.nodes.insert(source.id) } else { scope.nodes.remove(source.id) }
                            })).waylineCheckbox()
                    }
                    ForEach(source.providers.keys.sorted(), id: \.self) { key in
                        Toggle(source.label + " / " + (source.providers[key] ?? "") + String(localized: " · 代理集合", table: "Subscriptions"), isOn: Binding(
                            get: { scope.providers[source.id]?.contains(key) == true },
                            set: { value in
                                if value { scope.providers[source.id, default: []].insert(key) }
                                else {
                                    scope.providers[source.id]?.remove(key)
                                    if scope.providers[source.id]?.isEmpty == true { scope.providers[source.id] = nil }
                                }
                            })).waylineCheckbox()
                    }
                }
            }
        }
        if sources.allSatisfy({ $0.nodes.isEmpty && $0.providers.isEmpty }) {
            Text("请先添加节点或订阅。", tableName: "Subscriptions").foregroundStyle(.secondary)
        }
        let valid = scope.available(in: sources)
        if valid != scope {
            Button(String(localized: "移除不可用的来源或集合", table: "Subscriptions")) { scope = valid }.buttonStyle(.waylineGhost).controlSize(.small)
        }
        if !scope.owners.isEmpty {
            Button(String(localized: "清空选择", table: "Subscriptions")) { scope = NodeScope() }.buttonStyle(.waylineGhost).controlSize(.small)
        }
    }
}

struct GroupSources: View {
    let model: OverviewModel
    @Binding var options: MemberSettings
    var body: some View {
        WaylinePicker(title: String(localized: "动态节点来源", table: "Subscriptions"), selection: Binding(get: {
            options.followDefaults ? 1 : options.custom != nil ? 2 : 0
        }, set: { choice in
            options.followDefaults = choice == 1
            options.custom = choice == 2 ? NodeScope() : nil
        }), choices: [(0, String(localized: "沿用组内设置", table: "Subscriptions")), (1, String(localized: "使用配置默认来源", table: "Subscriptions")), (2, String(localized: "自定义来源"))], showsTitle: true)
        if options.custom != nil {
            ScopeChoices(sources: model.configurations, scope: Binding(get: { options.custom ?? NodeScope() }, set: { options.custom = $0 }))
        }
    }
}

struct MembershipEditor: View {
    let model: OverviewModel
    let group: SourceRow?
    @Environment(\.dismiss) private var dismiss
    @ViewState private var defaults = NodeScope()
    @ViewState private var options = MemberSettings(type: "select")
    @ViewState private var error: String?
    @ViewState private var saving = false
    @ViewState private var snapshot: SourceDocument

    init(model: OverviewModel, document: SourceDocument, group: SourceRow?) {
        self.model = model
        self.group = group
        _snapshot = State(initialValue: document)
        _defaults = State(initialValue: document.links.defaults)
        if let group {
            let saved = document.links.groups[group.key(.groups)]
            if let saved, saved.type == group.type {
                _options = State(initialValue: saved)
            } else {
                _options = State(initialValue: MemberSettings(type: group.type))
                if saved != nil { _error = State(initialValue: String(localized: "组类型已变化，请重新确认成员。", table: "Subscriptions")) }
            }
        }
    }

    var body: some View {
        if let group {
            MembershipDialog(model: model, document: snapshot, group: group, options: $options,
                             error: $error, saving: saving, save: save)
        } else {
            FrostDialog(size: .standard, title: String(localized: "默认节点来源", table: "Subscriptions"),
                        subtitle: String(localized: "更改会同步到跟随默认来源的策略组。外部代理集合仅保存选择。", table: "Subscriptions"),
                        symbol: "square.stack.3d.up", icon: AnyView(RoutingGlyph.sources.image), error: error, busy: saving,
                        shortcut: .submitAndSave, cancel: { dismiss() }, primary: String(localized: "保存"), submit: save) {
                DialogSection { ScopeChoices(sources: model.configurations, scope: $defaults) }
            }
        }
    }

    private func save() {
        guard !saving else { return }
        let document = snapshot
        var links = document.links
        if let group {
            guard options.keepOriginal || !options.additions.isEmpty else { error = String(localized: "请至少指定一个成员。", table: "Subscriptions"); return }
            links.groups[group.key(.groups)] = options == MemberSettings(type: group.type) ? nil : options
        } else { links.defaults = defaults }
        if let group, !options.additions.isEmpty, document.proxyProviderNames.contains(group.key(.groups)) {
            error = String(localized: "这个组与代理集合同名，加入指定成员会造成冲突。", table: "Subscriptions")
            return
        }
        guard let store = model.personal.sources, store.beginEditing(document) else { error = SourceIssue.stale.message; return }
        saving = true
        Task {
            defer { store.endEditing(document.id); saving = false }
            do {
                try await store.save(.links(links), document: document)
                dismiss()
            } catch { self.error = sourceMessage(error) }
        }
    }
}


struct AdditionalMembers: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let type: String
    @Binding var options: MemberSettings
    @ViewState private var query = ""
    private var choices: [ProxyMember] {
        var list = model.configurations.filter { !$0.blocked }.flatMap(\.nodes).map(ProxyMember.node)
        if let personal = model.personal.catalog {
            list += (personal.servers + personal.chains).filter { !personal.unresolved.contains($0.id) }.map(ProxyMember.node)
            if type == "select" {
                list += personal.groups.map { .group(id: $0.id, name: $0.name) }
            }
        }
        if type == "select" { list += [.direct, .reject] }
        return list
    }
    private func label(_ member: ProxyMember) -> String {
        member.node.map { $0.source + " / " + $0.name } ?? member.name
    }
    private func memberLabel(_ member: ProxyMember) -> some View {
        let identity = MemberIdentity(member, personal: model.personal)
        return MemberLabel(member.name, region: identity.region, prefix: member.node.map { $0.source + " / " } ?? "")
            .help(label(member))
    }

    var body: some View {
        let all = choices
        let matches = all.filter { !options.additions.contains($0.id) && (query.isEmpty || label($0).localizedCaseInsensitiveContains(query)) }
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(options.additions, id: \.self) { id in
                HStack {
                    if let member = all.first(where: { $0.id == id }) {
                        memberLabel(member)
                    } else {
                        Text("成员已失效", tableName: "Subscriptions")
                    }
                    Spacer()
                    Button("上移") {
                        if let i = options.additions.firstIndex(of: id), i > 0 { options.additions.swapAt(i, i - 1) }
                    }.disabled(options.additions.first == id).buttonStyle(.waylineSecondary).controlSize(.small)
                    Button("移除") { options.additions.removeAll { $0 == id } }
                        .buttonStyle(.waylineSecondary).controlSize(.small)
                }.waylineListRow(.compact, interactive: false)
            }
            WaylineSearchField(title: String(localized: "搜索配置或个人代理", table: "Subscriptions"), query: $query)
            WaylineScrollView(parentInset: theme.metrics.medium) {
                LazyVStack(alignment: .leading) {
                    ForEach(matches) { member in
                        Button { options.additions.append(member.id) } label: {
                            HStack {
                                Image(systemName: "plus.circle").accessibilityHidden(true)
                                memberLabel(member)
                            }
                        }.accessibilityLabel(String(localized: "添加") + label(member)).buttonStyle(.waylineRow).waylineListRow(.compact)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 150)
        }
    }

}
