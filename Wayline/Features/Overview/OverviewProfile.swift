import SwiftUI
import UniformTypeIdentifiers
import WaylineApplication
import WaylineDomain

struct OverviewProfile: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let store: SubscriptionStore
    let openGuide: () -> Void
    let open: () -> Void
    @ViewState private var adding = false
    @ViewState private var importAfterAdding = false
    @ViewState private var importRequest: SubscriptionImportRequest?
    @ViewState private var importing = false
    @ViewState private var showingAll = false
    @ViewState private var detail: UUID?

    // Keep short lists stable when switching. In a longer list, keep the active
    // profile visible and fill the other slots with recently used sources.
    var visible: [Subscription] {
        guard store.items.count > 3 else { return store.items }
        var items = store.items
        var priority = model.recentProfiles
        if let current = UUID(uuidString: model.profile) { priority.insert(current, at: 0) }
        for id in priority.reversed() {
            if let index = items.firstIndex(where: { $0.id == id }) {
                let item = items.remove(at: index)
                items.insert(item, at: 0)
            }
        }
        return Array(items.prefix(3))
    }

    private var refreshTarget: Subscription? {
        store.items.count == 1 ? store.items.first : store.items.first { $0.id.uuidString == model.profile }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            WaylineCardHeader(String(localized: "订阅与配置", table: "Overview"), size: .compact) {
                if let item = refreshTarget, !item.isLocal, !store.loadFailed {
                    refresh(item)
                }
                if store.items.count > 1 && !store.loadFailed {
                    Button(String(localized: "查看全部 ›", table: "Overview")) { showingAll = true }
                        .buttonStyle(.waylineGhost)
                        .popover(isPresented: $showingAll) { allProfiles }
                } else {
                    Button(String(localized: "订阅 ›", table: "Overview"), action: open)
                        .buttonStyle(.waylineGhost)
                }
            }
            if store.loadFailed {
                WaylineErrorState(String(localized: "无法读取配置", table: "Subscriptions"),
                                  detail: store.errorMessage ?? "", size: .compact) {
                    Button("重新读取") { store.reload() }
                }
            } else if store.items.isEmpty {
                empty
            } else if store.items.count == 1, let item = store.items.first {
                summary(item)
            } else {
                let items = visible
                ForEach(items) { item in
                    row(item, expanded: items.count == 2)
                }
            }
        }.lineLimit(1)
        .sheet(item: $importRequest) { request in
            SubscriptionImportDialog(store: store, urls: request.urls)
        }
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: "square.3.layers.3d").font(theme.fonts.featureSymbol).foregroundStyle(theme.colors.accent)
            Text(store.errorMessage ?? String(localized: "暂无配置", table: "Overview"))
                .lineLimit(2).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            HStack {
                Button(String(localized: "添加订阅…", table: "Subscriptions")) { adding = true }
                    .buttonStyle(.waylinePrimary)
                Button(String(localized: "导入本地文件…", table: "Subscriptions")) { importing = true }
                    .buttonStyle(.waylineSecondary).waylineLoading(store.importing)
            }.controlSize(.small)
            Button(String(localized: "打开使用引导 ›", table: "Settings"), action: openGuide)
                .buttonStyle(.waylineGhost).controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $adding, onDismiss: {
            if importAfterAdding {
                importAfterAdding = false
                importing = true
            }
        }) {
            SubscriptionForm(store: store) { importAfterAdding = true; adding = false }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.yaml], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): importRequest = SubscriptionImportRequest(urls: urls)
            case .failure: store.errorMessage = Subscription.Failure.fileRead.message
            }
        }
    }

    private var allProfiles: some View {
        VStack(spacing: 8) {
            WaylineCardHeader(String(localized: "订阅与配置", table: "Overview"), size: .compact) {
                Button(String(localized: "订阅 ›", table: "Overview")) {
                    showingAll = false
                    open()
                }.buttonStyle(.waylineGhost)
            }
            WaylineScrollView(parentInset: theme.metrics.large) {
                LazyVStack(spacing: 4) {
                    ForEach(store.items) { item in
                        row(item, expanded: true, inList: true).frame(height: 76)
                    }
                }
            }.frame(height: min(CGFloat(store.items.count) * 80, 400))
        }
        .padding(theme.metrics.large).frame(width: 440)
        .onExitCommand { showingAll = false }
    }

    private func refresh(_ item: Subscription) -> some View {
        Button("更新订阅", systemImage: "arrow.clockwise") { store.refresh(item.id) }
            .buttonStyle(.waylineIcon).controlSize(.small).waylineLoading(store.busy.contains(item.id))
            .help(String(localized: "更新订阅") + " · " + store.displayLabel(for: item))
    }

    private func row(_ item: Subscription, expanded: Bool, inList: Bool = false) -> some View {
        let name = store.displayLabel(for: item)
        let active = item.id.uuidString == model.profile
        let size: CGFloat = inList ? 54 : (expanded ? 44 : 34)
        return HStack(spacing: 8) {
            Button {
                if inList {
                    store.select(item.id)
                    showingAll = false
                    open()
                } else {
                    detail = item.id
                }
            } label: {
                HStack(spacing: 10) {
                    if let usage = quota(item) {
                        SubscriptionUsageRing(usage: usage, diameter: size)
                    } else {
                        ProfileArtwork(local: item.isLocal, size: size)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(verbatim: name).font(theme.fonts.label).foregroundStyle(theme.colors.ink).truncationMode(.middle)
                            if item.failed { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.colors.warning) }
                        }
                        if let remaining = quota(item)?.remaining {
                            Text("剩余 \(number(remaining)) GiB", tableName: "Overview")
                        } else {
                            resources(item)
                        }
                        if expanded { expiry(item) }
                    }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
                .frame(maxWidth: .infinity, minHeight: size + 6, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(name)
            .popover(isPresented: Binding(get: { !inList && detail == item.id }, set: { if !$0 { detail = nil } })) {
                summary(item, inPopover: true).frame(width: 330, height: 194).padding(theme.metrics.large)
            }
            if inList && !item.isLocal { refresh(item) }
            selection(item)
        }
        .padding(.horizontal, 8)
        .frame(maxHeight: .infinity)
        .background(active ? theme.colors.accent.opacity(0.075) : .clear, in: RoundedRectangle(cornerRadius: 10))
    }

    private func summary(_ item: Subscription, inPopover: Bool = false) -> some View {
        let name = store.displayLabel(for: item)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: item.isLocal ? "doc.text" : "doc.badge.clock").foregroundStyle(theme.colors.accent)
                Button {
                    detail = nil
                    store.select(item.id)
                    open()
                } label: {
                    Text(verbatim: name).font(theme.fonts.label).foregroundStyle(theme.colors.ink).truncationMode(.middle).help(name)
                }.buttonStyle(.plain)
                Spacer(minLength: 0)
                if inPopover && !item.isLocal { refresh(item) }
                selection(item)
            }
            HStack(spacing: theme.metrics.large) {
                if let usage = quota(item), let remaining = usage.remaining {
                    SubscriptionUsageRing(usage: usage, diameter: inPopover ? 94 : 76)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("剩余流量", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                        Text(verbatim: "\(number(remaining)) GiB").font(theme.fonts.largeMetric)
                        Text(usage.amountDescription).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    }.minimumScaleFactor(0.72)
                } else {
                    ProfileArtwork(local: item.isLocal, size: 56)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.isLocal ? String(localized: "本地配置") : String(localized: "未提供流量额度", table: "Subscriptions"))
                            .font(theme.fonts.section)
                        resources(item).foregroundStyle(theme.colors.muted).lineLimit(2)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if !item.isLocal || !item.history.isEmpty || store.busy.contains(item.id) {
                Divider()
                HStack(spacing: 4) {
                    let busy = store.busy.contains(item.id)
                    if let status = item.updateStatus(busy: busy), busy || item.failed || item.history.isEmpty {
                        WaylineStatusBadge(status, style: .text, size: .compact)
                    } else if let last = item.history.first {
                        Text(subscriptionTime(last.date) + item.updateTimeSuffix)
                    }
                    Spacer(minLength: 0)
                    expiry(item)
                }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted).minimumScaleFactor(0.8)
            }
        }.font(theme.fonts.compactBody).lineLimit(1)
    }

    @ViewBuilder private func selection(_ item: Subscription) -> some View {
        if model.profile == item.id.uuidString {
            WaylineStatusBadge(.init(String(localized: "使用中"), .success), style: .inline, marker: .symbol, size: .compact)
                .fixedSize()
        } else {
            let enabled = model.choices.contains(item.id.uuidString) && !store.busy.contains(item.id)
            Button(model.profile.isEmpty ? String(localized: "启用") : String(localized: "切换", table: "Overview")) {
                showingAll = false
                detail = nil
                model.profile = item.id.uuidString
            }
            .buttonStyle(.waylineGhost).controlSize(.small)
            .fixedSize().disabled(!enabled)
            .accessibilityLabel(String(localized: "切换当前配置 · \(store.displayLabel(for: item))"))
        }
    }

    private func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }

    private func quota(_ item: Subscription) -> Subscription.Usage? {
        guard !item.isLocal, let usage = item.usage, usage.remaining != nil else { return nil }
        return usage
    }

    @ViewBuilder private func resources(_ item: Subscription) -> some View {
        if let summary = model.configurations.first(where: {
            $0.id == item.id && $0.version == item.cacheID && $0.revision == store.revisions[item.id, default: 0]
        })?.summary {
            Text("\(summary.nodes) 节点 · \(summary.groups) 组 · \(summary.rules) 规则", tableName: "Overview")
        } else {
            Text(item.isLocal ? String(localized: "本地配置") : String(localized: "未提供流量额度", table: "Subscriptions"))
        }
    }

    @ViewBuilder private func expiry(_ item: Subscription) -> some View {
        if let date = item.expiresAt?.formatted(date: .numeric, time: .omitted) ?? item.expiry {
            Text("\(date)到期", tableName: "Subscriptions")
                .foregroundStyle(item.expiresAt.map { $0 < Date() } == true ? theme.colors.warning : theme.colors.muted)
        }
    }
}
