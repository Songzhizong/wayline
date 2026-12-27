import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionDetail: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var overviewModel
    @ViewState private var editingDefaults = false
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
        GeometryReader { viewport in
            VStack(spacing: theme.metrics.cardGap) {
                if tab != .overview {
                    SourceNavigation(tab: $tab, document: document, compact: viewport.size.width < 810)
                }
                if let document, document.version == item.cacheID {
                    if let error { WaylineNotice(error, kind: .error).dismissible { self.error = nil } }
                    if tab == .overview {
                        WaylineScrollView(parentInset: theme.metrics.large) {
                            VStack(spacing: theme.metrics.cardGap) {
                                warnings(document)
                                configuration(document, compact: viewport.size.width < 770)
                            }
                        }
                    } else {
                        if document.mergeBlocked || document.damagedOverrides || !document.enabled || item.targetKindChanged == true {
                            WaylineScrollView(parentInset: theme.metrics.large) { warnings(document) }
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxHeight: viewport.size.height * 0.32)
                        }
                        if let kind = tab.kind {
                            ResourceList(document: document, kind: kind, open: open, apply: apply,
                                         tab: $tab, collapsed: $collapsedRules)
                                .id(kind)
                        } else {
                            RawSourceView(document: document) { open(.raw) }
                        }
                    }
                } else {
                    unavailable
                }
            }
            .padding(theme.metrics.large)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .toolbar { toolbar(compact: viewport.size.width < 780) }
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

    @ToolbarContentBuilder private func toolbar(compact: Bool) -> some ToolbarContent {
        ToolbarItem(id: "source.navigation", placement: .navigation) {
            PageTitleLayout {
                HStack(spacing: theme.metrics.medium) {
                    Button(Destination.subscriptions.localizedTitle, systemImage: "chevron.left", action: back)
                        .buttonStyle(.waylineGhost).controlSize(.regular)
                        .keyboardShortcut("[", modifiers: .command)
                    Divider().frame(height: 22)
                    Text(label).font(theme.fonts.itemTitle).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: compact ? 130 : 260, alignment: .leading).help(label)
                    if overviewModel.profile == item.id.uuidString {
                        ActiveProfileBadge()
                    }
                }
            }.padding(.leading, theme.metrics.small)
        }.waylineIndependentToolbarItem()
        ToolbarItem { Spacer() }
        if let document, document.version == item.cacheID {
            if let kind = tab.kind, document.enabled && !document.mergeFailed {
                ToolbarItem {
                    Button(String(localized: "添加\(kind.itemTitle)", table: "Subscriptions"), systemImage: "plus") {
                        open(.record(kind, nil, copy: false))
                    }.buttonStyle(.waylinePrimary).controlSize(.regular).disabled(busy)
                }.waylineIndependentToolbarItem()
            }
            ToolbarItem {
                Menu {
                    Button(String(localized: "配置信息", table: "Subscriptions")) { tab = .overview }
                    if tab == .overview { Button("YAML") { tab = .raw } }
                    if document.local {
                        Button(String(localized: "默认节点来源（\(document.links.defaults.owners.count)）", table: "Subscriptions")) { editingDefaults = true }
                    }
                    Button(String(localized: "复制为本地配置", table: "Subscriptions")) {
                        Task { await store.createLocal(name: String(localized: "\(item.name) 副本"), copying: document) }
                    }.disabled(busy || document.mergeBlocked || store.importing)
                    if !document.local, !document.damagedOverrides {
                        Divider()
                        Toggle(String(localized: "启用配置覆写", table: "Subscriptions"), isOn: Binding(get: { document.enabled }, set: { apply(.enable($0)) }))
                            .disabled(busy)
                        Button(String(localized: "清除全部覆写…", table: "Subscriptions")) { clearSnapshot = document; clearing = true }
                            .disabled(busy || document.addedCount + document.removedCount == 0 && document.links.groups.isEmpty)
                    }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.button).buttonStyle(.waylineIcon).controlSize(.regular).menuIndicator(.hidden)
                .accessibilityLabel("更多操作").help("更多操作")
            }.waylineIndependentToolbarItem()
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
            information
            WaylineEmptyState(title: String(localized: "暂无配置内容", table: "Subscriptions"), symbol: "doc",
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
        if !document.notices.isEmpty && (tab == .overview || document.mergeBlocked) {
            if document.notices.count == 1 {
                notice(document, 0)
            } else {
                DisclosureGroup((document.mergeBlocked ? String(localized: "合并已暂停", table: "Subscriptions") : String(localized: "配置提示", table: "Subscriptions")) + "（\(document.notices.count)）") {
                    ForEach(document.notices.indices, id: \.self) { i in
                        notice(document, i)
                    }
                }.disclosureGroupStyle(WaylineDisclosureStyle()).foregroundStyle(theme.colors.warning)
            }
        }
    }

    @ViewBuilder private func configuration(_ document: SourceDocument, compact: Bool) -> some View {
        ResourceOverview(document: document, compact: compact, tab: $tab)
        information
        if document.addedCount + document.removedCount > 0 {
            Text(document.enabled ? String(localized: "附加 \(document.addedCount) 项 · 移除 \(document.removedCount) 项", table: "Subscriptions") : String(localized: "覆写已关闭", table: "Subscriptions"))
                .font(theme.fonts.compactBody).foregroundStyle(theme.colors.accent)
        }
        Text(overviewModel.runtimeNotice).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
        if document.local {
            Button(String(localized: "默认节点来源（\(document.links.defaults.owners.count)）", table: "Subscriptions")) { editingDefaults = true }
                .buttonStyle(.waylineGhost).controlSize(.small)
        }
        if !document.links.dependencies.subtracting([item.id]).isEmpty {
            Text(String(localized: "使用其他配置 · ", table: "Subscriptions") + document.links.dependencies.subtracting([item.id]).map { overviewModel.label($0.uuidString) }.sorted().joined(separator: "、"))
                .font(theme.fonts.compactBody).lineLimit(2)
        }
        let known = document[.groups] + (document.removed[.groups] ?? []) + (document.conflicts[.groups] ?? [])
        let missing = Set(document.links.groups.keys).subtracting(known.map { $0.key(.groups) })
        if overviewModel.current?.id == item.id && overviewModel.mode == .rule {
            if let problem = overviewModel.compositionIssue {
                HStack {
                    WaylineNotice(problem.message, kind: .error)
                    if problem == .fallback {
                        if document.enabled {
                            Button(String(localized: "设置默认出口…", table: "Subscriptions")) {
                                open(.record(.rules, nil, copy: false), addingFallback: true)
                            }.buttonStyle(.waylineGhost).controlSize(.small).disabled(busy)
                        }
                    }
                }
            } else if let result = overviewModel.effective, !result.pending.isEmpty {
                WaylineNotice(String(localized: "已保留引用的集合或筛选条件，实际内容待内核核验。", table: "Subscriptions"))
            }
        }
        if let issue = overviewModel.referenceIssues[item.id] {
            WaylineNotice(issue, kind: .error)
        }
        if !missing.isEmpty && document.enabled && !document.damagedOverrides {
            HStack {
                Text("\(missing.count) 个策略组已不在配置中，其成员调整仍保留。", tableName: "Subscriptions")
                Button(String(localized: "清除失效调整", table: "Subscriptions")) {
                    var links = document.links
                    for name in missing { links.groups[name] = nil }
                    apply(.links(links))
                }.buttonStyle(.waylineGhost).controlSize(.small).disabled(busy)
            }
        }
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

    private func apply(_ change: SourceChange) {
        error = nil
        guard let document, store.beginEditing(document) else { error = SourceIssue.stale.message; return }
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

    private func open(_ action: SourceAction) { open(action, addingFallback: false) }

    private func open(_ action: SourceAction, addingFallback: Bool) {
        guard let document, store.beginEditing(document) else {
            error = SourceIssue.stale.message
            return
        }
        editor = SourceEditorRequest(document: document, action: action, addingFallback: addingFallback)
    }

    private var separator: some View {
        Rectangle().fill(theme.materials.controlBorder).frame(height: 1)
    }

    private var information: some View {
        WaylineSettingsSection(String(localized: "配置信息", table: "Subscriptions"), icon: WaylineSectionIcon.document) {
            infoRow(String(localized: "文件格式", table: "Subscriptions"), item.sizeKB == nil ? "—" : "YAML")
            separator
            infoRow(String(localized: "文件大小", table: "Subscriptions"), item.sizeKB.map { "\($0) KB" } ?? "—")
            separator
            if item.isLocal && item.localFilename == nil {
                infoRow(String(localized: "保存位置", table: "Subscriptions"), String(localized: "本机明文文件", table: "Subscriptions"))
            } else if let filename = item.localFilename {
                infoRow(String(localized: "导入文件", table: "Subscriptions"), filename)
                Text("已保存独立副本。原文件有变化时，请从文件替换。", tableName: "Subscriptions")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    .padding(.top, theme.metrics.small)
            } else {
                infoRow(String(localized: "到期时间"), item.expiresAt?.formatted(date: .abbreviated, time: .omitted) ?? item.expiry ?? String(localized: "未提供"))
            }
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        WaylineSettingsRow(title: title, width: .flexible) {
            Spacer(minLength: 0)
            Text(value).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(value)
        }
    }

}
