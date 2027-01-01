import SwiftUI
import WaylineApplication
import WaylineDomain

extension Subscription {
    func hasLegacyData(_ catalog: ConfigurationCatalog?) -> Bool {
        if catalog?.summary.hasLegacyResources == true || createdLocally == true { return true }
        if isLocal && createdLocally == false { return false }
        if let catalog, !catalog.savedLinks.groups.isEmpty {
            let names = Set(catalog.definitions.map { $0.key(.groups) })
            if !Set(catalog.savedLinks.groups.keys).isSubset(of: names) { return true }
        }
        guard isLocal else { return false }
        guard let links = catalog?.savedLinks else { return editedSizeKB != nil }
        return editedSizeKB != nil || !links.defaults.owners.isEmpty || !links.ruleTargets.isEmpty ||
            !links.ruleSets.isEmpty || !links.groups.isEmpty
    }

    var legacyTitle: String {
        isLocal ? String(localized: "旧版本地配置管理", table: "Subscriptions")
            : String(localized: "旧版配置管理", table: "Subscriptions")
    }

    func validity(short: Bool = false) -> String {
        guard let expiresAt else { return expiry ?? String(localized: "未提供") }
        guard let days = daysLeft(at: .now) else { return String(localized: "未提供") }
        if expiresAt < .now { return String(localized: "已到期", table: "Subscriptions") }
        if days == 0 { return String(localized: "今天到期", table: "Subscriptions") }
        if short { return String(localized: "\(days) 天", table: "Subscriptions") }
        return String(localized: "\(days) 天后到期", table: "Subscriptions")
    }

    var imported: Date? { history.first { $0.result.problem == nil }?.date }
}

struct SubscriptionBar: View {
    @Environment(\.wayline) private var theme
    let fraction: Double

    var body: some View {
        Capsule().fill(theme.colors.muted.opacity(0.18))
            .overlay(alignment: .leading) {
                GeometryReader { bounds in
                    Capsule().fill(theme.colors.accent)
                        .frame(width: bounds.size.width * min(1, max(0, fraction)))
                }
            }.frame(height: 6)
    }
}

extension OverviewModel {
    func canUseSubscription(_ item: Subscription, store: SubscriptionStore) -> Bool {
        choices.contains(item.id.uuidString) && !store.busy.contains(item.id)
    }
}

