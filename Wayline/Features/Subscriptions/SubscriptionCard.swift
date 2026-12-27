import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionCard: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var model
    let item: Subscription
    let store: SubscriptionStore
    let width: CGFloat
    let fullWidth: Bool
    let reimport: () -> Void
    let open: (SourceTab) -> Void

    @ViewState private var showingFailure = false
    @ViewState private var deleting = false
    @ViewState private var history = false
    @ViewState private var confirmingReplace = false
    @ViewState private var renaming = false
    @ViewState private var draft = ""
    @ViewState private var subscriptionDraft: SubscriptionEditDraft?

    private var compact: Bool { width < (fullWidth ? 810 : 425) }
    private var active: Bool { model.profile == item.id.uuidString }
    private var busy: Bool { store.busy.contains(item.id) }
    private var title: String { store.displayLabel(for: item) }
    private var catalog: ConfigurationCatalog? {
        model.configurations.first {
            $0.id == item.id && $0.version == item.cacheID && $0.revision == store.revisions[item.id, default: 0]
        }
    }

    var body: some View {
        WaylineCard(selected: !fullWidth && active) {
            heading
            if fullWidth {
                HStack(spacing: compact ? theme.metrics.medium : theme.metrics.large) {
                    summary.frame(width: max(0, (width - 2 * theme.metrics.cardInset) * 0.40))
                    Divider()
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: theme.metrics.small), count: 2),
                              spacing: theme.metrics.small) {
                        shortcuts
                    }
                }
                .padding(.vertical, compact ? 0 : theme.metrics.titleGap)
                theme.listDivider
                status
            } else {
                summary
                status
                theme.listDivider
                HStack(spacing: theme.metrics.titleGap) { shortcuts }
                theme.listDivider
                HStack(spacing: theme.metrics.small) {
                    nextUpdate
                    Spacer(minLength: 0)
                    actions.fixedSize()
                }
            }
        }
        .alert(String(localized: "从文件替换配置？", table: "Subscriptions"), isPresented: $confirmingReplace) {
            Button("取消", role: .cancel) {}
            Button("选择文件…", action: reimport)
        } message: {
            Text("将替换本地资源和规则，并清除组成员调整和规则关联。其他配置引用的资源可能失效，原文件不会更改。", tableName: "Subscriptions")
        }
        .sheet(item: $subscriptionDraft) { original in
            SubscriptionForm(store: store, original: original)
        }
        .sheet(isPresented: $history) {
            SubscriptionHistory(store: store, source: item).historyDialog { history = false }
        }
        .sheet(isPresented: $renaming) {
            FrostDialog(size: .small, title: String(localized: "重命名"), subtitle: "", symbol: "pencil",
                        error: store.errorMessage, enabled: !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        cancel: { renaming = false }, primary: String(localized: "保存"), submit: {
                let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                store.edit(item.id) { $0.name = value }
                if store.items.first(where: { $0.id == item.id })?.name == value { renaming = false }
            }) {
                DialogSection { DialogField(title: String(localized: "来源名称", table: "Subscriptions"), text: $draft, autofocus: true) }
            }
        }
        .sheet(isPresented: $deleting) {
            FrostDialog(size: .small, title: String(localized: "删除配置？", table: "Subscriptions"), subtitle: "", symbol: "trash",
                        destructive: true, cancel: { deleting = false }, primary: String(localized: "确认删除", table: "Subscriptions"),
                        submit: { deleting = false; store.remove(item.id) }) {
                DialogSection {
                    Text(title).font(theme.fonts.section).lineLimit(2).truncationMode(.middle)
                    Text(item.isLocal ? String(localized: "仅删除本地副本和记录，原文件不受影响。", table: "Subscriptions") : String(localized: "将移除订阅地址、本地配置、覆写和更新记录。", table: "Subscriptions"))
                }
            }
        }
    }

    private var heading: some View {
        HStack(spacing: theme.metrics.small) {
            WaylineCardTitle(title: title, size: fullWidth ? .standard : .medium)
                .truncationMode(.middle).help(title)
            if active { ActiveProfileBadge() }
            Spacer(minLength: 0)
            if !active {
                Button(compact ? String(localized: "使用此配置", table: "Subscriptions") : String(localized: "设为当前配置", table: "Subscriptions")) { model.profile = item.id.uuidString }
                    .buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
                    .disabled(!model.choices.contains(item.id.uuidString) || busy)
            }
            if fullWidth { actions.fixedSize() }
            WaylineRowActions(name: title) {
                Button(String(localized: "配置信息", table: "Subscriptions")) { open(.overview) }
                Button(item.isLocal ? String(localized: "导入记录", table: "Subscriptions") : String(localized: "更新记录")) { history = true }
                if item.isLocal {
                    Button("重命名") { draft = item.name; renaming = true }
                }
                if active { Button("取消使用并直连") { model.profile = "" } }
                Divider()
                Button(String(localized: "删除配置", table: "Subscriptions"), role: .destructive) { deleting = true }
                    .disabled(item.isLocal && busy)
            }
        }.lineLimit(1).frame(minHeight: fullWidth ? theme.metrics.secondaryHeight : theme.metrics.button(.small, fonts: theme.fonts).height)
    }

    private var summary: some View {
        HStack(spacing: theme.metrics.medium) {
            if let usage = item.usage, let remaining = usage.remaining, !item.isLocal {
                let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
                SubscriptionUsageRing(usage: usage, diameter: fullWidth ? 72 : 56, showsUsedLabel: false)
                VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                    HStack(alignment: .firstTextBaseline, spacing: theme.metrics.titleGap) {
                        Text("剩余流量", tableName: "Subscriptions").font(theme.fonts.compactBody)
                        Text(verbatim: remaining.formatted(number))
                            .font(fullWidth ? theme.fonts.sheetTitle : theme.fonts.metric)
                        Text(verbatim: "GiB").font(theme.fonts.label).foregroundStyle(theme.colors.muted)
                    }
                    .lineLimit(1).minimumScaleFactor(0.7)
                    let amount = Text(usage.amountDescription)
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    ViewThatFits(in: .horizontal) {
                        if !fullWidth && !compact {
                            HStack(spacing: theme.metrics.titleGap) {
                                amount
                                if expiryDate != nil { Text(verbatim: "·").foregroundStyle(theme.colors.muted) }
                                expiry
                            }
                        }
                        VStack(alignment: .leading, spacing: fullWidth ? theme.metrics.titleGap : 1) {
                            amount
                            expiry
                        }
                    }
                }
                .lineLimit(1).minimumScaleFactor(0.8)
            } else {
                ProfileArtwork(local: item.isLocal, size: fullWidth ? 56 : 48)
                VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                    Text(item.isLocal ? String(localized: "本地配置") : String(localized: "未提供流量额度", table: "Subscriptions"))
                        .font(theme.fonts.cardTitle)
                    if item.sizeKB != nil || item.editedSizeKB != nil {
                        HStack(spacing: theme.metrics.titleGap) {
                            if let size = item.sizeKB { Text(verbatim: "YAML · \(size) KB") }
                            if item.editedSizeKB != nil { WaylineTag(String(localized: "已修改"), kind: .highlighted) }
                        }
                    }
                    expiry
                }.font(theme.fonts.compactBody)
            }
        }
        .frame(maxWidth: .infinity, minHeight: fullWidth ? 92 : 64, alignment: .leading)
    }

    private var expiryDate: String? {
        item.expiresAt?.formatted(date: .abbreviated, time: .omitted) ?? item.expiry
    }

    @ViewBuilder private var expiry: some View {
        if let date = expiryDate {
            Text("\(date)到期", tableName: "Subscriptions")
                .foregroundStyle(item.expiresAt.map { $0 < Date() } == true ? theme.colors.warning : theme.colors.muted)
                .font(theme.fonts.compactBody)
        }
    }

    @ViewBuilder private var status: some View {
        HStack {
            if let value = item.updateStatus(busy: busy) {
                let time = !busy ? item.history.first.map { subscriptionTime($0.date) + " " } ?? "" : ""
                let badge = WaylineStatusBadge(.init(time + value.title, value.tone), style: .inline, marker: .symbol)
                if !busy, let problem = item.history.first?.result.problem {
                    let color = value.tone.color(theme.colors)
                    Button { showingFailure = true } label: {
                        HStack(spacing: 4) { badge; Image(systemName: "info.circle") }
                            .foregroundStyle(color)
                            .padding(.horizontal, theme.metrics.badge.regular.inset)
                            .frame(minHeight: theme.metrics.badge.regular.height)
                            .background(color.opacity(theme.metrics.badge.fill), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "查看失败原因", table: "Subscriptions"))
                    .popover(isPresented: $showingFailure) {
                        VStack(alignment: .leading, spacing: theme.metrics.small) {
                            WaylineNotice(problem + failureContext, kind: value.tone == .warning ? .warning : .error)
                            if item.cacheID != nil, let size = item.sizeKB {
                                WaylineInfoRow(String(localized: "文件大小", table: "Subscriptions"), value: "\(size) KB")
                            }
                        }.padding().frame(width: 320)
                    }
                } else { badge }
            } else if let last = item.history.first {
                WaylineStatusBadge(.init(subscriptionTime(last.date) + item.updateTimeSuffix, .success), style: .inline, marker: .symbol)
            } else {
                Text(String(localized: "本机明文文件", table: "Subscriptions")).foregroundStyle(theme.colors.muted)
            }
            if fullWidth { nextUpdate.padding(.leading, compact ? 0 : theme.metrics.large) }
            Spacer(minLength: 0)
            let count = catalog?.summary.notices ?? 0
            if count > 0 || catalog?.blocked == true || item.targetKindChanged == true ||
                model.referenceIssues[item.id] != nil || (active && model.compositionIssue != nil) {
                Button { open(.overview) } label: {
                    HStack(spacing: 4) {
                        Label(count > 0 ? String(localized: "\(count) 条提示", table: "Subscriptions") : String(localized: "配置提示", table: "Subscriptions"),
                              systemImage: "exclamationmark.triangle")
                        if fullWidth { Image(systemName: "chevron.right").font(theme.fonts.caption.bold()) }
                    }.foregroundStyle(theme.colors.warning)
                }.buttonStyle(.plain).fixedSize()
            }
        }.font(theme.fonts.compactBody).frame(minHeight: theme.metrics.badge.regular.height)
    }

    @ViewBuilder private var nextUpdate: some View {
        if !busy, let next = item.nextUpdate {
            let time = subscriptionTime(next)
            let title = String(localized: "下次更新 \(time)", table: "Subscriptions")
            HStack(spacing: theme.metrics.titleGap) {
                Image(systemName: "clock")
                ViewThatFits(in: .horizontal) {
                    Text(title)
                    Text(time)
                    Text(next, style: .time).minimumScaleFactor(0.8)
                }
            }
            .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            .lineLimit(1).help(title)
            .accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: title))
        }
    }

    private var failureContext: String {
        if item.cacheID != nil { return String(localized: "，已保留上次成功的配置。", table: "Subscriptions") }
        return item.isLocal ? String(localized: "，尚未导入配置。", table: "Subscriptions")
                            : String(localized: "，尚未下载配置。", table: "Subscriptions")
    }

    private var shortcuts: some View {
        let summary = catalog?.summary
        return ForEach(SourceTab.sections, id: \.self) { tab in
            let name = tab.cardTitle(compact: compact || !fullWidth)
            let count = tab.cardCount(summary)
            let label = name + (count.map { " " + $0 } ?? "")
            let icon = tab.sectionIcon
            Button { open(tab) } label: {
                if fullWidth {
                    HStack(spacing: theme.metrics.small) {
                        icon
                        Text(name).font(compact ? theme.fonts.secondaryNavigation : theme.fonts.label)
                        Spacer(minLength: 0)
                        if let count { Text(count).monospacedDigit().foregroundStyle(theme.colors.muted) }
                        Image(systemName: "chevron.right").font(theme.fonts.caption.bold()).foregroundStyle(theme.colors.muted)
                    }
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .padding(.horizontal, compact ? theme.metrics.small : theme.metrics.medium)
                    .frame(height: theme.metrics.list.comfortable)
                    .background(theme.materials.control, in: RoundedRectangle(cornerRadius: theme.metrics.groupRadius))
                    .waylineListRow(radius: theme.metrics.groupRadius)
                } else {
                    let layout = compact ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 5))
                    layout {
                        icon
                        Text(label).font((compact ? theme.fonts.caption : theme.fonts.compactBody).weight(.medium))
                            .lineLimit(1).minimumScaleFactor(0.76)
                    }
                    .frame(maxWidth: .infinity)
                    .waylineListRow(.compact, radius: theme.metrics.fieldRadius)
                }
            }
            .buttonStyle(.waylineRow).help(label)
            .accessibilityLabel(Text(verbatim: title + " · " + label))
        }.disabled(item.cacheID == nil)
    }

    private var refreshShortcut: KeyboardShortcut? {
        if store.items.count == 1 { return KeyboardShortcut("r") }
        return item.id == store.selectedID ? KeyboardShortcut("r", modifiers: [.command, .shift]) : nil
    }

    private var actions: some View {
        HStack(spacing: theme.metrics.small) {
            if item.isLocal {
                Button(String(localized: "编辑配置", table: "Subscriptions"), systemImage: "pencil") { open(.raw) }
            } else {
                Button(compact ? String(localized: "设置") : String(localized: "订阅设置", table: "Subscriptions"), systemImage: "gearshape") {
                    do {
                        if let address = try store.address(for: item) {
                            subscriptionDraft = SubscriptionEditDraft(item: item, address: address)
                        }
                    } catch { store.errorMessage = Subscription.Failure.credentials.message }
                }
            }
            Button(item.isLocal ? String(localized: "从文件替换", table: "Subscriptions") : item.failed ? String(localized: "重试") : String(localized: "立即更新", table: "Subscriptions"),
                   systemImage: item.isLocal ? "square.and.arrow.down" : "arrow.triangle.2.circlepath") {
                if item.isLocal { confirmingReplace = true } else { store.refresh(item.id) }
            }.waylineLoading(busy).disabled(item.isLocal && store.importing)
                .keyboardShortcut(refreshShortcut)
        }
        .buttonStyle(.waylineSecondary).controlSize(fullWidth && !compact ? .regular : .small)
    }
}
