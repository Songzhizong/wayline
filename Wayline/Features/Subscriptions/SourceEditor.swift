import SwiftUI
import WaylineApplication
import WaylineDomain
import WaylinePersistence

func sourceMessage(_ error: any Error) -> String {
    if let issue = error as? SourceIssue { return issue.message }
    if let failure = error as? Subscription.Failure { return failure.message }
    return String(localized: "无法读取或保存配置，请检查本地副本和文件权限。", table: "Subscriptions")
}

enum SourceAction {
    case raw
    case record(ResourceKind, SourceRow?, copy: Bool)
    case delete(ResourceKind, Set<Int>)

    var title: String {
        switch self {
        case .raw: String(localized: "编辑本地配置", table: "Subscriptions")
        case .record(let kind, let row, let copy): copy ? String(localized: "复制\(kind.tab.localizedTitle)", table: "Subscriptions") : row == nil ? String(localized: "添加\(kind.tab.localizedTitle)", table: "Subscriptions") : String(localized: "编辑\(kind.tab.localizedTitle)", table: "Subscriptions")
        case .delete(let kind, let ids): String(localized: "删除 \(ids.count) 项\(kind.tab.localizedTitle)", table: "Subscriptions")
        }
    }
}

struct SourceEditorRequest: Identifiable {
    let id = UUID()
    let document: SourceDocument
    let action: SourceAction
    var addingFallback = false
}

