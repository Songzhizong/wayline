import UniformTypeIdentifiers
import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionsView: View {
    @Environment(\.wayline) private var theme
    let store: SubscriptionStore
    let compact: Bool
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

    var body: some View {
        let metrics = theme.metrics
        GeometryReader { geo in
            HStack(alignment: .top, spacing: 0) {
                if store.items.count > 1 && !compact {
                    WaylineScrollView {
                        VStack(alignment: .leading, spacing: metrics.cardGap) {
                            HStack {
                                Text("全部配置").font(theme.fonts.itemTitle)
                                WaylineCountBadge(store.items.count)
                            }.padding(.vertical, metrics.small).padding(.leading, 5)
                            ForEach(store.items) { item in
                                SubscriptionSummary(item: item, store: store)
                            }
                        }
                        .padding(.leading, metrics.large)
                        .padding(.trailing, metrics.cardGap / 2)
                        .padding(.vertical, metrics.large)
                    }
                    .frame(width: min(350, max(272, geo.size.width * 0.325)))
                }
                if store.loadFailed {
                    WaylineErrorState(String(localized: "无法读取配置", table: "Subscriptions"), detail: store.errorMessage ?? String(localized: "请检查本地配置目录的访问权限后重试。", table: "Subscriptions"), actions: {
                        Button("重新读取") { store.reload() }.buttonStyle(.waylineSecondary).controlSize(.regular)
                    })
                } else if let item = store.selected {
                    WaylineScrollView {
                        VStack(spacing: metrics.cardGap) {
                            SubscriptionDetail(item: item, store: store,
                                               compact: geo.size.width - (store.items.count > 1 && !compact
                                                   ? min(350, geo.size.width * 0.325) : 0) < 770) {
                                chooseFile(replacing: item.id)
                            }
                        }
                            .padding(.leading, store.items.count == 1 || compact ? metrics.large : metrics.cardGap / 2)
                            .padding(.trailing, metrics.large).padding(.vertical, metrics.large)
                    }
                    .id(item.id)
                } else {
                    SubscriptionWelcome(store: store, chooseFile: { chooseFile() }, create: { title = ""; creating = true })
                }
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
            WaylinePageHeader(title: Destination.subscriptions.localizedTitle) {
                if compact, store.items.count > 1, let item = store.selected, !store.loadFailed {
                    ConfigurationMenu(purpose: .browse, choices: store.items.map(\.id),
                                      selection: Binding(get: { item.id }, set: { store.select($0) })) { id in
                        store.items.first(where: { $0.id == id }).map { store.displayLabel(for: $0) } ?? String(localized: "配置不可用")
                    }.frame(maxWidth: 220)
                }
            }
            if store.items.count > 1 && store.items.contains(where: { !$0.isLocal }) {
                ToolbarItem {
                    Button("更新订阅", systemImage: "arrow.triangle.2.circlepath") {
                        for item in store.items where !item.isLocal { store.refresh(item.id) }
                    }
                        .buttonStyle(.waylineSecondary).controlSize(.regular).waylineLoading(!store.busy.isEmpty).keyboardShortcut("r")
                }
                .waylineIndependentToolbarItem()
            }
            if !store.loadFailed {
                ToolbarItem {
                    Menu {
                        Button(String(localized: "添加订阅…", table: "Subscriptions")) { adding = true }.keyboardShortcut("n")
                        Button(String(localized: "导入本地文件…", table: "Subscriptions")) { chooseFile() }.keyboardShortcut("o")
                        Button(String(localized: "新建本地配置…", table: "Subscriptions")) { title = ""; creating = true }.keyboardShortcut("n", modifiers: [.command, .shift])
                    } label: {
                        Label(String(localized: "添加配置", table: "Subscriptions"), systemImage: "plus")
                    }
                    .menuStyle(.button).buttonStyle(.waylinePrimary).controlSize(.regular).menuIndicator(.visible)
                    .disabled(store.importing)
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
        .sheet(isPresented: $adding) { AddSubscription(store: store) }
    }
}

struct IntervalPicker: View {
    @Binding var hours: Int

    var body: some View {
        WaylinePicker(title: String(localized: "更新间隔"), selection: $hours,
                      choices: [1, 3, 6, 12, 24, 48].map { ($0, "每 \($0) 小时") },
                      style: .compact, placeholder: String(localized: "每 \(hours) 小时"))
    }
}
