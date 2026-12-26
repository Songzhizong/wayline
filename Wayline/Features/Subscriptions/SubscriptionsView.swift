import UniformTypeIdentifiers
import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionsView: View {
    @Environment(\.wayline) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private struct DestinationPage {
        let id: UUID
        let tab: SourceTab
    }
    @ViewState private var page: DestinationPage?
    @ViewState private var position = ScrollPosition()
    private var source: Subscription? {
        guard let page, !store.loadFailed else { return nil }
        return store.items.first { $0.id == page.id }
    }
    let store: SubscriptionStore
    @ViewState private var adding = false

    @ViewState private var choosing = false
    @ViewState private var replacing: UUID?
    @ViewState private var targeted = false

    @ViewState private var creating = false
    @ViewState private var title = ""

    private func chooseFile(replacing id: UUID? = nil) {
        replacing = id
        choosing = true
    }

    @ViewBuilder private var addActions: some View {
        Button(String(localized: "添加订阅…", table: "Subscriptions")) { adding = true }.keyboardShortcut("n")
        Button(String(localized: "导入本地文件…", table: "Subscriptions")) { chooseFile() }.keyboardShortcut("o")
        Button(String(localized: "新建本地配置…", table: "Subscriptions")) { title = ""; creating = true }
            .keyboardShortcut("n", modifiers: [.command, .shift])
    }

    var body: some View {
        let metrics = theme.metrics
        let subscriptions = store.items.filter { !$0.isLocal }
        VStack(alignment: .leading, spacing: 0) {
            if store.loadFailed {
                WaylineErrorState(String(localized: "无法读取配置", table: "Subscriptions"), detail: store.errorMessage ?? String(localized: "请检查本地配置目录的访问权限后重试。", table: "Subscriptions"), actions: {
                    Button("重新读取") { store.reload() }.buttonStyle(.waylineSecondary).controlSize(.regular)
                })
            } else if !store.items.isEmpty {
                ZStack {
                    // Preserve the native scroll position while browsing a source.
                    library
                        .opacity(source == nil ? 1 : 0)
                        .disabled(source != nil)
                        .accessibilityHidden(source != nil)
                    if let page, let item = source {
                        SubscriptionDetail(item: item, store: store, initial: page.tab) {
                            self.page = nil
                        }.id(item.id)
                    }
                }
            } else {
                SubscriptionWelcome(store: store, chooseFile: { chooseFile() }, create: { title = ""; creating = true })
            }
        }
        .onChange(of: store.selectedID) { _, id in
            if page?.id != id { page = nil }
            if page == nil, let id { position.scrollTo(id: id) }
        }
        .onChange(of: store.loadFailed) { _, failed in if failed { page = nil } }
        .background {
            // Toolbar menus create their items lazily. Register shortcuts before the first click.
            if source == nil, !store.loadFailed, !store.importing {
                addActions.opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
            // Keep ⌘R available when local profiles share the grid with a single subscription.
            if source == nil, !store.loadFailed, store.items.count > 1, subscriptions.count == 1 {
                refreshButton(subscriptions).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard !store.loadFailed, !store.importing, !urls.isEmpty,
                  urls.allSatisfy(\.isFileURL) else { return false }
            Task { await store.importFiles(urls) }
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
            case .success(let urls): Task { await store.importFiles(urls, replacing: target) }
            case .failure: store.errorMessage = Subscription.Failure.fileRead.message
            }
        }
        .font(theme.fonts.body)
        .foregroundStyle(theme.colors.ink)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !adding, !creating, !store.loadFailed, let message = store.errorMessage {
                WaylineNotice(message, kind: .error).dismissible { store.errorMessage = nil }
                    .padding(.horizontal, metrics.large).padding(.top, metrics.small)
            }
        }
        .toolbar {
            if source == nil {
                WaylinePageHeader(title: Destination.subscriptions.localizedTitle) {}
                if !store.loadFailed {
                    if subscriptions.count > 1 {
                        ToolbarItem {
                            refreshButton(subscriptions).padding(.trailing, metrics.large)
                        }
                        .waylineIndependentToolbarItem()
                    }
                    ToolbarItem {
                        Menu { addActions } label: {
                            Label(String(localized: "添加配置", table: "Subscriptions"), systemImage: "plus")
                        }
                        .menuStyle(.button).buttonStyle(.waylinePrimary).controlSize(.regular).menuIndicator(.visible)
                        .disabled(store.importing)
                        .padding(.trailing, 4)
                    }
                    .waylineIndependentToolbarItem()
                }
            }
        }
        .overlay(alignment: .bottom) {
            if store.importing {
                WaylineLoadingState(String(localized: "正在导入…", table: "Subscriptions"), style: .local).padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: metrics.cardRadius))
                    .padding()
            }
        }
        .sheet(isPresented: $creating) {
            let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
            FrostDialog(size: .small, title: String(localized: "新建本地配置", table: "Subscriptions"), subtitle: String(localized: "profiles.create.description", defaultValue: "After creating the profile, you can add nodes, proxy groups, and routing rules.", table: "Subscriptions"), symbol: "doc.badge.plus",
                        enabled: !value.isEmpty && safeSourceName(value) && !value.contains("/"),
                        cancel: { creating = false }, primary: String(localized: "创建"), submit: {
                creating = false
                Task { await store.createLocal(name: value) }
            }) {
                DialogSection { DialogField(title: String(localized: "配置名称", table: "Subscriptions"), text: $title, autofocus: true) }
            }
        }
        .sheet(isPresented: $adding) { SubscriptionForm(store: store) }
    }

    private func refreshButton(_ subscriptions: [Subscription]) -> some View {
        let title = String(localized: "更新全部订阅", table: "Subscriptions")
        let updating = subscriptions.contains { store.busy.contains($0.id) }
        return Button {
            for item in subscriptions { store.refresh(item.id) }
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 18, weight: .medium))
                    .symbolEffect(.rotate, options: .repeating, isActive: updating && !reduceMotion)
            }
        }
        .buttonStyle(.waylineIcon).controlSize(.regular)
        .keyboardShortcut("r")
        .disabled(updating)
        .help(title + " ⌘R")
        .accessibilityValue("处理中", isEnabled: updating)
    }

    private func card(_ item: Subscription, width: CGFloat, fullWidth: Bool) -> some View {
        SubscriptionCard(item: item, store: store, width: width, fullWidth: fullWidth,
                         reimport: { chooseFile(replacing: item.id) }) { tab in
            store.select(item.id)
            page = DestinationPage(id: item.id, tab: tab)
        }.id(item.id)
    }

    private var library: some View {
        GeometryReader { viewport in
            let metrics = theme.metrics
            let items = store.items
            let width = viewport.size.width - 2 * metrics.large
            let columns = max(1, min(items.count, width >= 950 ? 3 : width >= 650 ? 2 : 1))
            let cardWidth = (width - CGFloat(columns - 1) * metrics.cardGap) / CGFloat(columns)
            let standalone = items.count == 1 || items.count % columns == 1 ? items.last : nil
            let gridItems = items.dropLast(standalone == nil ? 0 : 1)
            WaylineScrollView {
                VStack(spacing: metrics.large) {
                    VStack(spacing: metrics.cardGap) {
                        if !gridItems.isEmpty {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: metrics.cardGap), count: columns),
                                      spacing: metrics.cardGap) {
                                ForEach(gridItems) { item in
                                    card(item, width: cardWidth, fullWidth: false)
                                }
                            }
                        }
                        if let standalone {
                            card(standalone, width: width, fullWidth: true)
                        }
                    }
                    SubscriptionHistory(store: store)
                }.padding(metrics.large)
            }
            .scrollPosition($position)
            .onAppear {
                if let id = store.selectedID, id != store.items.first?.id { position.scrollTo(id: id) }
            }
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
