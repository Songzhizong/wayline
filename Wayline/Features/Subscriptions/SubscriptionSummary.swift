import SwiftUI
import WaylineDomain
import WaylineApplication

func subscriptionTime(_ date: Date) -> String {
    let calendar = Calendar.current
    let day = calendar.isDateInToday(date) ? String(localized: "今天") : calendar.isDateInYesterday(date) ? String(localized: "昨天")
        : calendar.isDateInTomorrow(date) ? String(localized: "明天") : date.formatted(.dateTime.month(.twoDigits).day())
    return day + " " + String(format: "%02d:%02d", calendar.component(.hour, from: date),
                              calendar.component(.minute, from: date))
}

/// Callers only show a ring for a valid, positive quota.
struct SubscriptionUsageRing: View {
    @Environment(\.wayline) private var theme
    let usage: Subscription.Usage
    let diameter: CGFloat
    var showsUsedLabel = true
    var warningPercent = 90

    var body: some View {
        let ratio = usage.used / usage.total
        let large = diameter >= 68
        let stroke: CGFloat = large ? 8 : showsUsedLabel ? 4 : 6
        let font = showsUsedLabel
            ? (large ? theme.fonts.cardTitle : theme.fonts.caption.bold())
            : (large ? theme.fonts.contentTitle : theme.fonts.cardTitle)
        let tint = ratio >= 1 ? theme.colors.error : ratio >= Double(warningPercent) / 100 ? theme.colors.warning : theme.colors.accent
        let percent = ratio.formatted(.percent.precision(.fractionLength(0)))
        ZStack {
            Circle().stroke(theme.materials.divider, lineWidth: stroke)
            if ratio > 0 {
                Circle().trim(from: 0, to: min(ratio, 1))
                    .stroke(tint, style: .init(lineWidth: stroke, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            VStack(spacing: 2) {
                Text(percent).font(font)
                if large && showsUsedLabel { Text("已用", tableName: "Subscriptions").font(theme.fonts.caption).foregroundStyle(theme.colors.muted) }
            }.lineLimit(1).minimumScaleFactor(0.6).padding(stroke)
        }
        .frame(width: diameter, height: diameter).padding(stroke / 2 + 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("已用", tableName: "Subscriptions")).accessibilityValue(percent)
        .help(usage.amountDescription)
    }
}

extension Subscription.Usage {
    var amountDescription: String {
        let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
        return String(localized: "已用 \(used.formatted(number)) / \(total.formatted(number)) GiB", table: "Subscriptions")
    }
}

extension Subscription {
    var updateTimeSuffix: String {
        if isLocal { return String(localized: " 导入", table: "Subscriptions") }
        if case .unchanged = history.first?.result { return String(localized: " 无变化", table: "Subscriptions") }
        return String(localized: " 更新", table: "Subscriptions")
    }

    /// Update scheduling and the outcome of the last attempt are independent.
    func updateStatus(busy: Bool) -> WaylineStatus? {
        if busy { return .init(isLocal ? String(localized: "导入中") : String(localized: "更新中"), .progress) }
        if failed { return .init(isLocal ? String(localized: "导入失败", table: "Subscriptions") : String(localized: "更新失败", table: "Subscriptions"), cacheID == nil ? .error : .warning) }
        if isLocal { return nil }
        guard let last = history.first else { return .init(String(localized: "尚未更新", table: "Subscriptions"), .neutral) }
        if case .unchanged = last.result { return .init(String(localized: "无变化"), .neutral) }
        return .init(String(localized: "更新成功", table: "Subscriptions"), .success)
    }
}

struct SubscriptionUseBadge: View {
    @Environment(\.wayline) private var theme

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill")
            Text("使用中")
        }
        .font(theme.fonts.caption.weight(.medium))
        .foregroundStyle(theme.colors.accent)
        .fixedSize()
        .accessibilityAddTraits(.isSelected)
    }
}

extension OverviewModel {
    func profileGlyph(_ key: String) -> RoutingGlyph {
        .profile(local: configurations.first { $0.key == key }?.local)
    }
}

struct SidebarProfileArtwork: View {
    let local: Bool
    let size: CGFloat

    private static let sheet = Bundle.main.url(forResource: "ProfileDocument", withExtension: "svg")
        .flatMap(NSImage.init(contentsOf:))

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            (Self.sheet.map { Image(nsImage: $0) } ?? Image(systemName: "doc.text"))
                .renderingMode(.original)
                .resizable()
                .scaledToFit()
            if !local { PersonalPage.chains.icon(size: size * 0.52) }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension SubscriptionStore.UpdateBatch {
    var succeeded: Bool { complete && failures.isEmpty }
}

struct SubscriptionBatchNotice: View {
    let store: SubscriptionStore
    let batch: SubscriptionStore.UpdateBatch
    let locate: (UUID) -> Void

    var body: some View {
        let failures = batch.failures
        let message = String(localized: "已更新 \(batch.updated) · 无变化 \(batch.unchanged) · 失败 \(failures.count)", table: "Subscriptions")
        let title = batch.complete ? String(localized: "全部更新完成", table: "Subscriptions") :
            String(localized: "正在更新订阅 \(batch.results.count)/\(batch.ids.count)", table: "Subscriptions")
        let notice = WaylineNotice(message, kind: failures.isEmpty ? .info : .warning, title: title) {
            if let first = failures.first {
                HStack {
                    if failures.count == 1 {
                        Button(String(localized: "查看失败项", table: "Subscriptions")) { locate(first) }
                    } else {
                        Menu(String(localized: "查看失败项", table: "Subscriptions")) {
                            ForEach(failures, id: \.self) { id in
                                if let item = store.items.first(where: { $0.id == id }) {
                                    Button(store.displayLabel(for: item) + " · " + (batch.results[id]?.problem ?? "")) { locate(id) }
                                }
                            }
                        }.menuStyle(.button).menuIndicator(.visible)
                    }
                    Button(String(localized: "重试失败项", table: "Subscriptions")) {
                        for id in failures { store.refresh(id) }
                    }.disabled(!batch.complete || failures.contains { store.busy.contains($0) || store.editing == $0 })
                }.buttonStyle(.waylineSecondary).controlSize(.small)
            }
        }
        if batch.complete { notice.dismissible { store.dismissUpdateBatch() } }
        else { notice }
    }
}
