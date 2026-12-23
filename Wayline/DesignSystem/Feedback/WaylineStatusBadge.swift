import SwiftUI

enum WaylineBadgeSize: Sendable { case regular, compact }

extension WaylineTheme {
    struct BadgeMetrics: Sendable {
        struct Size: Sendable {
            let height, inset, symbol, gap, dot, latencyHeight, latencyInset: CGFloat
        }
        let regular = Size(height: 24, inset: 8, symbol: 13, gap: 4, dot: 8, latencyHeight: 23, latencyInset: 7)
        let compact = Size(height: 20, inset: 6, symbol: 11, gap: 3, dot: 6, latencyHeight: 20, latencyInset: 5)
        let fill = 0.12
        // Numeric latency labels use a tighter rectangle, including in native menus.
        let menuHeight: CGFloat = 15, menuInset: CGFloat = 4, menuRadius: CGFloat = 2, menuFont: CGFloat = 9.5
        subscript(_ size: WaylineBadgeSize) -> Size { size == .regular ? regular : compact }
    }
}

enum WaylineStatusTone: Sendable {
    case primary, neutral, info, success, warning, error, progress

    func color(_ palette: WaylineTheme.Palette) -> Color {
        switch self {
        case .primary: .primary
        case .neutral: palette.muted
        case .info, .progress: palette.accent
        case .success: palette.success
        case .warning: palette.warning
        case .error: palette.error
        }
    }

    var symbol: String {
        switch self {
        case .primary, .neutral: "minus.circle"
        case .info: "info.circle"
        case .progress: "clock"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "exclamationmark.circle.fill"
        }
    }
}

struct WaylineStatus: Equatable, Sendable {
    let title: String
    let tone: WaylineStatusTone

    init(_ title: String, _ tone: WaylineStatusTone) {
        self.title = title
        self.tone = tone
    }
}

enum WaylineBadgeStyle { case capsule, inline, text }

/// Non-interactive. The containing button, row or menu keeps its own hit target.
struct WaylineStatusBadge: View {
    enum Marker { case none, dot, symbol, icon(String) }
    @Environment(\.wayline) private var theme
    private let status: WaylineStatus
    private let style: WaylineBadgeStyle
    private let marker: Marker
    private let size: WaylineBadgeSize

    init(_ status: WaylineStatus, style: WaylineBadgeStyle = .capsule,
         marker: Marker = .none, size: WaylineBadgeSize = .regular) {
        self.status = status
        self.style = style
        self.marker = marker
        self.size = size
    }

    var body: some View {
        let metrics = theme.metrics.badge[size]
        let color = status.tone.color(theme.colors)
        let title = Text(verbatim: status.title).monospacedDigit()
            .font((size == .regular ? theme.fonts.compactBody : theme.fonts.caption).weight(.medium))
            .foregroundStyle(theme.increasedContrast ? theme.colors.ink : color)
            .lineLimit(1)
        if style == .text {
            title
        } else {
            let content = HStack(spacing: metrics.gap) {
                if status.tone == .progress {
                    ProgressView().controlSize(.mini).frame(width: metrics.symbol, height: metrics.symbol)
                        .accessibilityHidden(true)
                } else {
                    switch marker {
                    case .none: EmptyView()
                    case .dot: WaylineStatusDot(status.tone, size: size).accessibilityHidden(true)
                    case .symbol: icon(status.tone.symbol, size: metrics.symbol, color: color)
                    case .icon(let name): icon(name, size: metrics.symbol, color: color)
                    }
                }
                title
            }.accessibilityElement(children: .combine)
            if style == .inline {
                content
            } else {
                content.padding(.horizontal, metrics.inset)
                    .frame(minHeight: metrics.height)
                    .background {
                        Capsule().fill(color.opacity(theme.metrics.badge.fill))
                            .overlay { if theme.increasedContrast { Capsule().strokeBorder(color) } }
                            .allowsHitTesting(false)
                    }
            }
        }
    }

    private func icon(_ name: String, size: CGFloat, color: Color) -> some View {
        Image(systemName: name).font(.system(size: size)).foregroundStyle(color).accessibilityHidden(true)
    }
}
