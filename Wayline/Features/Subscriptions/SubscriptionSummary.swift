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
