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

    var validity: String {
        guard let expiresAt else { return expiry ?? String(localized: "未提供") }
        guard let days = daysLeft(at: .now) else { return String(localized: "未提供") }
        if expiresAt < .now { return String(localized: "已到期", table: "Subscriptions") }
        if days == 0 { return String(localized: "今天到期", table: "Subscriptions") }
        return String(localized: "剩余 \(days) 天", table: "Subscriptions")
    }

    var imported: Date? { history.first { $0.result.problem == nil }?.date }
}

struct SubscriptionBar: View {
    @Environment(\.wayline) private var theme
    let fraction: Double
    var warning = false

    var body: some View {
        Capsule().fill(theme.colors.muted.opacity(0.18))
            .overlay(alignment: .leading) {
                GeometryReader { bounds in
                    Capsule().fill(warning ? theme.colors.warning : theme.colors.accent)
                        .frame(width: bounds.size.width * min(1, max(0, fraction)))
                }
            }.frame(height: 6)
    }
}

struct SubscriptionRow: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var model
    let item: Subscription
    let store: SubscriptionStore
    let catalog: ConfigurationCatalog?
    @ViewState private var hover = false

    var body: some View {
        let summary = model.nodes.summary(for: catalog?.subscriptionNodes ?? [], speed: model.settings.settings.kernel.speedTest)
        let title = store.displayLabel(for: item)
        let selected = item.id == store.selectedID
        Button { store.select(item.id) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title).font(theme.fonts.cardTitle).truncationMode(.middle).help(title)
                    Spacer(minLength: 0)
                    if item.id.uuidString == model.profile { ActiveProfileBadge() }
                    else if item.isLocal { WaylineTag(String(localized: "本地")) }
                }
                if item.isLocal {
                    Label(item.localFilename ?? String(localized: "本地配置"), systemImage: "doc.text")
                        .truncationMode(.middle)
                } else {
                    HStack {
                        if let usage = item.usage, usage.remaining != nil { Text(usage.amountDescription) }
                        else { Text("未提供流量额度", tableName: "Subscriptions") }
                        Spacer(minLength: 2)
                        Text(item.validity).foregroundStyle(item.daysLeft(at: .now).map { $0 <= (item.reminders?.daysBeforeExpiry ?? 7) } == true ? theme.colors.warning : theme.colors.ink)
                    }.minimumScaleFactor(0.8)
                    if let usage = item.usage, usage.remaining != nil {
                        let ratio = usage.used / usage.total
                        HStack {
                            SubscriptionBar(fraction: ratio, warning: item.usageReached(item.reminders?.usagePercent ?? 90))
                            Text(ratio.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
                        }
                    }
                }
                if item.failed, !store.busy.contains(item.id), let date = item.history.first?.date {
                    HStack(spacing: 5) {
                        Label(item.updateStatus(busy: false)?.title ?? "", systemImage: "exclamationmark.triangle.fill")
                        Text(subscriptionTime(date))
                    }.foregroundStyle(theme.colors.warning)
                }
                HStack(spacing: 5) {
                    Circle().fill(summary.count == 0 ? theme.colors.muted : summary.retry.isEmpty ? theme.colors.success : theme.colors.warning)
                        .frame(width: 8, height: 8)
                    Text(summary.coverage(total: catalog?.summary.nodes ?? 0))
                    Spacer(minLength: 2)
                    if store.busy.contains(item.id) {
                        ProgressView().controlSize(.small)
                    } else if !item.failed, let date = item.history.first?.date {
                        Text(subscriptionTime(date)).foregroundStyle(theme.colors.muted)
                    }
                }.padding(.trailing, hover && !item.isLocal ? 24 : 0)
            }
            .lineLimit(1).font(theme.fonts.caption).padding(10)
            .waylineListRow(selected: selected, separator: !selected, radius: 8)
        }
        .buttonStyle(.waylineRow)
        .overlay(alignment: .bottomTrailing) {
            if hover && !item.isLocal {
                Button(String(localized: "立即更新", table: "Subscriptions"), systemImage: "arrow.clockwise") {
                    store.refresh(item.id)
                }.buttonStyle(.waylineIcon).controlSize(.small).padding(5).disabled(store.busy.contains(item.id))
            }
        }
        .onHover { hover = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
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
                        SubscriptionHealth(store: store, catalog: catalog, stacked: frame.size.width < 625, inspect: inspect)
                    } else if item.cacheID != nil {
                        Button(String(localized: "查看原始配置", table: "Subscriptions")) { open(.nodes) }
                            .buttonStyle(.waylineSecondary)
                    }
                    SubscriptionRecent(item: item, index: impactIndex, show: showHistory)
                }.padding(.bottom, 2)
            }.id(item.id)
        }
        .sheet(isPresented: $settings) { SubscriptionReminderDialog(store: store, item: item) }
    }

    private var quota: some View {
        HStack(spacing: 18) {
            if let usage = item.usage, let left = usage.remaining {
                Button { showingUsage = true } label: {
                    SubscriptionUsageRing(usage: usage, diameter: 76, showsUsedLabel: false)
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
            metric(String(localized: "剩余有效期", table: "Subscriptions"), item.validity,
                   date.map { String(localized: "\($0)到期", table: "Subscriptions") })
        }.padding(.vertical, 4)
    }

    private func amount(_ value: Double?) -> String {
        guard let value else { return String(localized: "未提供") }
        return value.formatted(.number.precision(.fractionLength(0...3))) + " GiB"
    }

    private var local: some View {
        HStack(spacing: 16) {
            ProfileArtwork(local: true, size: 50)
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
