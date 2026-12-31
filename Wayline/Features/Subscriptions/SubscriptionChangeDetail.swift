import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionFieldComparison: View {
    @Environment(\.wayline) private var theme
    let item: SubscriptionChange.Item
    let kind: ResourceKind
    let change: SubscriptionChange
    let current: SubscriptionResources?
    let adjustment: MemberSettings?
    let follow: (ResourceKind, SubscriptionChange.Item) -> Void
    let open: (ResourceKey) -> Void
    @ViewState private var yaml = false
    @ViewState private var changedOnly = true

    private var fields: [SubscriptionChange.Field] {
        item.fields.filter { !changedOnly || $0.changed }
    }

    var body: some View {
        WaylineSegments(title: String(localized: "变更详情", table: "Subscriptions"), values: [false, true],
                        selection: $yaml, label: { $0 ? String(localized: "配置差异", table: "Subscriptions") :
                            String(localized: "变更详情", table: "Subscriptions") }) { value in
            if value {
                Label(String(localized: "配置差异 · 已脱敏", table: "Subscriptions"), systemImage: "lock.shield")
            } else { Text("变更详情", tableName: "Subscriptions") }
        }
        HStack {
            Text(yaml ? String(localized: "配置片段", table: "Subscriptions") :
                    String(localized: "字段变化", table: "Subscriptions")).font(theme.fonts.cardTitle)
            Text(item.position).monospacedDigit().foregroundStyle(theme.colors.muted)
            Spacer()
            if item.before != nil && item.after != nil {
                Toggle(String(localized: "仅看变化", table: "Subscriptions"), isOn: $changedOnly).toggleStyle(.checkbox)
            }
        }
        WaylineScrollView(parentInset: 20) {
            VStack(alignment: .leading, spacing: 14) {
                if yaml {
                    SubscriptionYAMLDifference(item: item, kind: kind, changedOnly: changedOnly)
                } else {
                    comparison
                    if let lists = item.memberships {
                        ForEach(lists, id: \.key) { list in
                            if !list.edits.isEmpty { members(list) }
                        }
                    }
                    if let context = item.context, context.contains(where: { $0.before != nil || $0.after != nil }) {
                        Text("规则上下文", tableName: "Subscriptions").font(theme.fonts.cardTitle)
                        table(context.filter { $0.before != nil || $0.after != nil })
                    }
                    if let adjustment {
                        HStack {
                            Text("当前个人调整", tableName: "Subscriptions").font(theme.fonts.cardTitle)
                            Spacer()
                            Text("不计入原始变更", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                        }
                        WaylineCard {
                            Text("添加 \(adjustment.additions.count) 项 · 排除 \(adjustment.removed.count) 项", tableName: "Subscriptions")
                            if !adjustment.keepOriginal { Text("未保留原始成员", tableName: "Subscriptions") }
                            if adjustment.followDefaults { Text("跟随默认节点来源", tableName: "Subscriptions") }
                            if adjustment.custom != nil { Text("自定义节点来源", tableName: "Subscriptions") }
                        }
                    }
                }
                if kind == .groups && item.memberships == nil || kind == .rules && item.context == nil {
                    Text("旧记录仅显示当时保留的字段。", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                }
                if item.memberships?.contains(where: { $0.total > $0.edits.count }) == true {
                    WaylineNotice(String(localized: "部分明细不可用，请核对当前配置。", table: "Subscriptions"))
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2)
        }.id(yaml)
        Label(String(localized: "仅显示脱敏片段，敏感字段的实际值未保存。", table: "Subscriptions"), systemImage: "lock.shield")
            .font(theme.fonts.caption).foregroundStyle(theme.colors.muted).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var comparison: some View {
        if fields.isEmpty {
            Text("仅顺序调整", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
        } else if kind == .nodes {
            let connection = ["type", "server", "port", "network", "udp"]
            let security = ["password", "uuid", "private-key", "username", "token", "cipher", "tls", "skip-cert-verify", "sni", "header"]
            section(String(localized: "连接信息", table: "Subscriptions"), fields.filter { connection.contains($0.name) })
            section(String(localized: "认证与安全", table: "Subscriptions"), fields.filter { security.contains($0.name) })
            section(String(localized: "其他参数", table: "Subscriptions"), fields.filter { !(connection + security).contains($0.name) })
        } else {
            table(fields)
        }
    }

    @ViewBuilder private func section(_ title: String, _ rows: [SubscriptionChange.Field]) -> some View {
        if !rows.isEmpty {
            Text(title).font(theme.fonts.label)
            table(rows)
        }
    }

    private func table(_ rows: [SubscriptionChange.Field]) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("字段", tableName: "Subscriptions").frame(width: 166, alignment: .leading)
                if item.before != nil { Text("更新前", tableName: "Subscriptions").frame(maxWidth: .infinity, alignment: .leading) }
                if item.after != nil { Text("更新后", tableName: "Subscriptions").frame(maxWidth: .infinity, alignment: .leading) }
            }.font(theme.fonts.label).padding(9).background(theme.colors.muted.opacity(0.08))
            ForEach(Array(rows.enumerated()), id: \.offset) { i, field in
                if i != 0 { theme.listDivider }
                let long = max(field.before?.count ?? 0, field.after?.count ?? 0) > 42 && item.before != nil && item.after != nil
                let layout = long ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
                layout {
                    Text(field.label).frame(width: 166, alignment: .leading)
                    if item.before != nil { value(field, old: true, label: long) }
                    if item.after != nil { value(field, old: false, label: long) }
                }.padding(.horizontal, 9).padding(.vertical, 5)
            }
        }.background(theme.colors.muted.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.colors.muted.opacity(0.18)))
            .textSelection(.enabled)
    }

    private func value(_ field: SubscriptionChange.Field, old: Bool, label: Bool) -> some View {
        let content = old ? field.before : field.after
        let color: Color = old ? .red : .green
        let marked = field.changed && content != nil
        let display: String
        if let raw = content, let n = Int(raw), field.name == "interval" {
            display = Duration.seconds(n).formatted(.units(width: .abbreviated))
        } else if let raw = content, Int(raw) != nil, ["timeout", "tolerance"].contains(field.name) {
            display = raw + " ms"
        } else if let raw = content, !["match", "target"].contains(field.name), let flag = Bool(raw) {
            display = flag ? String(localized: "已启用") : String(localized: "未启用")
        } else { display = content ?? "—" }
        return HStack(alignment: .firstTextBaseline) {
            if label {
                Text(old ? String(localized: "更新前", table: "Subscriptions") : String(localized: "更新后", table: "Subscriptions"))
                    .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            }
            Text(verbatim: display).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(marked ? color.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 4))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func members(_ list: SubscriptionChange.Membership) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(list.key == "use" ? String(localized: "集合来源变化", table: "Subscriptions") :
                        String(localized: "成员变化", table: "Subscriptions")).font(theme.fonts.cardTitle)
                WaylineCountBadge(list.total, size: .compact)
                Spacer()
                ForEach(SubscriptionChange.Action.allCases, id: \.self) { action in
                    let count = list.edits.filter { $0.action == action }.count
                    if count > 0 { Text(action.title + " " + count.formatted()).foregroundStyle(action.color) }
                }
            }
            VStack(spacing: 0) {
                ForEach(Array(list.edits.enumerated()), id: \.offset) { i, edit in
                    if i > 0 { theme.listDivider }
                    member(edit, pool: list.key == "use")
                }
            }.background(theme.colors.muted.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func member(_ edit: SubscriptionChange.Member, pool: Bool) -> some View {
        let token = edit.token ?? ""
        let group = token.hasPrefix("group:")
        let kind: ResourceKind = pool ? .proxyProviders : group ? .groups : .nodes
        let id = group ? String(token.dropFirst(6)) : token
        let related = change.sections.first { $0.kind == kind }?.items.first { $0.id == id && $0.id != item.id }
        let target = current?.resource(token: token)
        let navigable = related != nil || target != nil
        return Button {
            if let related { follow(kind, related) }
            else if let target { open(target) }
        } label: {
            HStack {
                Image(systemName: kind.symbol).foregroundStyle(kind.tint)
                Text(verbatim: edit.name).lineLimit(1).truncationMode(.middle).help(edit.name)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(edit.type ?? "—").frame(width: 120, alignment: .leading)
                Text(edit.action.title).foregroundStyle(edit.action.color)
                Text((edit.before.map { "#\($0)" } ?? "—") + " → " + (edit.after.map { "#\($0)" } ?? "—"))
                    .monospacedDigit().frame(width: 120)
                Image(systemName: "chevron.right").opacity(navigable ? 1 : 0)
            }.padding(8).contentShape(Rectangle())
        }.buttonStyle(.waylineRow).disabled(!navigable)
    }
}

struct SubscriptionImpactDetail: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var model
    let impact: SubscriptionImpact
    let sourceID: UUID
    let eventID: UUID?
    let change: SubscriptionChange
    let index: SubscriptionImpactIndex?
    let follow: (String) -> Void
    let inspect: (SubscriptionChange.Item) -> Void
    var body: some View {
        let status = index?.status(impact) ?? .unknown
        let others = change.impacts.filter { $0.id != impact.id && impact.sharesReference(with: $0) }
        WaylineScrollView(parentInset: 20) {
            VStack(alignment: .leading, spacing: 14) {
                WaylineCard {
                    HStack {
                        if eventID == nil { Text("影响预览", tableName: "Subscriptions") }
                        else { Text("更新时", tableName: "Subscriptions") }
                        Text(impact.severity.title).foregroundStyle(impact.severity.color)
                        Text(eventID == nil ? impact.prediction : impact.message)
                        Spacer()
                    }
                    theme.listDivider
                    HStack {
                        if eventID != nil {
                            Text("当前状态", tableName: "Subscriptions")
                            Text(status.title).foregroundStyle(status.color)
                        } else { Text(impact.title) }
                        Spacer()
                        if impact.severity == .attention && status == .attention,
                           let store = model.personal.sources,
                           let event = store.items.first(where: { $0.id == sourceID })?.history.first(where: { $0.id == eventID }) {
                            let muted = event.mutedWarnings?.contains(impact.id) == true
                            Button(muted ? String(localized: "恢复提醒", table: "Subscriptions") :
                                String(localized: "不再提醒", table: "Subscriptions")) {
                                store.edit(sourceID) { source in
                                    guard let i = source.history.firstIndex(where: { $0.id == eventID }) else { return }
                                    var ids = source.history[i].mutedWarnings ?? []
                                    if muted { ids.remove(impact.id) } else { ids.insert(impact.id) }
                                    source.history[i].mutedWarnings = ids.isEmpty ? nil : ids
                                }
                            }.buttonStyle(.waylineGhost)
                        }
                        if impact.subject.kind == .favorite {
                            SubscriptionFavoriteReview(impacts: change.impacts, preview: eventID == nil)
                        } else {
                            SubscriptionReferenceAction(step: impact.subject)
                        }
                    }
                }
                if !others.isEmpty, impact.referenceOwner?.id != impact.id {
                    Text("上方操作只编辑当前对象，其他引用保持不变。", tableName: "Subscriptions")
                        .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
                Text("影响来源", tableName: "Subscriptions").font(theme.fonts.cardTitle)
                WaylineCard {
                    ForEach(Array(impact.path.enumerated()), id: \.offset) { i, step in
                        if i > 0 { Image(systemName: "arrow.down").foregroundStyle(theme.colors.muted).padding(.leading, 3) }
                        HStack {
                            Image(systemName: step.kind?.symbol ?? "server.rack").foregroundStyle(theme.colors.accent)
                            if let kind = step.kind { Text(kind.title).foregroundStyle(theme.colors.muted) }
                            Text(step.name).font(theme.fonts.label).lineLimit(2)
                            Spacer()
                            if step.kind == nil, let item = change.sections.lazy.compactMap({ $0.items.first { $0.id == step.id } }).first {
                                Button(String(localized: "查看变更", table: "Subscriptions")) { inspect(item) }.buttonStyle(.waylineGhost)
                            } else if i > 0 { SubscriptionReferenceAction(step: step) }
                        }
                    }
                }
                if !others.isEmpty {
                    if let owner = impact.referenceOwner {
                        SharedReferenceNotice(owner: owner, count: others.count + 1)
                    }
                    Text("其他关联影响", tableName: "Subscriptions").font(theme.fonts.cardTitle)
                    ForEach(others) { other in
                        Button { follow(other.id) } label: {
                            HStack {
                                Image(systemName: other.subject.kind?.symbol ?? "link").foregroundStyle(theme.colors.accent)
                                Text(other.title)
                                Text(other.referenceOwner?.id == other.id ? String(localized: "直接引用", table: "Subscriptions") :
                                    String(localized: "间接引用", table: "Subscriptions"))
                                    .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                                Spacer()
                                Text(eventID == nil ? other.prediction : other.message).foregroundStyle(theme.colors.muted)
                                Image(systemName: "chevron.right")
                            }.padding(8).contentShape(Rectangle())
                        }.buttonStyle(.waylineRow)
                    }
                }
            }
        }
    }
}

struct SubscriptionReferenceAction: View {
    @Environment(OverviewModel.self) private var model
    let step: SubscriptionImpact.Step
    var favorite: String?
    var onReturn: (() -> Void)? = nil
    @ViewState private var resource: PersonalSheet?
    @ViewState private var rule: RuleSheet?
    @ViewState private var global: OverviewModel.ExitRequest?
    @ViewState private var membership: SourceEditorRequest?
    @ViewState private var legacy: Subscription?
    @ViewState private var error: String?

    var body: some View {
        VStack {
            repair(step)
            if let error { WaylineNotice(error, kind: .error) }
        }
        .sheet(item: $resource, onDismiss: onReturn) { sheet in PersonalDialog(overview: model, sheet: sheet) { _ in } }
        .sheet(item: $rule, onDismiss: onReturn) { request in
            if request.rule.isGroup { RuleGroupEditor(model: model, request: request) { _ in } }
            else { PersonalRuleEditor(model: model, request: request) { _ in } }
        }
        .sheet(item: $global, onDismiss: onReturn) { request in GlobalExitDialog(model: model, request: request) }
        .sheet(item: $membership, onDismiss: onReturn) { request in
            if case .record(_, let row, _) = request.action {
                MembershipEditor(model: model, document: request.document, group: row)
            }
        }
        .sheet(item: $legacy, onDismiss: onReturn) { item in
            if let store = model.personal.sources, let current = store.items.first(where: { $0.id == item.id }) {
                SubscriptionDetail(item: current, store: store, initial: .overview) { legacy = nil }
            }
        }
    }

    @ViewBuilder private func repair(_ step: SubscriptionImpact.Step) -> some View {
        let library = model.personal.value
        let id = step.owner
        Group {
            switch step.kind {
            case .chain:
                if let chain = library.chains.first(where: { $0.id == id }) {
                    Button(String(localized: "编辑代理链", table: "Rules")) {
                        resource = PersonalSheet(action: .chain(chain), revision: library.revision)
                    }
                }
            case .link:
                if let link = library.links.first(where: { $0.id == id }) {
                    Button(String(localized: "更换引用", table: "Subscriptions")) {
                        resource = PersonalSheet(action: .link(link), revision: library.revision)
                    }
                }
            case .group:
                if let i = library.groups.firstIndex(where: { $0.id == id }) {
                    Button(String(localized: "编辑策略组", table: "Rules")) {
                        resource = PersonalSheet(action: .edit(.groups, i), revision: library.revision)
                    }
                }
            case .rule, .ruleGroup:
                if let id, let row = library.editableRules.rule(id: id) {
                    Button(String(localized: "更换出口", table: "Subscriptions")) {
                        rule = RuleSheet(rule: row, revision: library.ruleSet.revision, parent: library.rules.parent(of: id))
                    }
                }
            case .global:
                Button(String(localized: "更换出口", table: "Subscriptions")) {
                    global = .init(profile: model.profile, origin: model.profile, route: model.global)
                }
            case .favorite:
                if let token = favorite, model.nodes.favorites.contains(token) {
                    Button(String(localized: "取消节点收藏", table: "Nodes")) {
                        Task { await model.nodes.removeFavorite(token) }
                    }.disabled(!model.nodes.ready)
                }
            case .source, .membership:
                if let store = model.personal.sources, let item = store.items.first(where: { $0.id == id }) {
                    let catalog = model.configurations.first { $0.id == id }
                    if step.kind == .source, item.hasLegacyData(catalog) || catalog?.savedLinks.dependencies.isEmpty == false {
                        Button(item.hasLegacyData(catalog) ? item.legacyTitle : String(localized: "查看关联", table: "Subscriptions")) {
                            legacy = item
                        }
                    } else if step.kind == .membership {
                        Button(String(localized: "调整成员", table: "Subscriptions")) {
                            Task {
                                do {
                                    let doc = try await store.document(for: item)
                                    guard let row = doc[.groups].first(where: {
                                        "group:" + ConfigurationCatalog.identity(doc, $0, .groups) == step.id
                                    }) else { throw SourceIssue.stale }
                                    membership = .init(document: doc, action: .record(.groups, row, copy: false))
                                } catch { self.error = sourceMessage(error) }
                            }
                        }
                    }
                }
            default: EmptyView()
            }
        }.buttonStyle(.waylineGhost)
    }
}

struct SharedReferenceNotice: View {
    let owner: SubscriptionImpact.Step
    let count: Int

    var body: some View {
        WaylineNotice(String(localized: "\(count) 项影响来自同一处引用", table: "Subscriptions") + " · " + owner.name +
                      "\n" + String(localized: "编辑共享引用后会重新检查关联对象。", table: "Subscriptions"), kind: .info) {
            SubscriptionReferenceAction(step: owner)
        }
    }
}

struct SubscriptionFavoriteReview: View {
    @Environment(OverviewModel.self) private var model
    let impacts: [SubscriptionImpact]
    let preview: Bool
    @ViewState private var showing = false

    var body: some View {
        Button(String(localized: "查看收藏 ›", table: "Subscriptions")) { showing = true }
            .buttonStyle(.waylineGhost)
            .sheet(isPresented: $showing) {
                FrostDialog(size: .standard, title: String(localized: "收藏节点", table: "Subscriptions"),
                            subtitle: "", symbol: "star.fill", cancelTitle: String(localized: "完成"),
                            cancel: { showing = false }, primary: nil, submit: {}) {
                    if !model.nodes.ready {
                        WaylineNotice(String(localized: "无法重新读取收藏。", table: "Nodes")) {
                            Button("重新读取") { Task { await model.nodes.load() } }
                        }
                    } else {
                        DialogSection {
                            ForEach(impacts.filter { $0.subject.kind == .favorite }) { item in
                                HStack {
                                    Label(item.title, systemImage: "star")
                                    Spacer()
                                    if let token = item.causes.first, model.nodes.favorites.contains(token) {
                                        if preview { Text(item.prediction) }
                                        else { SubscriptionReferenceAction(step: item.subject, favorite: token) }
                                    } else {
                                        Text("已取消收藏", tableName: "Subscriptions")
                                    }
                                }
                            }
                        }
                    }
                }
            }
    }
}