struct SourceEditor: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    let request: SourceEditorRequest
    let item: Subscription?
    let store: SubscriptionStore
    var memberSources: Binding<[UUID]>?
    var initialSources: [UUID] = []
    var groupNodes: Binding<[String: PersonalLibrary.GroupNode]>?
    @Environment(\.membershipViewport) private var viewport
    var serverPreferences: Binding<ServerPreferences>?
    var initialPreferences = ServerPreferences()
    var personalSave: ((SourceChange) async throws -> Void)?

    private func draft(_ kind: ResourceKind, yaml: String, fields: [String:String] = [:]) throws -> SourceRow {
        if personalSave != nil { return try PersonalEditor.draft(kind, yaml: yaml, fields: fields) }
        return try store.draft(kind, yaml: yaml, fields: fields)
    }
    @ViewState private var values = [String: String]()
    @ViewState private var text = ""
    @ViewState private var advanced = false
    @ViewState private var ruleRevealed = false
    @ViewState private var saving = false
    @ViewState private var error: String?
    @ViewState private var discard = false
    @ViewState private var confirmedDiscard = false
    @ViewState private var changedYAML = false
    @ViewState private var originalText = ""
    @ViewState private var originalValues = [String: String]()

    @ViewState private var trailing = false
    @ViewState private var copying = false
    @ViewState private var automaticPort = false
    @ViewState private var ruleDraft = RuleDraft()
    @Environment(OverviewModel.self) private var model
    @ViewState private var bindings = ConfigurationLinks()
    @ViewState private var ruleChoices: RuleChoices?
    @ViewState private var ruleBuffer = 0
    @ViewState private var proxyDraft = ProxyProviderDraft()
    @ViewState private var managingNodes = false
    @ViewState private var providerReport: RuleProviderSettings.Report?
    @ViewState private var providerDraft = RuleProviderDraft()
    @ViewState private var localOptions = MemberSettings(type: "select")
    @ViewState private var confirmedTesting = false
    @ViewState private var originalOptions = MemberSettings(type: "select")
    @ViewState private var groupDraft = GroupDraft()
    @ViewState private var showingGroupSettings = false
    @ViewState private var yamlGroupFields: [String:String]?
    @ViewState private var options = NodeOptionDraft()
    @ViewState private var confirmRename = false

    private var conflictUses: [String] {
        guard case .record(let kind, let row?, false) = request.action, row.conflict, !copying else { return [] }
        return request.document.usages(of: kind, indices: [row.id])
    }
    @ViewState private var drafts: [String: (text: String, fields: [String: String], baseline: [String: String])] = [:]

    private func selectProtocol(_ type: String) {
        guard let previous = values["type"], type != previous else { return }
        drafts[previous] = (text, values, baseline)
        let saved = drafts[type]
        var next = saved?.fields ?? NodeSettings(type).defaults
        for key in ["name", "server"] { next[key] = values[key] }
        next["port"] = automaticPort ? NodeSettings(type).defaultPort(tls: next["tls"] == "true") : values["port"]
        values = next
        baseline = saved?.baseline ?? [:]
        text = saved?.text ?? ""
        generated = text
        error = nil
    }

    private var readOnly: Bool {
        if case .record(_, let row?, false) = request.action { return !copying && !row.origin.custom }
        return false
    }

    private var title: String {
        if personalSave != nil, case .record(let kind, let row, let copy) = request.action {
            if kind == .groups, !copy {
                return row == nil ? String(localized: "新建策略组", table: "Proxies") : String(localized: "编辑个人策略组", table: "Proxies")
            }
            let resource = kind == .nodes ? String(localized: "代理服务器") : String(localized: "个人策略组")
            return copy ? String(localized: "复制\(resource)", table: "Subscriptions") : row == nil ? String(localized: "添加\(resource)", table: "Subscriptions") : String(localized: "编辑\(resource)", table: "Subscriptions")
        }
        switch request.action {
        case .record(let kind, _, _) where readOnly: return String(localized: "\(kind.tab.localizedTitle)详情", table: "Subscriptions")
        case .record(let kind, _, _) where copying: return String(localized: "复制\(kind.tab.localizedTitle)", table: "Subscriptions")
        case .delete(let kind, let ids):
            let custom = ids.filter { $0 < 0 || request.document[kind][$0].origin.custom }.count
            let verb = custom == 0 ? String(localized: "移除") : custom == ids.count ? String(localized: "删除") : String(localized: "移除与删除", table: "Subscriptions")
            return String(localized: "\(verb) \(ids.count) 项\(kind.tab.localizedTitle)", table: "Subscriptions")
        default: return request.action.title
        }
    }

    private var removalDescription: String {
        guard case .delete(let kind, let ids) = request.action else { return "" }
        if request.document.local { return String(localized: "将删除所选资源，原文件不受影响。", table: "Subscriptions") }
        let raw = request.document[kind].filter { ids.contains($0.id) && !$0.origin.custom }
        let keys = Set(raw.map { $0.key(kind) })
        let count = request.document[kind].filter { !$0.origin.custom && keys.contains($0.key(kind)) }.count
        let custom = ids.count - raw.count
        var messages = [String]()
        if count > 0 {
            messages.append(String(localized: "将移除 \(count) 个原始资源，可在「已移除」中恢复。", table: "Subscriptions"))
            if kind == .rules { messages.append(String(localized: "内容完全相同的原始规则将一并移除。", table: "Subscriptions")) }
        }
        if custom > 0 { messages.append(String(localized: "将永久删除 \(custom) 个附加资源。", table: "Subscriptions")) }
        return messages.joined(separator: "\n")
    }

    private var blockers: [String] {
        guard case .delete(let kind, let ids) = request.action else { return [] }
        return request.document.usages(of: kind, indices: ids, deleting: true)
    }

    private var renameHint: String {
        guard case .record(let kind, let row?, false) = request.action else { return String(localized: "新资源将加入当前配置", table: "Subscriptions") }
        if !request.document.local && request.document.hasOriginalReference(to: kind, index: row.id) { return String(localized: "原始配置仍在引用此名称，暂时无法重命名", table: "Subscriptions") }
        let count = request.document.usages(of: kind, indices: [row.id]).count
        return count == 0 ? String(localized: "当前配置中未发现直接引用", table: "Subscriptions") : String(localized: "重命名将同步更新 \(count) 处引用", table: "Subscriptions")
    }

    private var small: Bool {
        switch request.action {
        case .delete: true
        default: false
        }
    }
    private var dirty: Bool {
        if readOnly { return false }
        if case .record(.rules, let row, _) = request.action {
            return trailing != (request.addingFallback || row?.origin == .append) || ruleText != originalText
        }
        if let serverPreferences, serverPreferences.wrappedValue != initialPreferences { return true }
        if let memberSources, memberSources.wrappedValue != initialSources { return true }
        guard case .record(let kind, _, _) = request.action else { return text != originalText }
        if localOptions != originalOptions { return true }
        if advanced && text != generated { return text != originalText }
        return kind.formChanged(groupDraft.serialized(values), from: originalValues)
            || (changedYAML && text != originalText)
    }
    private var destructive: Bool {
        if case .delete = request.action { return true }
        return false
    }

    @ViewState private var baseline = [String: String]()
    @ViewState private var generated = ""

    private var size: DialogSize {
        switch request.action {
        case .raw: .fullHeightEditor
        case .record(let kind, _, _): kind == .rules ? .standard : .large
        default: .small
        }
    }

    private var symbol: String {
        if !blockers.isEmpty { return "exclamationmark.triangle" }
        switch request.action {
        case .raw: return "chevron.left.forwardslash.chevron.right"
        case .record(let kind, _, _): return kind.symbol
        case .delete: return "trash"
        }
    }

    private var accent: Color {
        if !blockers.isEmpty { return theme.colors.warning }
        switch request.action {
        case .record(.groups, _, _): return theme.colors.indigo
        case .record(.rules, _, _): return theme.colors.mint
        case .delete: return theme.colors.error
        default: return theme.colors.accent
        }
    }

    private var personalServer: Bool {
        if case .record(.nodes, _, _) = request.action { return personalSave != nil }
        return false
    }

    private var editorModes: some View {
        DialogModes(code: Binding(get: { advanced }, set: { switchMode($0) }), readOnly: readOnly, compact: personalServer)
    }

    private var subtitle: String {
        if personalServer { return "" }
        if personalSave != nil { return String(localized: "我的代理 · 跨配置使用", table: "Subscriptions") }
        if readOnly { return String(localized: "原始资源 · 只读", table: "Subscriptions") }
        if !blockers.isEmpty { return String(localized: "请先处理下方引用。", table: "Subscriptions") }
        switch request.action {
        case .raw: return String(localized: "编辑当前来源的完整 YAML 文件", table: "Subscriptions")
        case .record(let kind, let row, let copy):
            if row == nil || copy || copying { return String(localized: "将新\(kind.tab.localizedTitle)添加到当前配置", table: "Subscriptions") }
            return kind == .rules ? String(localized: "调整匹配条件和目标策略", table: "Subscriptions") : renameHint
        default: return ""
        }
    }

    private var primary: String {
        if groupNodes != nil, case .record(_, let row, let copy) = request.action, row == nil || copy {
            return String(localized: "创建")
        }
        if personalSave != nil { return String(localized: "保存") }
        if readOnly { return String(localized: "完成") }
        if !blockers.isEmpty { return String(localized: "知道了") }
        if case .record(let kind, let row, let copy) = request.action, row == nil || copy || copying {
            return String(localized: "添加\(kind.tab.localizedTitle)", table: "Subscriptions")
        }
        if case .delete(let kind, let ids) = request.action {
            let removing = ids.allSatisfy { $0 >= 0 && !request.document[kind][$0].origin.custom }
            return removing ? String(localized: "确认移除", table: "Subscriptions") : String(localized: "确认删除", table: "Subscriptions")
        }
        return String(localized: "保存")
    }

    private var warning: String {
        if item?.isLocal == true { return String(localized: "只修改本地副本。跨配置关联由 Wayline 单独保存，直接改名可能使关联失效。", table: "Subscriptions") }
        return String(localized: "订阅更新会覆盖原文修改。覆写记录将保留并重新匹配。", table: "Subscriptions")
    }

    private var needsTestingConsent: Bool {
        request.document.local && values["type"] != "select" && localOptions.additions.contains { $0.hasPrefix("personal:") }
    }

    private var valid: Bool {
        if readOnly { return true }
        if needsTestingConsent && !confirmedTesting { return false }
        if case .record(.rules, _, _) = request.action {
            return ruleRevealed && ruleChoices != nil && ruleIssue == nil
        }
        if advanced { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard case .record(let kind, _, _) = request.action else { return true }
        if groupNodes != nil && groupDraft.members.isEmpty && !GroupSettings.dynamic(values) { return false }
        if kind == .nodes, let type = values["type"] {
            let settings = NodeSettings(type)
            if settings.known && !settings.validPort(values) { return false }
        }
        if kind == .nodes, values["type"] == "ssh" {
            for field in ["server", "port", "username", "host-key"] {
                if (values[field] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
            }
            if (values["password"] ?? "").isEmpty && (values["private-key"] ?? "").isEmpty { return false }
        }
        if kind == .proxyProviders {
            if values["type"] == "inline", (values["payload"] ?? "").isEmpty { return false }
            if values["type"] == "http", (values["url"] ?? "").isEmpty { return false }
            if values["type"] == "file", (values["path"] ?? "").isEmpty { return false }
        }
        if kind == .ruleProviders {
            if values["type"] == "inline", (providerReport?.count ?? 0) == 0 { return false }
            if !(values["payload"] ?? "").isEmpty, providerReport?.errors != 0 { return false }
            if values["type"] == "http", (values["url"] ?? "").isEmpty { return false }
            if values["type"] == "file", (values["path"] ?? "").isEmpty { return false }
        }
        let key = kind.isProvider ? "provider" : "name"
        return !(values[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var cancelAction: (() -> Void)? {
        if !blockers.isEmpty || readOnly { return nil }
        return { cancel() }
    }

    var body: some View {
        VStack(spacing: 0) {
            if managingNodes {
                ProxyProviderNodes(store: store, document: request.document, readOnly: readOnly,
                                   inline: values["type"] == "inline", yaml: values["payload"] ?? "") { result in
                    if let result { values["payload"] = result.0; values["payloadCount"] = String(result.1) }
                    managingNodes = false
                }
            } else { editor }
        }
        .interactiveDismissDisabled(managingNodes || (blockers.isEmpty && !readOnly))
        .onAppear(perform: configure)
    }

    private var groupTab: Binding<PersonalGroupTab> {
        Binding(get: { advanced ? .yaml : showingGroupSettings ? .settings : .members }, set: { tab in
            switchMode(tab == .yaml)
            // A parse error leaves the user in YAML with their draft intact.
            if !advanced { showingGroupSettings = tab == .settings }
        })
    }

    // Keep the independently scrolling member panes outside the standard form scroll view.
    private var groupWorkspace: some View {
        let m = theme.metrics
        let compact = viewport.height < 580
        return VStack(alignment: .leading, spacing: compact ? m.small : m.large) {
            DialogHeader(size: .editor, title: title, subtitle: compact ? "" : subtitle, symbol: symbol, tint: accent)
                .padding(.horizontal, m.section)
            if case .record(.groups, let row, let copy) = request.action, let memberSources, let groupNodes {
                GroupForm(document: request.document, index: copy ? nil : row?.id, readOnly: false,
                          values: advanced ? .constant(yamlGroupFields ?? values) : $values, draft: $groupDraft,
                          personal: .init(tab: groupTab, sources: memberSources, nodes: groupNodes))
            }
            if advanced {
                VStack(spacing: m.medium) { resourceContent }
                    .padding(.horizontal, m.section)
                    .task(id: text) {
                        guard text != generated else { yamlGroupFields = nil; return }
                        try? await Task.sleep(for: .milliseconds(160))
                        guard !Task.isCancelled else { return }
                        yamlGroupFields = try? draft(.groups, yaml: text).values
                    }
                    .onDisappear { yamlGroupFields = nil }
            }
            DialogFooter(error: error) {
                HStack {
                    if !advanced && values["name", default: ""].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("请输入策略组名称", tableName: "Proxies").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    } else if !advanced && groupDraft.members.isEmpty && !GroupSettings.dynamic(values) {
                        Text("请至少添加一个成员", tableName: "Subscriptions")
                            .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    }
                    Spacer(minLength: 0)
                    DialogActions(busy: saving, enabled: valid, shortcut: .save, cancel: cancel, primary: primary, submit: save)
                }
            }
        }
        .padding(.vertical, compact ? m.medium : m.section)
        .frame(minWidth: 540, idealWidth: min(m.workspaceWidth, max(560, viewport.width - 48)), maxWidth: .infinity,
               minHeight: 440, idealHeight: min(m.workspaceHeight, max(450, viewport.height - 24)), maxHeight: .infinity)
        .dialogSurface()
        .disabled(saving)
        .onChange(of: values) { error = nil }
        .onChange(of: groupDraft.selected) { error = nil }
        .onChange(of: text) { error = nil }
    }

    private var editor: some View {
        Group {
            if groupNodes != nil { groupWorkspace }
            else { standardEditor }
        }
        .sheet(isPresented: $confirmRename) {
            FrostDialog(size: .small, title: String(localized: "同步修改附加引用？", table: "Subscriptions"), subtitle: "", symbol: "link",
                        cancel: { confirmRename = false }, primary: String(localized: "改名并同步", table: "Subscriptions"),
                        submit: { confirmRename = false; save() }) {
                Text("以下附加引用将跟随新名称。原始配置中的同名引用将保留。", tableName: "Subscriptions")
                ForEach(conflictUses, id: \.self) { Text($0).waylineListRow(.compact, interactive: false) }
            }
        }
        .sheet(isPresented: $discard, onDismiss: {
            if confirmedDiscard { dismiss() }
        }) {
            FrostDialog(size: .small, title: String(localized: "放弃未保存的修改？", table: "Subscriptions"), subtitle: "", symbol: "trash",
                        destructive: true, cancelTitle: String(localized: "继续编辑", table: "Subscriptions"), cancel: { discard = false },
                        primary: String(localized: "放弃修改", table: "Subscriptions"), submit: { confirmedDiscard = true; discard = false }) {
                Text("关闭后，本次编辑的内容将不会保存。", tableName: "Subscriptions")
            }
        }
    }

    private var standardEditor: some View {
        FrostDialog(size: size, title: blockers.isEmpty ? title : String(localized: "无法") + title,
                    subtitle: subtitle, symbol: personalServer ? "server.rack" : symbol, tint: accent,
                    source: small || personalServer ? nil : (item?.name ?? String(localized: "我的代理")),
                    headerAccessory: personalServer ? AnyView(editorModes.frame(width: 150)) : nil,
                    leadingAction: personalServer && !advanced && values["type"] == "ssh" && !(values["private-key"] ?? "").isEmpty
                        ? AnyView(SSHKeyStorageNotice()) : nil,
                    error: error ?? ruleNotice, busy: saving, destructive: destructive && blockers.isEmpty,
                    enabled: valid, shortcut: small || readOnly || !blockers.isEmpty ? .submit : .save, cancel: cancelAction,
                    primary: primary, submit: {
                        if !blockers.isEmpty || readOnly { dismiss() }
                        else if !conflictUses.isEmpty {
                            if case .record(let kind, let row?, _) = request.action {
                                do {
                                    let name = advanced ? try draft(kind, yaml: text).key(kind) : values[kind.isProvider ? "provider" : "name"]
                                    if name == row.key(kind) { save(); return }
                                } catch { self.error = sourceMessage(error); return }
                            }
                            confirmRename = true
                        } else { save() }
                    }) {
            dialogContent
        }
    }

    @ViewBuilder private var dialogContent: some View {
        if !blockers.isEmpty {
            DialogSection(title: String(localized: "引用位置（\(blockers.count)）", table: "Subscriptions")) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(blockers, id: \.self) { location in
                        Text(location).lineLimit(1).truncationMode(.middle).help(location)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .waylineListRow(.compact, separator: location != blockers.last, interactive: false)
                    }
                }
            }
        } else {
            if case .raw = request.action { WaylineNotice(warning) }
            if small {
                Text(removalDescription)
            } else {
                if case .record(.rules, _, _) = request.action, !readOnly, !request.document.local, !request.addingFallback {
                    WaylineFormField(title: String(localized: "添加位置", table: "Subscriptions"), inline: true) {
                        WaylineSegments(title: String(localized: "添加位置", table: "Subscriptions"), values: [false, true], selection: $trailing) { $0 ? String(localized: "后置规则") : String(localized: "前置规则") }
                    }
                    Text(trailing ? String(localized: "在原始普通规则之后、首条兜底规则之前匹配。", table: "Subscriptions") : String(localized: "优先于原始规则匹配。", table: "Subscriptions"))
                        .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
                content
                if needsTestingConsent {
                    Toggle(String(localized: "允许通过所选个人代理测速和自动转发流量", table: "Subscriptions"), isOn: $confirmedTesting).waylineCheckbox()
                }
                if readOnly, request.document.enabled, !request.document.mergeFailed, case .record(let kind, let row?, _) = request.action,
                   row.origin != .removed {
                    Button(String(localized: "复制为新\(kind.tab.localizedTitle)", table: "Subscriptions")) {
                        copying = true
                        configure()
                    }.buttonStyle(.waylineGhost).controlSize(.small)
                }
            }
        }
    }

    private func cancel() {
        if dirty { discard = true } else { dismiss() }
    }

    private func configure() {
        switch request.action {
        case .raw:
            text = request.document.text
            advanced = true
        case .record(let kind, let row, let copy):
            if let row {
                values = row.values
                text = row.yaml
                if kind == .proxyProviders {
                    do { values = try draft(kind, yaml: text).values }
                    catch { self.error = sourceMessage(error) }
                }
            } else {
                switch kind {
                case .nodes:
                    values = NodeSettings(personalSave == nil ? "trojan" : "socks5").defaults
                    automaticPort = true
                case .groups: values = ["type": "select"]
                case .proxyProviders: values = ["type":"http"]
                case .ruleProviders: values = RuleProviderSettings.defaults
                case .rules: text = request.addingFallback ? "MATCH," : RuleDraft().text
                }
            }
            if kind == .groups && request.document.local {
                localOptions = row.flatMap { request.document.links.groups[$0.title] } ?? MemberSettings(type: row?.type ?? "select")
                if row == nil { localOptions.followDefaults = !request.document.links.defaults.owners.isEmpty }
                originalOptions = localOptions
            }
            trailing = request.addingFallback || row?.origin == .append
            if (copy || copying), let row, kind != .rules {
                let taken = Set((kind.isProvider ? request.document[kind] + (request.document.conflicts[kind] ?? []) + (request.document.removed[kind] ?? []) :
                    request.document[.nodes] + request.document[.groups]).map { $0.key(kind) })
                let original = row.title == "••••" ? kind.tab.localizedTitle : row.key(kind)
                let base = String(localized: "\(original) 副本")
                var name = base
                var i = 2
                while taken.contains(name) { name = "\(base) \(i)"; i += 1 }
                let key = kind.isProvider ? "provider" : "name"
                do {
                    var updates = [key: name]
                    if kind.isProvider && row.type == "http" { updates["path"] = "" }
                    if kind == .proxyProviders && row.providerIssue == nil {
                        for field in ["interval", "size-limit", "health-check.interval", "health-check.timeout", "override.routing-mark"] {
                            updates[field] = row.values[field]
                        }
                    }
                    let copy = try draft(kind, yaml: text, fields: updates)
                    text = copy.yaml
                    values[key] = name
                    if kind.isProvider { values = copy.values }
                } catch { self.error = sourceMessage(error) }
            }
            advanced = false
            if kind == .rules {
                ruleRevealed = row?.title != "••••"
                var doc = request.document
                if doc.local {
                    bindings = ConfigurationCatalog.ruleOptions(doc, sources: model.configurations, personal: model.personal.catalog)
                    doc.links = bindings
                }
                ruleChoices = RuleChoices(doc)
                ruleDraft = RuleDraft(text)
                let parsed = ParsedRule(text)
                advanced = !ruleRevealed || !parsed.formSupported || (row != nil && parsed.issue != nil)
            }
            if kind == .groups { groupDraft.acceptYAML(values) }
            baseline = values
            if row == nil { baseline = [:] }
        default: break
        }
        generated = text
        originalText = text
        originalValues = values
    }

    private var changes: [String: String] {
        if case .record(.proxyProviders, _, _) = request.action {
            return ProxyProviderDraft.edits(values, from: baseline)
        }
        return groupDraft.serialized(values).filter { baseline[$0.key] != $0.value }
    }

    private func switchMode(_ next: Bool) {
        guard case .record(let kind, _, _) = request.action, next != advanced else { return }
        do {
            if readOnly {
                advanced = next
                return
            }
            if next && (!changes.isEmpty || text.isEmpty) {
                let generatedRow = try draft(kind, yaml: text, fields: changes)
                text = generatedRow.yaml
                if kind == .groups || kind.isProvider {
                    values = generatedRow.values
                    if kind == .groups { groupDraft.acceptYAML(values) }
                }
                generated = text
                baseline = values
            } else if !next && text != generated {
                let row = try draft(kind, yaml: text)
                if kind == .proxyProviders {
                    if let issue = row.providerIssue ?? ProxyProviderSettings.incompatible(row.values) { throw SourceIssue.invalid(issue) }
                    proxyDraft = ProxyProviderDraft()
                }
                if kind == .ruleProviders {
                    if let issue = row.providerIssue ?? RuleProviderSettings.incompatible(row.values) {
                        throw SourceIssue.invalid(issue)
                    }
                    providerDraft = RuleProviderDraft()
                }
                if kind == .nodes {
                    if row.values["port"] != values["port"] { automaticPort = false }
                    options = NodeOptionDraft()
                    drafts.removeAll()
                }
                if kind == .groups {
                    if let issue = row.groupIssue { throw SourceIssue.invalid(issue) }
                    if let issue = GroupSettings.incompatible(row.values) { throw SourceIssue.invalid(issue) }
                    groupDraft.acceptYAML(row.values)
                    text = row.yaml
                }
                changedYAML = true
                values = row.values
                baseline = values
                generated = text
            }
            error = nil
            advanced = next
        } catch { self.error = sourceMessage(error) }
    }

    @ViewBuilder private var content: some View {
        if case .record(.rules, let row, _) = request.action {
            if let ruleChoices {
                ruleContent(row, choices: ruleChoices)
                    .onChange(of: ruleText) { error = nil }
            }
        } else {
            resourceContent
        }
    }

    @ViewBuilder private var resourceContent: some View {
        if case .record(let kind, _, _) = request.action, kind != .rules, !personalServer, groupNodes == nil {
            editorModes
        }
        if advanced {
            if groupNodes != nil {
                YAMLTextView(text: $text, editable: true).frame(maxHeight: .infinity)
            } else if case .raw = request.action {
                YAMLTextView(text: $text, editable: true)
                    .frame(minHeight: 160, maxHeight: .infinity)
            } else {
                YAMLTextView(text: $text, editable: !readOnly)
                    .frame(height: min(theme.metrics.fragmentHeight, max(160, available - 350)))
            }
            HStack {
                Text(readOnly ? String(localized: "⌘F 查找", table: "Subscriptions") : String(localized: "⌘F 查找   ⌥⌘F 替换   ⌘Z 撤销", table: "Subscriptions"))
                Spacer()
                Text("UTF-8   ·   \(text.utf8.count.formatted()) 字节", tableName: "Subscriptions")
            }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
        } else if case .record(let kind, let row, let isCopy) = request.action {
            if kind == .nodes {
                let copy = copying || isCopy
                if let row, !readOnly, row.type != values["type"] {
                    WaylineNotice(String(localized: "切换协议会替换原协议的专有参数，包括仅在 YAML 中填写的字段。切回原协议可恢复草稿。", table: "Subscriptions"))
                }
                NodeForm(document: request.document, index: copy ? nil : row?.id, readOnly: readOnly,
                         values: $values, automaticPort: $automaticPort, options: $options, selectProtocol: selectProtocol, personal: personalSave != nil, serverPreferences: serverPreferences)
                    .id(values["type"])
            } else if kind == .groups {
                if let issue = row?.groupIssue, readOnly { WaylineNotice(issue) }
                GroupForm(document: request.document, index: copying || isCopy ? nil : row?.id, readOnly: readOnly,
                          values: $values, draft: $groupDraft, localOptions: request.document.local ? $localOptions : nil)
                    .id(readOnly)
            } else if kind == .proxyProviders {
                ProxyProviderForm(document: request.document, row: copying || isCopy ? nil : row,
                                  readOnly: readOnly, values: $values, draft: $proxyDraft,
                                  manage: { managingNodes = true })
                    .id(readOnly)
                    .onChange(of: values) { error = nil }
            } else {
                RuleProviderForm(document: request.document, row: isCopy || copying ? nil : row,
                                 readOnly: readOnly, values: $values, draft: $providerDraft, report: $providerReport)
                    .id(readOnly)
                    .onChange(of: values) { error = nil }
            }
        }
    }

    private var ruleText: String { advanced ? text : ruleDraft.text }
    private var ruleNotice: String? {
        guard case .record(.rules, let row, _) = request.action, ruleRevealed, ruleChoices != nil,
              row != nil || ruleText != originalText else { return nil }
        return ruleIssue
    }

    private var ruleIssue: String? {
        if !advanced, let issue = ruleDraft.serializationIssue { return issue }
        return ruleChoices?.issue(ParsedRule(ruleText))
    }

    private func switchRuleMode(_ next: Bool) {
        guard next != advanced else { return }
        do {
            if next {
                if let issue = ruleDraft.serializationIssue {
                    throw SourceIssue.invalid(issue)
                }
                text = ruleDraft.text
            } else if text != ruleDraft.text || !ParsedRule(text).formSupported {
                try ruleDraft.accept(ParsedRule(text))
            }
            advanced = next
            error = nil
        } catch { self.error = sourceMessage(error) }
    }

    private func selectLogic(_ key: String) {
        let target = ruleDraft.target
        switch key {
        case "SUB-RULE": text = "SUB-RULE,(NETWORK,TCP),"
        case "NOT": text = "NOT,((NETWORK,UDP)),\(target)"
        default: text = "\(key),((NETWORK,TCP),(DST-PORT,443)),\(target)"
        }
        advanced = true
        error = nil
    }

    @ViewBuilder private func ruleContent(_ row: SourceRow?, choices: RuleChoices) -> some View {
        let parsed = ParsedRule(ruleText)
        if !ruleRevealed {
            WaylineNotice(String(localized: "此规则可能包含敏感信息，请避免共享屏幕。", table: "Subscriptions"))
            Button(readOnly ? String(localized: "显示规则", table: "Subscriptions") : String(localized: "显示并编辑规则", table: "Subscriptions")) { ruleRevealed = true }
                .buttonStyle(.waylinePrimary).controlSize(.regular)
        } else {
            if readOnly {
                DialogSection(title: String(localized: "匹配条件")) {
                    WaylineInfoRow(String(localized: "规则类型", table: "Subscriptions"), value: RuleSettings.labels[parsed.base] ?? row?.type ?? String(localized: "未知"))
                    if let row, row.origin != .removed { WaylineInfoRow(String(localized: "合并位置", table: "Subscriptions"), value: String(localized: "第 \(row.id + 1) 条", table: "Subscriptions")) }
                    if !parsed.payload.isEmpty { WaylineInfoRow(String(localized: "匹配内容", table: "Subscriptions"), value: parsed.payload) }
                    WaylineInfoRow(parsed.type == "SUB-RULE" ? String(localized: "子规则") : String(localized: "目标策略", table: "Subscriptions"), value: parsed.target)
                    if parsed.source { WaylineInfoRow(String(localized: "匹配方向", table: "Subscriptions"), value: String(localized: "来源")) }
                    if !parsed.parameters.isEmpty { WaylineInfoRow(String(localized: "附加参数", table: "Subscriptions"), value: parsed.parameters.joined(separator: ", ")) }
                    if !parsed.providers.isEmpty { WaylineInfoRow(String(localized: "规则集"), value: parsed.providers.joined(separator: "、")) }
                }.textSelection(.enabled)
                DialogSection(title: String(localized: "完整规则", table: "Subscriptions")) { Text(verbatim: ruleText).font(.body.monospaced()).textSelection(.enabled) }
            } else {
                DialogModes(code: Binding(get: { advanced }, set: { switchRuleMode($0) }), rule: true)
                if advanced {
                    Text("每次一条规则，不含 YAML 列表符号和外层引号。", tableName: "Subscriptions").font(theme.fonts.caption)
                    YAMLTextView(text: $text, editable: true).id(ruleBuffer).frame(height: 128)
                    if parsed.targetRange != nil {
                        RuleTarget(choices: choices, target: Binding(get: { parsed.target }, set: {
                            text = parsed.replacingTarget($0)
                            ruleBuffer += 1
                        }), sub: parsed.type == "SUB-RULE")
                    }
                    if RuleSettings.logic.contains(parsed.type) {
                        Text("子条件用括号包围，不填写出口。逻辑规则仅支持文本编辑。", tableName: "Subscriptions").font(theme.fonts.caption)
                        if !parsed.providers.isEmpty { Text(String(localized: "引用规则集 · ", table: "Subscriptions") + parsed.providers.joined(separator: "、")) }
                    }
                } else {
                    RuleForm(draft: $ruleDraft, choices: choices, document: request.document, selectLogic: selectLogic)
                }
                if parsed.type == "MATCH" && !request.document.local && !request.addingFallback {
                    WaylineNotice(trailing ? String(localized: "此规则优先于原始兜底规则，可能使其无法命中。", table: "Subscriptions") : String(localized: "此规则可能使后续原始规则和后置规则无法命中。", table: "Subscriptions"))
                }
            }
        }
    }

    @Environment(\.dialogHeight) private var available

    private func save() {
        guard !saving, blockers.isEmpty else { return }
        let change: SourceChange
        switch request.action {
        case .raw: change = .raw(text)
        case .record(let kind, let row, let copy):
            let index = copy || copying ? nil : row?.id
            if kind == .rules {
                guard valid else { return }
                if index != nil, let row, row.yaml == ruleText, (row.origin == .append) == trailing {
                    dismiss()
                    return
                }
                change = request.document.local ? .localRule(index, ruleText, bindings) : .rule(index, ruleText, append: trailing)
            } else if advanced { change = .fragment(kind, index, text) }
            else if kind.isProvider && !changedYAML && !copy && !copying && text == originalText {
                if changes.isEmpty && index != nil { dismiss(); return }
                change = .fields(kind, index, changes)
            } else {
                do {
                    let yaml = changes.isEmpty ? text : try draft(kind, yaml: text, fields: changes).yaml
                    change = .fragment(kind, index, yaml)
                } catch { self.error = sourceMessage(error); return }
            }
        case .delete(let kind, let ids): change = .delete(kind, ids)
        }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                if let personalSave { try await personalSave(change) }
                else if request.document.local, case .fragment(.groups, let index, let yaml) = change {
                    try await store.save(.localGroup(index, yaml, localOptions), document: request.document)
                } else { try await store.save(change, document: request.document) }
                dismiss()
            } catch { self.error = sourceMessage(error) }
        }
    }
}
