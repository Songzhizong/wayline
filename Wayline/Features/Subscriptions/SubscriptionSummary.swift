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

struct SourceIcon: View {
    @Environment(\.wayline) private var theme
    let artwork: Subscription.Artwork
    var size: CGFloat = 48

    var body: some View {
        let color: Color = switch artwork {
        case .wave, .link: theme.colors.accent
        case .mountain, .file: theme.colors.indigo
        case .leaf: theme.colors.mint
        }
        ZStack {
            LinearGradient(colors: [color.opacity(0.15), color.opacity(0.55)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if artwork == .wave {
                Canvas { context, area in
                    let w = area.width
                    for i in 0..<3 {
                        let y = w * (0.42 + CGFloat(i) * 0.17)
                        var p = Path()
                        p.move(to: CGPoint(x: 0, y: y))
                        p.addCurve(to: CGPoint(x: w, y: y - w * 0.05),
                                   control1: CGPoint(x: w * 0.34, y: y + (i == 1 ? -1 : 1) * w * 0.23),
                                   control2: CGPoint(x: w * 0.66, y: y - (i == 1 ? -1 : 1) * w * 0.26))
                        p.addLine(to: CGPoint(x: w, y: w))
                        p.addLine(to: CGPoint(x: 0, y: w))
                        context.fill(p, with: .color(theme.colors.accent.opacity(0.42 + Double(i) * 0.22)))
                    }
                }
            } else {
                Image(systemName: artwork == .file ? "doc.text.fill" : artwork == .mountain ? "mountain.2.fill" : artwork == .leaf ? "leaf.fill" : "link")
                    .font(.system(size: size * 0.56)).foregroundStyle(color.gradient)
            }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.25))
    }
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

struct SubscriptionSummary: View {
    @Environment(OverviewModel.self) private var model
    @Environment(\.wayline) private var theme
    let item: Subscription
    let store: SubscriptionStore
    @FocusState private var focused: Bool
    private var selected: Bool { store.selectedID == item.id }
    private var busy: Bool { store.busy.contains(item.id) }

    var body: some View {
        WaylineCard(selected: selected, focused: focused) {
            VStack(alignment: .leading, spacing: theme.metrics.cardGap) {
                HStack(spacing: theme.metrics.small) {
                    SourceIcon(artwork: item.artwork, size: 48)
                    WaylineCardTitle(title: item.name)
                        .lineLimit(1).minimumScaleFactor(0.8).truncationMode(.middle).help(item.name)
                    Spacer(minLength: 0)
                    if model.profile == item.id.uuidString {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.colors.success)
                            .accessibilityLabel("当前配置").help("当前配置")
                    }
                    status
                }
                if let usage = item.usage {
                    UsageBar(usage: usage, failed: item.failed)
                } else {
                    Text(item.localFilename ?? (item.isLocal ? String(localized: "本地配置") : item.host)).foregroundStyle(theme.colors.muted).lineLimit(1).truncationMode(.middle)
                }
                Rectangle().fill(theme.materials.controlBorder).frame(height: 1)
                if busy {
                    Text(item.isLocal ? String(localized: "正在导入…", table: "Subscriptions") : String(localized: "正在更新…", table: "Subscriptions")).foregroundStyle(theme.colors.muted)
                } else if item.isLocal && item.failed {
                    Text(item.cacheID == nil ? String(localized: "未能导入文件", table: "Subscriptions") : String(localized: "导入失败，已保留原副本", table: "Subscriptions"))
                        .foregroundStyle(item.cacheID == nil ? theme.colors.error : theme.colors.warning)
                } else if item.failed {
                    HStack {
                        Text(item.history.first?.result.problem ?? String(localized: "更新失败", table: "Subscriptions")).lineLimit(1)
                        Button("重试") { store.refresh(item.id) }
                            .buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
                    }
                } else if let last = item.history.first {
                    Text(subscriptionTime(last.date) + (item.isLocal ? String(localized: " 导入", table: "Subscriptions") : last.automatic ? String(localized: " 自动更新", table: "Subscriptions") : String(localized: " 手动更新", table: "Subscriptions")))
                        .foregroundStyle(theme.colors.muted)
                } else {
                    Text(item.isLocal ? String(localized: "已保存在本机", table: "Subscriptions") : String(localized: "尚未更新", table: "Subscriptions")).foregroundStyle(theme.colors.muted)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = true; store.select(item.id) }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.space) { store.select(item.id); return .handled }
        .onKeyPress(.return) { store.select(item.id); return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { store.select(item.id) }
    }

    @ViewBuilder private var status: some View {
        if let update = item.updateStatus(busy: busy) {
            WaylineStatusBadge(update, marker: .symbol, size: .compact).fixedSize()
        } else {
            WaylineTag(String(localized: "本地文件")).fixedSize()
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
