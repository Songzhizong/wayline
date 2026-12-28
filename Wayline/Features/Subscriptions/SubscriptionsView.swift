import UniformTypeIdentifiers
import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionsView: View {
    @Environment(\.wayline) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.membershipViewport) private var viewport
    @Environment(OverviewModel.self) private var model
    @Environment(\.waylineNotify) private var notify
    @ViewState private var resourceJump: OverviewModel.SubscriptionJump?
    @ViewState private var content = SubscriptionContent()
    @ViewState private var section = SubscriptionSection.overview
    @ViewState private var kind = ResourceKind.nodes
    @ViewState private var dialog: SubscriptionDialog?
    @ViewState private var draft = ""
    @ViewState private var nodeFilter: SubscriptionNodeFilter?
    @ViewState private var sorted = false
    @ViewState private var focusedEvent: UUID?
    @ViewState private var failureFocus = 0
    @ViewState private var impactIndex: SubscriptionImpactIndex?

    private struct ImpactKey: Equatable {
        let generation, library, rules: UUID
        let state: SessionState
        let favorites: Set<String>
        let paused, busy: Bool
    }

    private var impactKey: ImpactKey {
        ImpactKey(generation: model.generation, library: model.personal.value.revision,
                  rules: model.personal.value.ruleSet.revision, state: model.settings.state,
                  favorites: model.nodes.favorites, paused: model.personal.paused, busy: model.personal.busy)
    }

    let store: SubscriptionStore
    @ViewState private var adding = false
    @ViewState private var importAfterAdding = false
    @ViewState private var importRequest: SubscriptionImportRequest?

    @ViewState private var choosing = false
    @ViewState private var replacing: UUID?
    @ViewState private var targeted = false

    private func chooseFile(replacing id: UUID? = nil) {
        replacing = id
        choosing = true
    }

    @ViewBuilder private var addActions: some View {
        Button(String(localized: "添加订阅…", table: "Subscriptions")) { adding = true }.keyboardShortcut("n")
        Button(String(localized: "导入本地文件…", table: "Subscriptions")) { chooseFile() }.keyboardShortcut("o")
    }

    var body: some View {
        let metrics = theme.metrics
        let subscriptions = store.items.filter { !$0.isLocal }
        VStack(alignment: .leading, spacing: 0) {
            if store.loadFailed {
                WaylineErrorState(String(localized: "无法读取配置", table: "Subscriptions"), detail: store.errorMessage ?? String(localized: "请检查本地配置目录的访问权限后重试。", table: "Subscriptions"), actions: {
                    Button("重新读取") { store.reload() }.buttonStyle(.waylineSecondary).controlSize(.regular)
                })
            } else if let item = store.selected ?? store.items.first {
                workspace(item)
                    .task(id: [item.id, item.cacheID], priority: .utility) {
                        guard item.cacheID != nil else { content.clear(); return }
                        _ = try? await content.load(item, in: store)
                    }
                    .onDisappear { content.clear() }
            } else {
                SubscriptionWelcome(add: { adding = true }, chooseFile: { chooseFile() }).disabled(store.importing)
            }
        }
        .background {
            if !store.items.isEmpty, !store.loadFailed, !store.importing {
                addActions.opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
            if subscriptions.count == 1, !store.loadFailed {
                refreshButton(subscriptions).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard !store.loadFailed, !store.importing, !urls.isEmpty,
                  urls.allSatisfy(\.isFileURL) else { return false }
            importRequest = SubscriptionImportRequest(urls: urls)
            return true
        } isTargeted: { targeted = $0 }
        .overlay {
            if targeted && !store.loadFailed && !store.importing {
                RoundedRectangle(cornerRadius: metrics.cardRadius)
                    .fill(theme.materials.accentWash)
                    .strokeBorder(theme.colors.accent, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                    .padding(metrics.medium)
                    .overlay {
                        Label(String(localized: "松开以导入 YAML 副本", table: "Subscriptions"), systemImage: "tray.and.arrow.down")
                            .font(theme.fonts.section).padding().background(.regularMaterial, in: Capsule())
                    }
                    .allowsHitTesting(false)
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.yaml],
                      allowsMultipleSelection: replacing == nil) { result in
            let target = replacing
            switch result {
            case .success(let urls):
                if let target {
                    if let item = store.items.first(where: { $0.id == target }), let file = urls.first {
                        dialog = .init(item: item, action: .replacement(.file(file)))
                    }
                } else { importRequest = SubscriptionImportRequest(urls: urls) }
            case .failure: store.errorMessage = Subscription.Failure.fileRead.message
            }
        }
        .onChange(of: model.subscriptionJump, initial: true) { _, jump in
            guard let jump else { return }
            model.subscriptionJump = nil
            store.select(jump.id)
            nodeFilter = nil
            resourceJump = jump.token == nil ? nil : jump
            if let token = jump.token {
                kind = token.hasPrefix("group:") ? .groups : .nodes
                section = .contents
            } else {
                section = .overview
            }
        }
        .onChange(of: store.selected?.cacheID) { nodeFilter = nil }
        .onChange(of: store.selectedID) { nodeFilter = nil; focusedEvent = nil }
        .onChange(of: section) { if section != .history { focusedEvent = nil } }
        .task(id: impactKey) {
            let current = await model.subscriptionImpactContext.current()
            if !Task.isCancelled { impactIndex = current }
        }
        .onChange(of: kind) { if kind != .nodes { nodeFilter = nil } }
        .font(theme.fonts.body)
        .foregroundStyle(theme.colors.ink)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !adding, dialog == nil, !store.loadFailed {
                VStack(spacing: metrics.small) {
                    if let message = store.errorMessage {
                        WaylineNotice(message, kind: .error).dismissible { store.errorMessage = nil }
                            .padding(.top, metrics.small)
                    }
                    if let batch = store.updateBatch, !batch.succeeded {
                        SubscriptionBatchNotice(store: store, batch: batch) { id in
                            store.select(id)
                            section = .overview
                            failureFocus += 1
                        }.padding(.top, metrics.small)
                    }
                }.padding(.horizontal, metrics.large)
            }
        }
        .toolbar {
            WaylinePageHeader(page: .subscriptions, compact: !toolbarSections) {
                if toolbarSections { sections.frame(width: sectionWidth) }
            }
            if !store.loadFailed && !store.items.isEmpty {
                if subscriptions.count > 1 {
                    ToolbarItem {
                        refreshButton(subscriptions).padding(.trailing, metrics.toolbarActionSpacing)
                    }
                    .waylineIndependentToolbarItem()
                }
                ToolbarItem {
                    Menu { addActions } label: {
                        Label(String(localized: "添加订阅", table: "Subscriptions"), systemImage: "plus")
                    }
                    .menuStyle(.button).buttonStyle(.waylinePrimary).controlSize(.regular).menuIndicator(.visible)
                    .disabled(store.importing)
                    .padding(.trailing, 4)
                }
                .waylineIndependentToolbarItem()
            }
        }
        .overlay(alignment: .bottom) {
            if store.importing {
                WaylineLoadingState(String(localized: "正在导入…", table: "Subscriptions"), style: .local).padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: metrics.cardRadius))
                    .padding()
            }
        }
        .sheet(item: $importRequest) { request in
            SubscriptionImportDialog(store: store, urls: request.urls)
        }
        .sheet(item: $dialog) { presented in
            if let item = store.items.first(where: { $0.id == presented.item.id }) {
                switch presented.action {
                case .legacy:
                    SubscriptionDetail(item: item, store: store, initial: .overview) { dialog = nil }
                case .raw:
                    SubscriptionOriginal(item: item, store: store, kind: $kind,
                                         content: item.id == store.selectedID ? content : nil, yaml: true)
                        .frame(width: 800, height: 570)
                        .dialogSurface()
                case .replacement(let action):
                    SubscriptionReplacementDialog(store: store, source: presented.item, action: action)
                case .settings(let address):
                    SubscriptionReminderDialog(store: store, item: presented.item, previous: address)
                case .delete: SubscriptionDeletionDialog(item: item, store: store) { dialog = nil }
                case .rename: rename(item)
                }
            }
        }
        .sheet(isPresented: $adding, onDismiss: {
            if importAfterAdding {
                importAfterAdding = false
                chooseFile()
            }
        }) {
            SubscriptionForm(store: store) { importAfterAdding = true; adding = false }
        }
    }

    private func refreshButton(_ subscriptions: [Subscription]) -> some View {
        let title = String(localized: "全部更新", table: "Subscriptions")
        let updating = subscriptions.contains { store.busy.contains($0.id) }
        return Button {
            store.refreshAll()
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 18, weight: .medium))
                    .symbolEffect(.rotate, options: .repeating, isActive: updating && !reduceMotion)
            }
        }
        .buttonStyle(.waylineSecondary).controlSize(.regular)
        .keyboardShortcut("r")
        .disabled(updating || subscriptions.contains { $0.id == store.editing })
        .help(title + " ⌘R")
        .accessibilityValue("处理中", isEnabled: updating)
    }

    private var sectionWidth: CGFloat { locale.language.languageCode == "zh" ? 252 : 330 }

    private var toolbarSections: Bool {
        viewport.width >= sectionWidth + 490 && !store.items.isEmpty && !store.loadFailed
    }

    private var sections: some View {
        WaylineSegments(title: Destination.subscriptions.localizedTitle,
                        values: SubscriptionSection.allCases, selection: $section, label: { $0.title }) {
            Text($0.title)
        }
    }

    private func workspace(_ item: Subscription) -> some View {
        GeometryReader { frame in
            let split = store.items.count > 1 && frame.size.width >= 860
            HStack(spacing: 0) {
                if split {
                    sidebar.frame(width: 231)
                    Divider()
                }
                VStack(spacing: 12) {
                    heading(item, split: split)
                    if !toolbarSections { sections.controlSize(.large) }
                    switch section {
                    case .overview:
                        SubscriptionOverview(item: item, store: store, catalog: catalog(item), impactIndex: impactIndex) { event in
                            focusedEvent = event
                            section = .history
                        } open: { target in
                            nodeFilter = nil
                            kind = target
                            section = .contents
                        } inspect: { filter in
                            kind = .nodes
                            nodeFilter = filter
                            section = .contents
                        } manage: { dialog = .init(item: item, action: .legacy) }
                        .id(failureFocus)
                    case .contents:
                        SubscriptionOriginal(item: item, store: store, kind: $kind, nodeFilter: $nodeFilter,
                                             impacts: impactIndex, content: content, resourceJump: $resourceJump) {
                            dialog = .init(item: item, action: .raw)
                        }
                    case .history:
                        SubscriptionHistory(source: item, index: impactIndex, focus: focusedEvent, restore: {
                            dialog = .init(item: item, action: .replacement(.restore))
                        }).id(item.id)
                    }
                }
                .padding([.horizontal, .top], 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
    }

    private var items: [Subscription] {
        sorted ? store.items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } : store.items
    }

    private func catalog(_ item: Subscription) -> ConfigurationCatalog? {
        model.configurations.first {
            $0.id == item.id && $0.version == item.cacheID && $0.revision == store.revisions[item.id, default: 0]
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("我的订阅", tableName: "Subscriptions").font(theme.fonts.section)
                Text(store.items.count.formatted()).foregroundStyle(theme.colors.muted).font(theme.fonts.button)
                Spacer()
                Button(String(localized: "按名称排序", table: "Subscriptions"), systemImage: "arrow.up.arrow.down") {
                    sorted.toggle()
                }.buttonStyle(.waylineIcon).controlSize(.small)
                    .help(String(localized: "按名称排序", table: "Subscriptions"))
                    .foregroundStyle(sorted ? theme.colors.accent : theme.colors.muted)
            }.padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 6)
            ScrollViewReader { proxy in
                WaylineScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(items) { entry in
                            SubscriptionRow(item: entry, store: store, catalog: catalog(entry))
                                .contextMenu { menu(entry) }.id(entry.id)
                        }
                    }.padding(.horizontal, 6).padding(.bottom, 12)
                }
                .onChange(of: store.selectedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }

    private func heading(_ item: Subscription, split: Bool) -> some View {
        let title = store.displayLabel(for: item)
        let busy = store.busy.contains(item.id)
        return HStack(spacing: 8) {
            if !split && store.items.count > 1 {
                Menu {
                    ForEach(items) { entry in
                        Button { store.select(entry.id) } label: {
                            if entry.id == item.id { Label(store.displayLabel(for: entry), systemImage: "checkmark") }
                            else { Text(store.displayLabel(for: entry)) }
                        }
                    }
                } label: {
                    Text(title).font(theme.fonts.contentTitle).lineLimit(1).truncationMode(.middle)
                }.menuStyle(.button).buttonStyle(.waylineSecondary).menuIndicator(.visible).help(title)
            } else {
                Text(title).font(theme.fonts.contentTitle).lineLimit(1).truncationMode(.middle).help(title)
            }
            if item.isLocal { WaylineTag(String(localized: "本地")) }
            if !split && model.profile == item.id.uuidString { SubscriptionUseBadge() }
            Spacer(minLength: 0)
            if !split && model.profile != item.id.uuidString {
                use(item).buttonStyle(.waylinePrimary).fixedSize()
            }
            if !item.isLocal {
                let settings = String(localized: "订阅设置", table: "Subscriptions")
                Button(settings, systemImage: "gearshape") { openSettings(item) }
                    .buttonStyle(!split && viewport.width < 780 ? .waylineIcon : .waylineSecondary)
                    .help(settings).fixedSize()
            }
            if item.isLocal {
                Button(String(localized: "替换文件", table: "Subscriptions"), systemImage: "doc") {
                    chooseFile(replacing: item.id)
                }.buttonStyle(.waylineSecondary).disabled(store.importing).fixedSize()
            } else if !item.failed || section != .overview {
                Button(item.failed ? String(localized: "重试") : String(localized: "立即更新", table: "Subscriptions"),
                       systemImage: "arrow.clockwise") { store.refresh(item.id) }
                    .buttonStyle(.waylineSecondary).waylineLoading(busy).fixedSize()
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            WaylineRowActions(name: title) { menu(item) }
        }.controlSize(.regular)
    }

    private func openSettings(_ item: Subscription) {
        do {
            guard let address = try store.address(for: item) else { throw Subscription.Failure.credentials }
            dialog = .init(item: item, action: .settings(address))
        } catch { store.errorMessage = sourceMessage(error) }
    }

    private func use(_ item: Subscription) -> some View {
        Button(String(localized: "使用此订阅", table: "Subscriptions")) { model.profile = item.id.uuidString }
            .disabled(!model.canUseSubscription(item, store: store))
    }

    @ViewBuilder private func menu(_ item: Subscription) -> some View {
        if model.profile == item.id.uuidString {
            Button("取消使用并直连") { model.profile = "" }
        } else { use(item) }
        Divider()
        Button(String(localized: "重命名"), systemImage: "pencil") {
            draft = item.name
            dialog = .init(item: item, action: .rename)
        }.disabled(store.busy.contains(item.id))
        if item.isLocal {
            Button(String(localized: "替换文件", table: "Subscriptions"), systemImage: "doc") {
                chooseFile(replacing: item.id)
            }.disabled(store.importing)
        } else {
            Button(String(localized: "复制链接", table: "Subscriptions"), systemImage: "doc.on.doc") {
                notify.copy(try? store.address(for: item)?.absoluteString)
            }
            Button(String(localized: "订阅设置", table: "Subscriptions"), systemImage: "gearshape") {
                openSettings(item)
            }
            Button(String(localized: "自动更新与提醒", table: "Subscriptions"), systemImage: "bell") {
                dialog = .init(item: item, action: .settings(nil))
            }
            Button(String(localized: "立即更新", table: "Subscriptions"), systemImage: "arrow.clockwise") {
                store.refresh(item.id)
            }.disabled(store.busy.contains(item.id))
        }
        Divider()
        Button(String(localized: "查看原始配置", table: "Subscriptions"), systemImage: "chevron.left.forwardslash.chevron.right") {
            dialog = .init(item: item, action: .raw)
        }.disabled(item.cacheID == nil)
        if item.hasLegacyData(catalog(item)) {
            Button(item.legacyTitle, systemImage: "slider.horizontal.3") { dialog = .init(item: item, action: .legacy) }
        }
        Divider()
        Button(String(localized: "删除订阅…", table: "Subscriptions"), systemImage: "trash", role: .destructive) {
            dialog = .init(item: item, action: .delete)
        }.disabled(item.isLocal && store.busy.contains(item.id))
    }

    private func rename(_ item: Subscription) -> some View {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return FrostDialog(size: .small, title: String(localized: "重命名"), subtitle: "", symbol: "pencil",
                           error: store.errorMessage, enabled: !value.isEmpty, cancel: { dialog = nil },
                           primary: String(localized: "保存"), submit: {
            if item.isLocal {
                store.edit(item.id) { $0.name = value }
            } else {
                guard let address = try? store.address(for: item) else {
                    store.errorMessage = Subscription.Failure.credentials.message
                    return
                }
                var settings = SubscriptionSettings(item, previous: address)
                settings.name = value
                do { try store.updateSettings(item, settings: settings) }
                catch { store.errorMessage = sourceMessage(error); return }
            }
            if store.items.first(where: { $0.id == item.id })?.name == value { dialog = nil }
        }) {
            DialogSection { DialogField(title: String(localized: "来源名称", table: "Subscriptions"), text: $draft, autofocus: true) }
        }
    }
}

private struct SubscriptionDialog: Identifiable {
    enum Action { case legacy, raw, settings(URL?), replacement(SubscriptionReplacement), rename, delete }
    let item: Subscription
    let action: Action
    var id: UUID { item.id }
}

private enum SubscriptionSection: CaseIterable {
    case overview, contents, history
    var title: String {
        switch self {
        case .overview: String(localized: "概览")
        case .contents: String(localized: "订阅内容", table: "Subscriptions")
        case .history: String(localized: "更新记录")
        }
    }
}

struct IntervalPicker: View {
    @Binding var hours: Int

    var body: some View {
        WaylinePicker(title: String(localized: "更新间隔"), selection: $hours,
                      choices: [1, 3, 6, 12, 24, 48].map { ($0, String(localized: "每 \($0) 小时")) },
                      style: .compact, placeholder: String(localized: "每 \(hours) 小时"))
    }
}
