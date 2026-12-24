import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionDetail: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var overviewModel
    @ViewState private var editingDefaults = false
    @ViewState private var confirmingReplace = false
    let item: Subscription
    let store: SubscriptionStore
    let viewport: CGSize
    @ViewState private var tab = SourceTab.overview
    @ViewState private var collapsedRules: [SourceListing.Block.ID: Bool] = [:]
    @ViewState private var document: SourceDocument?
    @ViewState private var error: String?
    @ViewState private var editor: SourceEditorRequest?
    let reimport: () -> Void
    private var historyTitle: String { item.isLocal ? String(localized: "导入记录", table: "Subscriptions") : String(localized: "更新记录") }
    @ViewState private var clearing = false
    @ViewState private var clearSnapshot: SourceDocument?
    @ViewState private var retry = 0
    @ViewState private var reading = false
    private var revision: Int { store.revisions[item.id] ?? 0 }
    @ViewState private var deleting = false
    @ViewState private var history = false
    @ViewState private var renaming = false
    @ViewState private var draft = ""
    @ViewState private var subscriptionDraft: SubscriptionEditDraft?
    @FocusState private var focus: Field?
    private enum Field { case name }
    private var single: Bool { store.items.count == 1 }
    private var busy: Bool { store.busy.contains(item.id) }

    var body: some View {
        VStack(spacing: theme.metrics.cardGap) {
            header
            if document?.version == item.cacheID, document != nil, let error {
                WaylineNotice(error, kind: .error).dismissible { self.error = nil }
            }
            SourceNavigation(tab: $tab, document: document)
            if tab == .overview { sourceSummary }
            if let document, document.version == item.cacheID {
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
                switch tab {
                case .overview:
                    if document.local {
                        Button(String(localized: "默认节点来源（\(document.links.defaults.owners.count)）", table: "Subscriptions")) { editingDefaults = true }
                            .buttonStyle(.waylineGhost).controlSize(.small)
                            .sheet(isPresented: $editingDefaults) {
                                MembershipEditor(model: overviewModel, document: document, group: nil)
                            }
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

                case .raw:
                    RawSourceView(document: document) { open(.raw) }
                default:
                    if let kind = tab.kind {
                        ResourceList(document: document, kind: kind, open: open, apply: apply, collapsed: $collapsedRules)
                            .id(kind)
                    }
                }
            } else if let error {
                WaylineErrorState(String(localized: "无法读取配置", table: "Subscriptions"), detail: error, size: .standard) {
                    Button("重新读取") { retry += 1 }
                        .buttonStyle(.waylineSecondary).controlSize(.regular).disabled(reading)
                }
            } else if item.cacheID != nil {
                WaylineLoadingState(String(localized: "正在读取配置…", table: "Subscriptions"), style: .local, delayed: true).padding()
            } else if !busy && !item.failed {
                WaylineEmptyState(title: String(localized: "暂无配置内容", table: "Subscriptions"), symbol: "doc",
                                  detail: item.isLocal ? String(localized: "请从本地文件导入配置。", table: "Subscriptions") : String(localized: "本机没有配置副本，请重新下载。", table: "Subscriptions"), size: .standard)
            }
            if tab == .overview {
                overview
                DisclosureGroup(String(localized: "配置信息", table: "Subscriptions")) {
                    information
                    if let document { ResourceOverview(document: document, compact: viewport.width < 770, tab: $tab) }
                }.disclosureGroupStyle(WaylineDisclosureStyle())
            }
        }
        .padding(theme.metrics.large)
        .frame(idealHeight: tab == .raw ? viewport.height : nil, alignment: .top)
        .task(id: [item.cacheID?.uuidString ?? "", String(revision), String(retry)]) { await load() }
        .alert(String(localized: "从文件替换配置？", table: "Subscriptions"), isPresented: $confirmingReplace) {
            Button("取消", role: .cancel) {}
            Button("选择文件…") { reimport() }
        } message: {
            Text("将替换本地资源和规则，并清除组成员调整和规则关联。其他配置引用的资源可能失效，原文件不会更改。", tableName: "Subscriptions")
        }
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
        .sheet(isPresented: $deleting) {
            FrostDialog(size: .small, title: String(localized: "删除配置？", table: "Subscriptions"), subtitle: "", symbol: "trash",
                        destructive: true, cancel: { deleting = false }, primary: String(localized: "确认删除", table: "Subscriptions"),
                        submit: { deleting = false; store.remove(item.id) }) {
                DialogSection {
                    Text(item.name).font(theme.fonts.section).lineLimit(2).truncationMode(.middle)
                    Text(item.isLocal ? String(localized: "仅删除本地副本和记录，原文件不受影响。", table: "Subscriptions") : String(localized: "将移除订阅地址、本地配置、覆写和更新记录。", table: "Subscriptions"))
                }
            }
        }
        .sheet(item: $subscriptionDraft) { original in
            SubscriptionForm(store: store, original: original)
        }
        .sheet(isPresented: $history) {
            FrostDialog(size: .standard, title: historyTitle, subtitle: String(localized: "按时间从新到旧排列，最多保留 100 条", table: "Subscriptions"),
                        symbol: "clock.arrow.circlepath", source: item.name,
                        primary: String(localized: "完成"), submit: { history = false }) {
                DialogSection {
                    LazyVStack(spacing: 0) { historyRows(limit: item.history.count) }
                }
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

    @ViewBuilder private var overview: some View {
        if !item.isLocal || !item.history.isEmpty {
            WaylineCard {
                WaylineCardHeader(historyTitle) {
                    Button { history = true } label: {
                        HStack(spacing: 4) {
                            Text("查看全部")
                            Image(systemName: "chevron.right").font(theme.fonts.caption.bold())
                        }
                    }.buttonStyle(.waylineGhost).controlSize(.small)
                }
                VStack(spacing: 0) { historyRows(limit: single ? 5 : 3) }
            }
        }
    }

    private var header: some View {
        HStack(spacing: theme.metrics.medium) {
            ProfileArtwork(local: item.isLocal, size: 32)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    if renaming {
                        WaylineField(focused: focus == .name, size: .compact) {
                            TextField(String(localized: "来源名称", table: "Subscriptions"), text: $draft)
                            .focused($focus, equals: .name).onSubmit(saveName)
                            .onExitCommand { renaming = false }
                        }
                        Button("保存", action: saveName).buttonStyle(.waylinePrimary)
                        Button("取消") { renaming = false }.buttonStyle(.waylineSecondary)
                    } else {
                        Text(item.name).font(theme.fonts.itemTitle).accessibilityAddTraits(.isHeader)
                        if item.isLocal {
                            Button { beginRename() } label: { Image(systemName: "pencil") }
                                .buttonStyle(.waylineIcon).controlSize(.small).accessibilityLabel(String(localized: "重命名"))
                        } else {
                            Button(String(localized: "编辑订阅", table: "Subscriptions"), systemImage: "pencil", action: editSubscription)
                                .buttonStyle(.waylineSecondary).controlSize(.small)
                        }
                    }
                    if item.editedSizeKB != nil {
                        WaylineTag(String(localized: "已修改"), kind: .highlighted).fixedSize()
                    }
                }
            }.lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if overviewModel.profile != item.id.uuidString && !renaming {
                Button(String(localized: "设为当前配置", table: "Subscriptions")) { overviewModel.profile = item.id.uuidString }
                    .buttonStyle(.waylinePrimary).disabled(!overviewModel.choices.contains(item.id.uuidString) || busy)
            }
            Button {
                if item.isLocal { confirmingReplace = true } else { store.refresh(item.id) }
            } label: {
                Label(item.isLocal ? String(localized: "从文件替换", table: "Subscriptions") : item.failed ? String(localized: "重试") : String(localized: "立即更新", table: "Subscriptions"),
                      systemImage: item.isLocal ? "square.and.arrow.down" : "arrow.triangle.2.circlepath")
            }
            .buttonStyle(.waylineSecondary).controlSize(.large).fixedSize()
            .waylineLoading(busy).disabled(item.isLocal && store.importing)
            .keyboardShortcut("r", modifiers: single ? .command : [.command, .shift])
            if document?.local == true {
            Button { open(.raw) } label: {
                Label(String(localized: "编辑配置", table: "Subscriptions"), systemImage: "pencil")
            }
                .buttonStyle(.waylineSecondary).controlSize(.large).fixedSize().disabled(document == nil || document?.damagedOverrides == true || busy)
            }
            Menu {
                if let document {
                    Button(String(localized: "复制为本地配置", table: "Subscriptions")) {
                        Task { await store.createLocal(name: String(localized: "\(item.name) 副本"), copying: document) }
                    }.disabled(busy || document.mergeBlocked || store.importing)
                }
                if overviewModel.profile == item.id.uuidString {
                    Button("取消使用并直连") { overviewModel.profile = "" }
                }
                if item.isLocal { Button("重命名") { beginRename() } }
                Button(historyTitle) { history = true }
                Divider()
                if let document, !document.local, !document.damagedOverrides {
                    Toggle(String(localized: "启用配置覆写", table: "Subscriptions"), isOn: Binding(get: { document.enabled }, set: { apply(.enable($0)) }))
                        .disabled(busy)
                    Button(String(localized: "清除全部覆写…", table: "Subscriptions")) { clearSnapshot = document; clearing = true }
                        .disabled(busy || document.addedCount + document.removedCount == 0 && document.links.groups.isEmpty)
                    Divider()
                }
                Button(String(localized: "删除配置", table: "Subscriptions"), role: .destructive) { deleting = true }.disabled(item.isLocal && busy)
            } label: {
                Image(systemName: "ellipsis")
            }.menuStyle(.button)
                .buttonStyle(.waylineIcon).controlSize(.large).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("更多操作").help("更多操作")
        }
    }

    private var sourceSummary: some View {
        WaylineCard {
            VStack(alignment: .leading, spacing: theme.metrics.large) {
                if !item.isLocal {
                    if let usage = item.usage {
                        UsageBar(usage: usage, failed: item.failed)
                    }
                    theme.listDivider
                    schedule
                }
                HStack {
                    if let last = item.history.first, !item.failed {
                        WaylineStatusBadge(.init(subscriptionTime(last.date) + item.updateTimeSuffix, .success),
                                           style: .inline, marker: .symbol)
                    }
                    if let expiry = item.expiresAt {
                        Text(String(localized: "到期时间") + " " + expiry.formatted(date: .abbreviated, time: .omitted))
                    }
                    Spacer()
                    Text(overviewModel.runtimeNotice)
                }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                if let document, document.addedCount + document.removedCount > 0 {
                    Text(document.enabled ? String(localized: "附加 \(document.addedCount) 项 · 移除 \(document.removedCount) 项", table: "Subscriptions") : String(localized: "覆写已关闭", table: "Subscriptions"))
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.accent)
                }
                if let problem = item.history.first?.result.problem, !busy, let status = item.updateStatus(busy: false) {
                    let extra = item.cacheID != nil ? String(localized: "，已保留上次成功的配置。", table: "Subscriptions") : item.isLocal ? String(localized: "，尚未导入配置。", table: "Subscriptions") : String(localized: "，尚未下载配置。", table: "Subscriptions")
                    WaylineNotice(problem + extra, kind: status.tone == .warning ? .warning : .error)
                }
            }
        }
    }

    private var separator: some View {
        Rectangle().fill(theme.materials.controlBorder).frame(height: 1)
    }

    private var information: some View {
        WaylineSettingsSection(String(localized: "配置信息", table: "Subscriptions"), symbol: "doc.text") {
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

    private func binding<T>(_ path: WritableKeyPath<Subscription, T>) -> Binding<T> {
        Binding(get: { item[keyPath: path] }, set: { value in
            store.edit(item.id) { $0[keyPath: path] = value }
        })
    }

    private var schedule: some View {
        HStack {
            Toggle("自动更新", isOn: binding(\.automatic)).waylineSwitch()
            IntervalPicker(hours: binding(\.hours)).fixedSize().disabled(!item.automatic)
            if let date = item.nextUpdate {
                Text(String(localized: "下次更新", table: "Subscriptions") + " " + subscriptionTime(date))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func beginRename() {
        draft = item.name
        renaming = true
        focus = .name
    }

    private func saveName() {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        store.edit(item.id) { $0.name = name }
        if store.selected?.name == name { renaming = false }
    }

    private func editSubscription() {
        do {
            if let address = try store.address(for: item) {
                subscriptionDraft = SubscriptionEditDraft(item: item, address: address)
            }
        } catch { store.errorMessage = Subscription.Failure.credentials.message }
    }

    @ViewBuilder private func historyRows(limit: Int) -> some View {
        if item.history.isEmpty { WaylineEmptyState(title: String(localized: "暂无更新记录", table: "Subscriptions"), size: .compact) }
        ForEach(item.history.prefix(limit)) { event in
            HStack {
                Text(subscriptionTime(event.date)).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
                Text(item.isLocal ? String(localized: "文件导入", table: "Subscriptions") : event.automatic ? String(localized: "自动更新") : String(localized: "手动更新", table: "Subscriptions")).frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    switch event.result {
                    case .downloaded: WaylineStatusBadge(.init(String(localized: "成功"), .success), style: .inline, marker: .symbol)
                    case .failed(let reason): WaylineStatusBadge(.init(String(localized: "失败"), .error), style: .inline, marker: .symbol).help(reason.message)
                    case .timeout: WaylineStatusBadge(.init(String(localized: "超时"), .error), style: .inline, marker: .symbol)
                    case .unchanged: WaylineStatusBadge(.init(String(localized: "无变化"), .neutral), style: .inline, marker: .symbol)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(event.sizeKB.map { "\($0) KB" } ?? "—").waylineNumberColumn(72)
            }.lineLimit(1).minimumScaleFactor(0.82)
                .waylineListRow(separator: event.id != item.history.prefix(limit).last?.id, interactive: false)
        }
    }
}
