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

private struct QuotaStyle: ProgressViewStyle {
    @Environment(\.wayline) private var theme
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { geo in
            Capsule().fill(theme.materials.divider)
                .overlay(alignment: .leading) {
                    Capsule().fill(tint).frame(width: geo.size.width * (configuration.fractionCompleted ?? 0))
                }
        }.frame(height: theme.metrics.small)
    }
}

struct UsageBar: View {
    @Environment(\.wayline) private var theme
    let usage: Subscription.Usage
    let failed: Bool
    var body: some View {
        VStack(spacing: 6) {
            ProgressView(value: min(usage.used, usage.total), total: usage.total)
                .progressViewStyle(QuotaStyle(tint: failed ? theme.colors.warning : theme.colors.accent))
            HStack {
                let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
                Text("\(usage.used.formatted(number)) / \(usage.total.formatted(number)) GiB")
                    .lineLimit(1).minimumScaleFactor(0.8)
                Spacer()
                Text((usage.used / usage.total).formatted(.percent.precision(.fractionLength(0))))
            }.foregroundStyle(theme.colors.ink).monospacedDigit().lineLimit(1)
        }
    }
}

/// Callers only show a ring for a valid, positive quota.
struct SubscriptionUsageRing: View {
    @Environment(\.wayline) private var theme
    let usage: Subscription.Usage
    let diameter: CGFloat

    var body: some View {
        let ratio = usage.used / usage.total
        let large = diameter >= 70
        let stroke: CGFloat = large ? 8 : 4
        let tint = ratio >= 1 ? theme.colors.error : ratio >= 0.9 ? theme.colors.warning : theme.colors.accent
        let percent = ratio.formatted(.percent.precision(.fractionLength(0)))
        ZStack {
            Circle().stroke(theme.materials.divider, lineWidth: stroke)
            if ratio > 0 {
                Circle().trim(from: 0, to: min(ratio, 1))
                    .stroke(tint, style: .init(lineWidth: stroke, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            VStack(spacing: 2) {
                Text(percent).font(diameter >= 100 ? theme.fonts.itemTitle : large ? theme.fonts.cardTitle : theme.fonts.caption.bold())
                if large { Text("已用", tableName: "Subscriptions").font(theme.fonts.caption).foregroundStyle(theme.colors.muted) }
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

struct ActiveProfileBadge: View {
    @Environment(\.wayline) private var theme

    var body: some View {
        let metrics = theme.metrics.badge.regular
        HStack(spacing: metrics.gap) {
            Image(systemName: "checkmark").accessibilityHidden(true)
            Text("使用中")
        }
        .font(theme.fonts.compactBody.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, theme.metrics.medium)
        .frame(minHeight: metrics.height)
        .background(theme.colors.action, in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isSelected)
    }
}

struct ProfileArtwork: View {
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