struct SubscriptionRow: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var model
    let item: Subscription
    let store: SubscriptionStore
    let catalog: ConfigurationCatalog?
    @ViewState private var hover = false
    @FocusState private var rowFocused: Bool
    @FocusState private var useFocused: Bool

    var body: some View {
        let summary = model.nodes.subscriptionSummary(for: catalog?.subscriptionNodes ?? [], speed: model.settings.settings.kernel.speedTest)
        let title = store.displayLabel(for: item)
        let selected = item.id == store.selectedID
        let active = model.profile == item.id.uuidString
        let reveal = hover || rowFocused || useFocused
        let busy = store.busy.contains(item.id)
        let lastUpdate = item.history.first.map { subscriptionTime($0.date) + (item.failed ? "" : item.updateTimeSuffix) }
        Button { store.select(item.id) } label: {
            HStack(spacing: 10) {
                if !item.isLocal, let usage = item.usage, usage.remaining != nil {
                    SubscriptionUsageRing(usage: usage, diameter: 40,
                                          warningPercent: item.reminders?.usagePercent ?? 90)
                } else {
                    SidebarProfileArtwork(local: item.isLocal, size: 40).frame(width: 46)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(title).font(theme.fonts.section).truncationMode(.middle).help(title)
                        Spacer(minLength: 0)
                        if active { SubscriptionUseBadge() }
                        else if reveal { useButton.hidden() }
                    }.frame(height: 24)
                    HStack(spacing: 4) {
                        if item.isLocal {
                            Text(item.localFilename ?? String(localized: "本地配置")).truncationMode(.middle)
                        } else if let remaining = item.usage?.remaining {
                            let value = remaining.formatted(.number.precision(.fractionLength(0...2)))
                            Text("剩余 \(value) GiB", tableName: "Overview").minimumScaleFactor(0.85)
                        } else {
                            Text("未提供流量额度", tableName: "Subscriptions")
                        }
                        if busy { ProgressView().controlSize(.mini) }
                    }.font(theme.fonts.compactBody)
                    metadata(summary)
                    if item.failed, !busy, let status = item.updateStatus(busy: false) {
                        Label(status.title, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(theme.colors.warning)
                    }
                }
            }
            .lineLimit(1).font(theme.fonts.caption).padding(9)
            .background(selected ? theme.colors.accent.opacity(theme.metrics.list.selection)
                        : theme.colors.ink.opacity(hover ? theme.metrics.list.hover : 0),
                        in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.waylineRow)
        .help(lastUpdate ?? title)
        .focused($rowFocused)
        .overlay(alignment: .topTrailing) {
            if !active {
                useButton
                    .disabled(!model.canUseSubscription(item, store: store))
                    .accessibilityLabel(String(localized: "使用此订阅", table: "Subscriptions") + " " + title)
                    .focused($useFocused)
                    .opacity(reveal ? 1 : 0)
                    .allowsHitTesting(reveal)
                    .padding(9)
            }
        }
        .onHover { hover = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var useButton: some View {
        Button { model.profile = item.id.uuidString } label: {
            Text("使用").foregroundStyle(theme.colors.accent)
        }
        .buttonStyle(.waylineSecondary).controlSize(.small).fixedSize()
    }

    private func metadata(_ summary: NodesViewModel.MeasurementSummary) -> some View {
        let total = catalog?.summary.nodes ?? 0
        let healthy = total > 0 && summary.normal == total
        let result = healthy ? String(localized: "正常") : summary.coverage(total: total)
        let urgent = item.daysLeft(at: .now).map { $0 <= (item.reminders?.daysBeforeExpiry ?? 7) } == true
        let date = item.isLocal ? item.imported.map(subscriptionTime) : item.validity()
        let status = Text(result).foregroundStyle(summary.retry.isEmpty ? theme.colors.muted : theme.colors.warning)
        return ViewThatFits(in: .horizontal) {
            if let date {
                let expiry = Text(date).foregroundStyle(urgent ? theme.colors.warning : theme.colors.muted)
                HStack(spacing: 4) {
                    expiry
                    Text("·").foregroundStyle(theme.colors.muted)
                    status
                }
                VStack(alignment: .leading, spacing: 2) {
                    expiry
                    status
                }
            } else {
                status
            }
        }
    }
}

struct SubscriptionOverview: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var model
    let item: Subscription
    let store: SubscriptionStore
    let catalog: ConfigurationCatalog?
    let impactIndex: SubscriptionImpactIndex?
    let showHistory: (UUID) -> Void
    let open: (ResourceKind) -> Void
    let inspect: (SubscriptionNodeFilter) -> Void
    let manage: () -> Void
    @ViewState private var showingUsage = false
    @ViewState private var settings = false

    var body: some View {
        GeometryReader { frame in
            WaylineScrollView(parentInset: 16) {
                VStack(spacing: 12) {
                    WaylineCard {
                        if item.isLocal { local } else { quota }
                        if let problem = item.history.first?.result.problem {
                            failure(problem)
                        }
                        theme.listDivider
                        status
                    }
                    warnings
                    if let impactIndex {
                        SubscriptionOutstanding(item: item, index: impactIndex, show: showHistory)
                    }
                    if let catalog {
                        counts(catalog.summary)
                        SubscriptionHealth(store: store, catalog: catalog, width: frame.size.width, inspect: inspect)
                    } else if item.cacheID != nil {
                        Button(String(localized: "查看原始配置", table: "Subscriptions")) { open(.nodes) }
                            .buttonStyle(.waylineSecondary)
                    }
                    SubscriptionRecent(item: item, index: impactIndex, show: showHistory)
                }.padding(.bottom, 16)
            }.id(item.id)
        }
        .sheet(isPresented: $settings) { SubscriptionReminderDialog(store: store, item: item) }
    }

    private var quota: some View {
        HStack(spacing: 18) {
            if let usage = item.usage, let left = usage.remaining {
                Button { showingUsage = true } label: {
                    SubscriptionUsageRing(usage: usage, diameter: 68, showsUsedLabel: false)
                }.buttonStyle(.plain).popover(isPresented: $showingUsage) {
                    VStack(spacing: 10) {
                        WaylineInfoRow(String(localized: "上传"), value: amount(usage.upload))
                        WaylineInfoRow(String(localized: "下载"), value: amount(usage.download))
                        Divider()
                        Text(usage.amountDescription)
                    }.padding().frame(width: 250)
                }
                metric(String(localized: "剩余流量", table: "Subscriptions"),
                       left.formatted(.number.precision(.fractionLength(0...2))) + " GiB", usage.amountDescription)
            } else {
                Image(systemName: "gauge.with.needle").font(.system(size: 34)).foregroundStyle(theme.colors.muted)
                    .frame(width: 76)
                metric(String(localized: "流量配额", table: "Subscriptions"), String(localized: "未提供"))
            }
            Divider().frame(height: 68)
            let date = item.expiresAt?.formatted(date: .abbreviated, time: .omitted)
            metric(String(localized: "剩余有效期", table: "Subscriptions"), item.validity(short: true),
                   date.map { String(localized: "\($0)到期", table: "Subscriptions") })
        }
    }

    private func amount(_ value: Double?) -> String {
        guard let value else { return String(localized: "未提供") }
        return value.formatted(.number.precision(.fractionLength(0...3))) + " GiB"
    }

    private var local: some View {
        HStack(spacing: 16) {
            RoutingGlyph.localProfile.icon(36)
            metric(String(localized: "本地配置"), item.localFilename ?? item.name)
            Divider().frame(height: 48)
            metric(String(localized: "文件大小", table: "Subscriptions"), item.sizeKB.map { "\($0) KB" } ?? "—")
            if let date = item.imported {
                Divider().frame(height: 48)
                metric(String(localized: "导入时间", table: "Subscriptions"), subscriptionTime(date))
            }
        }.padding(.vertical, 10)
    }

    private func metric(_ title: String, _ value: String, _ detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(theme.fonts.compactBody)
            Text(value).font(item.isLocal ? theme.fonts.contentTitle : theme.fonts.sheetTitle)
                .minimumScaleFactor(0.65).truncationMode(.middle).help(value)
            if let detail { Text(detail).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted) }
        }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var status: some View {
        let busy = store.busy.contains(item.id)
        return HStack {
            if item.failed && !busy && !item.isLocal {
                if let date = item.lastSuccessfulUpdate {
                    Label(String(localized: "上次成功更新  \(subscriptionTime(date))", table: "Subscriptions"),
                          systemImage: "clock").foregroundStyle(theme.colors.muted)
                        .help(date.formatted(date: .complete, time: .standard))
                } else if item.cacheID == nil {
                    Text("尚未成功下载", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                }
            } else if let value = item.updateStatus(busy: busy) {
                let time = busy ? "" : item.history.first.map { subscriptionTime($0.date) + " " } ?? ""
                WaylineStatusBadge(.init(time + value.title, value.tone), style: .inline, marker: .symbol)
            } else if item.isLocal {
                WaylineStatusBadge(.init(String(localized: "已保存本地副本", table: "Subscriptions"), .success), style: .inline, marker: .symbol)
            }
            Spacer(minLength: 4)
            if item.isLocal {
                Text("原文件的修改不会自动同步。", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
            } else {
                Button(String(localized: "自动更新与提醒", table: "Subscriptions"),
                       systemImage: item.reminders == nil ? "bell" : "bell.badge") { settings = true }
                    .buttonStyle(.waylineIcon).controlSize(.small)
                    .help(String(localized: "自动更新与提醒", table: "Subscriptions"))
                Text("自动更新")
                Menu {
                    Picker("自动更新", selection: Binding(get: { item.automatic ? item.hours : 0 }, set: { hours in
                        store.edit(item.id) {
                            $0.automatic = hours != 0
                            if hours != 0 { $0.hours = hours }
                        }
                    })) {
                        ForEach([1, 3, 6, 12, 24, 48], id: \.self) { hours in
                            Text("每 \(hours) 小时").tag(hours)
                        }
                        Text("关闭").tag(0)
                    }.pickerStyle(.inline)
                } label: {
                    Text(item.automatic ? String(localized: "每 \(item.hours) 小时") : String(localized: "关闭"))
                }.menuStyle(.button).buttonStyle(.waylineSecondary).controlSize(.small).menuIndicator(.visible)
                    .fixedSize().disabled(busy).help(item.nextUpdate.map(subscriptionTime) ?? "")
            }
        }.font(theme.fonts.compactBody)
    }

    private func failure(_ problem: String) -> some View {
        let busy = store.busy.contains(item.id)
        let retained = item.cacheID != nil
        let title = (item.isLocal ? String(localized: "导入失败", table: "Subscriptions") :
                        String(localized: "更新失败", table: "Subscriptions")) + " · " + problem
        let context = retained ? String(localized: "已保留上次成功的本地副本。", table: "Subscriptions") :
            String(localized: "本机尚无可用副本，下载成功后才能使用。", table: "Subscriptions")
        return WaylineNotice(context, kind: retained ? .warning : .error, title: title) {
            if !item.isLocal {
                Button(String(localized: "重试"), systemImage: "arrow.clockwise") { store.refresh(item.id) }
                    .buttonStyle(.waylineSecondary).waylineLoading(busy)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }
    }

    @ViewBuilder private var warnings: some View {
        if item.targetKindChanged == true {
            WaylineNotice(String(localized: "更新后有同名节点和策略组互换了类型，请核对相关规则及成员。", table: "Subscriptions"))
        }
        let active = model.profile == item.id.uuidString
        if let reference = model.referenceIssues[item.id] { WaylineNotice(reference, kind: .error) }
        if active, let issue = model.compositionIssue {
            WaylineNotice(issue.message, kind: .error, title: String(localized: "当前配置尚未应用", table: "Subscriptions"))
        } else if active, let local = model.local, local.status != nil, !model.power.stopping {
            if local.applying {
                WaylineNotice(String(localized: "正在应用当前配置…", table: "Subscriptions"), kind: .info)
            } else if local.message != nil && !local.measurementReady {
                WaylineNotice(String(localized: "当前配置尚未应用，内核仍在使用上次生效的配置。", table: "Subscriptions"))
            }
        }
        if item.cacheID != nil, catalog == nil, model.effective != nil || model.compositionIssue != nil,
           model.isCurrent(model.generation, store: store) {
            WaylineNotice(String(localized: "无法读取本地配置，请检查原始内容或重新获取副本。", table: "Subscriptions"), kind: .error)
        }
        if let catalog, !catalog.summary.externalProviders.isEmpty {
            WaylineNotice(String(localized: "当前预览未加载外部集合内容，仅显示订阅声明。", table: "Subscriptions"), kind: .info) {
                HStack {
                    ForEach(ResourceKind.displayOrder.filter { catalog.summary.externalProviders.contains($0) }) { kind in
                        Button(kind.itemTitle) { open(kind) }.buttonStyle(.waylineGhost)
                    }
                }
            }
        }
        if item.hasLegacyData(catalog) {
            HStack {
                if catalog?.blocked == true { WaylineNotice(String(localized: "合并已暂停", table: "Subscriptions")) }
                Spacer()
                Button(item.legacyTitle, systemImage: "slider.horizontal.3", action: manage).buttonStyle(.waylineGhost)
            }
        } else if let catalog, catalog.summary.notices > 0 {
            SubscriptionNotices(item: item, store: store, count: catalog.summary.notices)
                .id("\(catalog.version)/\(catalog.revision)")
        }
    }

    private func counts(_ summary: ConfigurationCatalog.Summary) -> some View {
        WaylineCard {
            HStack(spacing: 0) {
                ForEach(ResourceKind.displayOrder) { kind in
                    if kind != .nodes { Divider().frame(height: 40) }
                    Button { open(kind) } label: {
                        VStack(spacing: 6) {
                            HStack(spacing: 4) {
                                Image(systemName: kind.symbol).foregroundStyle(kind.tint)
                                Text(kind.itemTitle).font(theme.fonts.compactBody).lineLimit(1).minimumScaleFactor(0.75)
                            }.padding(.horizontal, 3)
                            Text(summary[kind].formatted()).font(theme.fonts.metric).monospacedDigit()
                        }.frame(maxWidth: .infinity).contentShape(Rectangle())
                    }.buttonStyle(.waylineRow)
                }
            }
        }
    }
}

private struct SubscriptionNotices: View {
    let item: Subscription
    let store: SubscriptionStore
    let count: Int
    @ViewState private var expanded = false
    @ViewState private var messages = [String]()

    var body: some View {
        DisclosureGroup(String(localized: "配置提示", table: "Subscriptions") + " (\(count))", isExpanded: $expanded) {
            ForEach(messages.indices, id: \.self) { index in
                WaylineNotice(messages[index])
            }
        }
        .disclosureGroupStyle(WaylineDisclosureStyle())
        .task(id: expanded) {
            guard expanded else { return }
            do { messages = try await store.document(for: item, cacheForEditing: false).notices }
            catch { if !Task.isCancelled { messages = [sourceMessage(error)] } }
        }
    }
}
