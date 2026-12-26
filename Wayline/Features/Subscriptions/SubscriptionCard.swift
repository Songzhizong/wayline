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
        WaylineCard(selected: store.items.count > 1 ? active : nil) {
            heading
            if fullWidth {
                HStack(spacing: compact ? theme.metrics.medium : theme.metrics.section) {
                    summary.frame(width: max(0, (width - 2 * theme.metrics.cardInset) * 0.38))
                    Divider()
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: theme.metrics.small), count: 2),
                              spacing: theme.metrics.small) {
                        shortcuts
                    }
                }
                .padding(.vertical, compact ? 0 : theme.metrics.small)
                theme.listDivider
                status
            } else {
                summary
                status
                theme.listDivider
                HStack(spacing: 0) { shortcuts }
                theme.listDivider
                actions.frame(maxWidth: .infinity)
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
            WaylineCardTitle(title: title, size: compact ? .compact : .standard).truncationMode(.middle).help(title)
            Spacer(minLength: 0)
            if active {
                ActiveProfileBadge()
            } else {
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
        }.lineLimit(1).frame(minHeight: 32)
    }

    private var summary: some View {
        HStack(spacing: fullWidth && compact ? theme.metrics.medium : theme.metrics.large) {
            if let usage = item.usage, let remaining = usage.remaining, !item.isLocal {
                let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
                let diameter: CGFloat = fullWidth ? (compact ? 78 : 106) : (compact ? 70 : 82)
                SubscriptionUsageRing(usage: usage, diameter: diameter)
                if !fullWidth { Divider().frame(height: 68) }
                VStack(alignment: .leading, spacing: 3) {
                    Text("剩余流量", tableName: "Subscriptions").font(theme.fonts.compactBody)
                    Text(verbatim: "\(remaining.formatted(number)) GiB").font(theme.fonts.pageTitle)
                        .lineLimit(1).minimumScaleFactor(0.65)
                    if fullWidth {
                        Text(usage.amountDescription)
                            .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                    expiry
                }
            } else {
                ProfileArtwork(local: item.isLocal, size: 56)
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.isLocal ? String(localized: "本地配置") : String(localized: "未提供流量额度", table: "Subscriptions"))
                        .font(theme.fonts.cardTitle)
                    if let size = item.sizeKB { Text(verbatim: "YAML · \(size) KB") }
                    if item.editedSizeKB != nil { WaylineTag(String(localized: "已修改"), kind: .highlighted) }
                    expiry
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 98, alignment: .leading)
    }

    @ViewBuilder private var expiry: some View {
        if let date = item.expiresAt?.formatted(date: .abbreviated, time: .omitted) ?? item.expiry {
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
            if fullWidth, !busy, let next = item.nextUpdate {
                Label {
                    Text("下次更新 \(subscriptionTime(next))", tableName: "Subscriptions")
                } icon: {
                    Image(systemName: "clock")
                }
                .foregroundStyle(theme.colors.muted)
                .padding(.leading, compact ? 0 : theme.metrics.large)
                .lineLimit(1).minimumScaleFactor(0.85)
            }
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

    private var failureContext: String {
        if item.cacheID != nil { return String(localized: "，已保留上次成功的配置。", table: "Subscriptions") }
        return item.isLocal ? String(localized: "，尚未导入配置。", table: "Subscriptions")
                            : String(localized: "，尚未下载配置。", table: "Subscriptions")
    }

    private var shortcuts: some View {
        let summary = catalog?.summary
        return ForEach(SourceTab.sections, id: \.self) { tab in
            let name = tab.cardTitle(compact: compact)
            let count = tab.cardCount(summary)
            let label = name + (count.map { " " + $0 } ?? "")
            Button { open(tab) } label: {
                if fullWidth {
                    HStack(spacing: theme.metrics.small) {
                        Image(systemName: tab.symbol).foregroundStyle(theme.colors.accent)
                            .font(compact ? theme.fonts.fieldIcon : theme.fonts.rowIcon)
                            .frame(width: compact ? 20 : 26)
                        Text(name).font(compact ? theme.fonts.body.weight(.medium) : theme.fonts.label)
                        Spacer(minLength: 0)
                        if let count { Text(count).monospacedDigit().foregroundStyle(theme.colors.muted) }
                        Image(systemName: "chevron.right").font(theme.fonts.caption.bold()).foregroundStyle(theme.colors.muted)
                    }
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .padding(.horizontal, compact ? theme.metrics.small : theme.metrics.large)
                    .frame(height: compact ? theme.metrics.list.comfortable : theme.metrics.rowHeight)
                    .background(theme.materials.accentWash, in: RoundedRectangle(cornerRadius: theme.metrics.fieldRadius))
                    .waylineListRow(radius: theme.metrics.fieldRadius)
                } else {
                    VStack(spacing: 7) {
                        Image(systemName: tab.symbol).font(theme.fonts.rowIcon).foregroundStyle(theme.colors.accent)
                        Text(label).font((compact ? theme.fonts.caption : theme.fonts.compactBody).weight(.medium))
                            .lineLimit(1).minimumScaleFactor(0.74)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 5)
                    .waylineListRow(radius: theme.metrics.fieldRadius)
                }
            }
            .buttonStyle(.waylineRow).help(label)
            .accessibilityLabel(Text(verbatim: title + " · " + label))
            if !fullWidth && tab != .raw { Divider().frame(height: 30) }
        }.disabled(item.cacheID == nil)
    }

    private var refreshShortcut: KeyboardShortcut? {
        if store.items.count == 1 { return KeyboardShortcut("r") }
        return item.id == store.selectedID ? KeyboardShortcut("r", modifiers: [.command, .shift]) : nil
    }

    private var actions: some View {
        HStack(spacing: theme.metrics.medium) {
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
        .buttonStyle(.waylineSecondary).controlSize(compact ? .small : .regular)
    }
}
