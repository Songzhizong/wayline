import SwiftUI
import WaylineApplication
import WaylineDomain
import WaylinePersistence
import UniformTypeIdentifiers

struct SubscriptionDetail: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var overviewModel
    @ViewState private var editingDefaults = false
    @ViewState private var membership: LegacyResource?
    @ViewState private var conflict: LegacyResource?
    @ViewState private var removing: Removal?
    private struct Removal: Identifiable {
        let id = UUID()
        let document: SourceDocument
        let group: String?
        let removed: LegacyResource?
    }
    let item: Subscription
    let store: SubscriptionStore
    let back: () -> Void
    @ViewState private var tab: SourceTab
    @ViewState private var collapsedRules: [SourceListing.Block.ID: Bool] = [:]
    @ViewState private var document: SourceDocument?
    @ViewState private var error: String?
    @ViewState private var editor: SourceEditorRequest?
    @ViewState private var clearing = false
    @ViewState private var clearSnapshot: SourceDocument?
    @ViewState private var retry = 0
    @ViewState private var reading = false
    private var revision: Int { store.revisions[item.id] ?? 0 }
    private var busy: Bool { store.busy.contains(item.id) }
    private var label: String { store.displayLabel(for: item) }

    init(item: Subscription, store: SubscriptionStore, initial: SourceTab, back: @escaping () -> Void) {
        self.item = item
        self.store = store
        self.back = back
        _tab = State(initialValue: initial)
    }

    var body: some View {
        Group {
            if let document, document.version == item.cacheID {
                if tab == .overview { overview(document) }
                else { browser(document) }
            } else {
                FrostDialog(size: .large, title: item.legacyTitle, subtitle: label, symbol: "slider.horizontal.3",
                            cancelTitle: nil, cancel: back, primary: String(localized: "完成"), submit: back) {
                    unavailable
                }
            }
        }
        .sheet(item: $conflict, onDismiss: { store.endEditing(item.id) }) { resource in
            if let document {
                SubscriptionConflictDialog(store: store, document: document, resource: resource, label: label)
            }
        }
        .sheet(item: $membership) { group in
            if let document { MembershipEditor(model: overviewModel, document: document, group: group.row) }
        }
        .sheet(item: $removing) { request in
            confirmation(request)
        }
        .sheet(isPresented: $editingDefaults) {
            if let document { MembershipEditor(model: overviewModel, document: document, group: nil) }
        }
        .task(id: [item.cacheID?.uuidString ?? "", String(revision), String(retry)]) { await load() }
        .sheet(isPresented: $clearing, onDismiss: { clearSnapshot = nil }) {
            let damaged = clearSnapshot?.damagedOverrides == true
            FrostDialog(size: .small, title: damaged ? String(localized: "备份并重置覆写？", table: "Subscriptions") : String(localized: "清除全部覆写？", table: "Subscriptions"), subtitle: "", symbol: "trash",
                        destructive: true, cancel: { clearing = false }, primary: damaged ? String(localized: "备份并重置", table: "Subscriptions") : String(localized: "清除全部覆写", table: "Subscriptions"),
                        submit: {
                            clearing = false
                            guard let clearSnapshot, clearSnapshot.version == document?.version,
                                  clearSnapshot.overrideDigest == document?.overrideDigest else {
                                error = SourceIssue.stale.message
                                return
                            }
                            apply(.clear)
                        }) {
                Text(damaged ? String(localized: "保留损坏文件的副本并重新开始覆写。原始配置不受影响。", table: "Subscriptions") : String(localized: "将永久删除此配置的附加资源、移除记录及成员调整。原始配置不受影响。", table: "Subscriptions"))
            }
        }
        .sheet(item: $editor, onDismiss: { store.endEditing(item.id) }) { request in
            SourceEditor(request: request, item: item, store: store)
        }
    }

    private func overview(_ doc: SourceDocument) -> some View {
        let title = doc.local ? String(localized: "旧版本地配置管理", table: "Subscriptions") :
            String(localized: "旧版配置管理", table: "Subscriptions")
        let subtitle = doc.local && item.createdLocally == true ?
            label + " · " + String(localized: "旧版创建", table: "Subscriptions") : label
        return FrostDialog(size: .large, title: title, subtitle: subtitle,
                           symbol: doc.local ? "doc.badge.gearshape" : "slider.horizontal.3",
                           icon: AnyView(RoutingGlyph.profile(local: doc.local).image),
                           headerAccessory: AnyView(exportButton(doc)), leadingAction: AnyView(controls(doc)),
                           error: error, cancelTitle: nil, cancel: back, primary: String(localized: "完成"), submit: back) {
            warnings(doc)
            if doc.local {
                localContent(doc)
            } else {
                overrides(doc)
            }
        }
    }

    private func exportButton(_ doc: SourceDocument) -> some View {
        Button(doc.local ? String(localized: "导出 YAML…", table: "Subscriptions") :
                String(localized: "导出覆写…", table: "Subscriptions"), systemImage: "square.and.arrow.up") {
            export(doc)
        }.buttonStyle(.waylineSecondary).disabled(!doc.local && doc.overrideYAML.isEmpty)
    }

    @ViewBuilder private func controls(_ doc: SourceDocument) -> some View {
        if doc.local {
            Button(String(localized: "默认节点来源", table: "Subscriptions")) { editingDefaults = true }
                .buttonStyle(.waylineGhost).disabled(busy)
        } else if !doc.damagedOverrides {
            HStack {
                Button(String(localized: "查看覆写内容", table: "Subscriptions"), systemImage: "doc.text") { tab = .raw }
                    .buttonStyle(.waylineGhost)
                Menu {
                    Toggle(String(localized: "启用配置覆写", table: "Subscriptions"),
                           isOn: Binding(get: { doc.enabled }, set: { apply(.enable($0)) }))
                    Button(String(localized: "清除全部覆写…", table: "Subscriptions"), role: .destructive) {
                        clearSnapshot = doc
                        clearing = true
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.button).menuIndicator(.hidden).fixedSize().disabled(busy)
                    .accessibilityLabel(String(localized: "更多操作"))
            }
        }
    }

    private func browser(_ doc: SourceDocument) -> some View {
        VStack(spacing: theme.metrics.cardGap) {
            HStack {
                Button(String(localized: "返回", table: "Subscriptions"), systemImage: "chevron.left") { tab = .overview }
                    .buttonStyle(.waylineGhost).keyboardShortcut("[", modifiers: .command)
                Text(label).font(theme.fonts.contentTitle).lineLimit(1).truncationMode(.middle)
                Spacer()
                exportButton(doc)
                Button("完成", action: back).buttonStyle(.waylinePrimary)
            }
            if doc.local { SourceNavigation(tab: $tab, document: doc) }
            if let error { WaylineNotice(error, kind: .error).dismissible { self.error = nil } }
            if let kind = tab.kind {
                ResourceList(document: doc, kind: kind, open: open, apply: apply, tab: $tab, collapsed: $collapsedRules)
                    .id(kind)
            } else {
                RawSourceView(document: doc) { open(.raw) }
            }
        }
        .padding(theme.metrics.large)
        .frame(width: 800, height: 570).dialogSurface()
        .background {
            Button(String(localized: "返回", table: "Subscriptions")) { tab = .overview }
                .keyboardShortcut(.cancelAction).hidden()
        }
    }

    private func confirmation(_ request: Removal) -> some View {
        let restore = request.removed != nil
        let title = restore ? String(localized: "撤销移除？", table: "Subscriptions") :
            String(localized: "清除失效调整？", table: "Subscriptions")
        let name = request.removed?.displayName ?? request.group ?? ""
        return FrostDialog(size: .small, title: title, subtitle: request.document.hidesName(name) ? "••••" : name,
                           symbol: restore ? "arrow.uturn.backward" : "trash", destructive: !restore,
                           cancel: { removing = nil }, primary: restore ? String(localized: "恢复") :
                            String(localized: "清除失效调整", table: "Subscriptions"), submit: {
            removing = nil
            if let entry = request.removed {
                apply(.restore(entry.kind, [entry.row.id]), snapshot: request.document)
            } else if let group = request.group {
                var links = request.document.links
                links.groups[group] = nil
                apply(.links(links), snapshot: request.document)
            }
        }) {
            Text(restore ? String(localized: "移除记录将被清除。原始资源仍存在时，将重新参与合并。", table: "Subscriptions") :
                    String(localized: "只清除此策略组的成员调整，其他配置保持不变。", table: "Subscriptions"))
        }
    }

    private func export(_ document: SourceDocument) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.yaml]
        panel.nameFieldStringValue = document.local ? "configuration.yaml" : "overrides.yaml"
        panel.message = String(localized: "导出的 YAML 可能包含凭据，不包含外部关联。", table: "Subscriptions")
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            do { try SubscriptionFiles.exportYAML(document.local ? document.text : document.overrideYAML, to: url) }
            catch { self.error = sourceMessage(error) }
        }
    }

    @ViewBuilder private var unavailable: some View {
        if let error {
            WaylineErrorState(String(localized: "无法读取配置", table: "Subscriptions"), detail: error, size: .standard) {
                Button("重新读取") { retry += 1 }
                    .buttonStyle(.waylineSecondary).controlSize(.regular).disabled(reading)
            }
        } else if item.cacheID != nil || busy {
            WaylineLoadingState(String(localized: "正在读取配置…", table: "Subscriptions"), style: .local, delayed: true)
        } else {
            WaylineEmptyState(title: String(localized: "暂无配置内容", table: "Subscriptions"), symbol: "doc", artwork: RoutingGlyph.profile(local: item.isLocal).image,
                              detail: item.isLocal ? String(localized: "请从本地文件导入配置。", table: "Subscriptions") : String(localized: "本机没有配置副本，请重新下载。", table: "Subscriptions"), size: .standard)
        }
    }

    @ViewBuilder private func warnings(_ document: SourceDocument) -> some View {
        if item.targetKindChanged == true {
            WaylineNotice(String(localized: "更新后有同名节点和策略组互换了类型，请核对相关规则及成员。", table: "Subscriptions"))
        }
        if document.damagedOverrides {
            HStack {
                Button("重试读取") { retry += 1 }
                    .buttonStyle(.waylineSecondary).controlSize(.small).waylineLoading(reading)
                Button(String(localized: "备份并重置覆写…", table: "Subscriptions")) { clearSnapshot = document; clearing = true }
                    .buttonStyle(.waylineSecondary).controlSize(.small)
            }.disabled(busy)
        } else if !document.enabled {
            HStack {
                Label(String(localized: "覆写已关闭，当前显示原始资源。", table: "Subscriptions"), systemImage: "info.circle")
                Spacer()
                Button(String(localized: "启用覆写", table: "Subscriptions")) { apply(.enable(true)) }.buttonStyle(.waylineGhost).controlSize(.small)
            }
        }
        // The conflict banner below includes its own explanation and repair action.
        let notices = document.notices.indices.filter { $0 != document.conflictNotice }
        if notices.count > 1 {
            DisclosureGroup(String(localized: "配置提示", table: "Subscriptions") + " (\(notices.count))") {
                ForEach(notices, id: \.self) { i in notice(document, i) }
            }.disclosureGroupStyle(WaylineDisclosureStyle()).foregroundStyle(theme.colors.warning)
        } else if let index = notices.first {
            notice(document, index)
        }
    }

    private func localContent(_ doc: SourceDocument) -> some View {
        Group {
            WaylineNotice(String(localized: "仍按原方式使用，不会自动迁移或改写配置。", table: "Subscriptions"),
                          kind: .info, title: String(localized: "保留原有配置与关联", table: "Subscriptions"))
            ResourceOverview(document: doc, tab: $tab)
            LegacyAssociations(document: doc) { value in
                if let group = value.missingGroup {
                    removing = Removal(document: doc, group: group, removed: nil)
                } else if let owner = value.owner {
                    if owner.kind == .groups { membership = owner }
                    else { open(.record(owner.kind, owner.row, copy: false)) }
                } else { editingDefaults = true }
            }.disabled(busy)
            if let issue = overviewModel.referenceIssues[item.id] { WaylineNotice(issue, kind: .error) }
            if overviewModel.current?.id == item.id && overviewModel.mode == .rule {
                if let problem = overviewModel.compositionIssue { WaylineNotice(problem.message, kind: .error) }
                else if let result = overviewModel.effective, !result.pending.isEmpty {
                    WaylineNotice(String(localized: "已保留引用的集合或筛选条件，实际内容待内核核验。", table: "Subscriptions"))
                }
            }
            Label(String(localized: "本地 YAML 不包含外部关联，导出不会改写现有配置。", table: "Subscriptions"), systemImage: "info.circle")
                .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
        }
    }

    @ViewBuilder private func overrides(_ doc: SourceDocument) -> some View {
        if !doc.damagedOverrides && doc.enabled && !doc.mergeFailed {
            let conflicts = ResourceKind.displayOrder.flatMap { kind in
                (doc.conflicts[kind] ?? []).map { LegacyResource(kind, $0) }
            }
            if let first = conflicts.first {
                WaylineNotice(String(localized: "\(conflicts.count) 项附加资源与订阅重名，原有覆写已保留。", table: "Subscriptions"),
                              title: String(localized: "合并已暂停", table: "Subscriptions")) {
                    Button(String(localized: "处理冲突…", table: "Subscriptions")) { resolve(first, in: doc) }
                        .buttonStyle(.waylineGhost).disabled(busy)
                }
            }
            legacyRows(doc, removed: false)
            legacyRows(doc, removed: true)
            let names = Set((doc[.groups] + (doc.removed[.groups] ?? []) + (doc.conflicts[.groups] ?? [])).map {
                Data($0.key(.groups).utf8)
            })
            ForEach(doc.links.groups.keys.sorted().filter { !names.contains(Data($0.utf8)) }, id: \.self) { name in
                WaylineNotice(String(localized: "策略组已移除", table: "Subscriptions"),
                              title: doc.hidesName(name) ? "••••" : name) {
                    Button(String(localized: "清除失效调整", table: "Subscriptions")) {
                        removing = Removal(document: doc, group: name, removed: nil)
                    }.buttonStyle(.waylineGhost).disabled(busy)
                }
            }
        }
        Label(String(localized: "这里管理已有覆写，策略组成员请在代理页调整。", table: "Subscriptions"), systemImage: "info.circle")
            .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
    }

    private func resolve(_ entry: LegacyResource, in doc: SourceDocument) {
        guard store.beginEditing(doc) else { error = SourceIssue.stale.message; return }
        error = nil
        conflict = entry
    }

    private func load() async {
        if document?.version != item.cacheID { document = nil }
        error = nil
        reading = item.cacheID != nil
        guard reading else { return }
        defer { if !Task.isCancelled { reading = false } }
        do {
            let result = try await store.document(for: item)
            if !Task.isCancelled { document = result }
        } catch {
            if !Task.isCancelled { self.error = sourceMessage(error) }
        }
    }

    private func apply(_ change: SourceChange) { apply(change, snapshot: document) }

    private func apply(_ change: SourceChange, snapshot: SourceDocument?) {
        error = nil
        guard let document = snapshot, store.beginEditing(document) else { error = SourceIssue.stale.message; return }
        Task {
            defer { store.endEditing(item.id) }
            do { try await store.save(change, document: document) }
            catch { self.error = sourceMessage(error) }
        }
    }

    private func notice(_ document: SourceDocument, _ index: Int) -> some View {
        HStack {
            WaylineNotice(document.notices[index])
            if let id = document.proxyProviderNotices[index], document[.proxyProviders].indices.contains(id) {
                Button(String(localized: "查看代理集合", table: "Subscriptions")) { open(.record(.proxyProviders, document[.proxyProviders][id], copy: false)) }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            }
            if let id = document.providerNotices[index], document[.ruleProviders].indices.contains(id) {
                Button(String(localized: "查看规则集", table: "Subscriptions")) { open(.record(.ruleProviders, document[.ruleProviders][id], copy: false)) }
                    .buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
            }
            if let id = document.ruleNotices[index], document[.rules].indices.contains(id) {
                Button("查看规则") { open(.record(.rules, document[.rules][id], copy: false)) }
                    .buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
            }
            if let id = document.groupNotices[index], document[.groups].indices.contains(id) {
                Button("查看策略组") { open(.record(.groups, document[.groups][id], copy: false)) }
                    .buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
            }
        }
    }

    @ViewBuilder private func legacyRows(_ doc: SourceDocument, removed: Bool) -> some View {
        let count = removed ? doc.removedCount : doc.addedCount
        if count > 0 {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(removed ? String(localized: "移除记录", table: "Subscriptions") :
                            String(localized: "附加资源", table: "Subscriptions")).font(theme.fonts.section)
                    WaylineCountBadge(count, size: .compact)
                }
                DialogSection {
                    ForEach(ResourceKind.displayOrder) { kind in
                        let rows = removed ? doc.removed[kind] ?? [] : (doc.conflicts[kind] ?? []) + doc[kind].filter { $0.origin.custom }
                        ForEach(rows) { row in
                            let entry = LegacyResource(kind, row)
                            HStack(spacing: 8) {
                                Image(systemName: kind.symbol).foregroundStyle(kind.tint).frame(width: 20)
                                Text(entry.displayName).font(theme.fonts.label).lineLimit(2).truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading).help(entry.displayName)
                                if removed {
                                    Text(kind.itemTitle).foregroundStyle(theme.colors.muted)
                                    Button(String(localized: "撤销移除…", table: "Subscriptions")) {
                                        removing = Removal(document: doc, group: nil, removed: entry)
                                    }.frame(width: 164, alignment: .trailing)
                                } else {
                                    if row.conflict {
                                        Label(String(localized: "名称冲突", table: "Subscriptions"),
                                              systemImage: "exclamationmark.triangle.fill").foregroundStyle(theme.colors.warning)
                                    } else {
                                        Text("已保留", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                                    }
                                    HStack {
                                        Button(row.conflict ? String(localized: "查看冲突 ›", table: "Subscriptions") :
                                                String(localized: "查看详情")) {
                                            if row.conflict { resolve(entry, in: doc) }
                                            else { open(.record(kind, row, copy: false)) }
                                        }
                                        Menu {
                                            if !row.conflict {
                                                Button(String(localized: "查看与编辑", table: "Subscriptions")) {
                                                    open(.record(kind, row, copy: false))
                                                }
                                            }
                                            Button("删除", role: .destructive) { open(.delete(kind, [row.id])) }
                                        } label: { Image(systemName: "ellipsis.circle") }
                                            .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                                            .accessibilityLabel(String(localized: "更多操作"))
                                    }.frame(width: 164, alignment: .trailing)
                                }
                            }.buttonStyle(.waylineGhost).controlSize(.small).disabled(busy)
                        }
                    }
                }
            }
        }
    }

    private func open(_ action: SourceAction) {
        guard let document, store.beginEditing(document) else {
            error = SourceIssue.stale.message
            return
        }
        editor = SourceEditorRequest(document: document, action: action)
    }
}
