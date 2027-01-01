import SwiftUI

enum WaylineFeedbackSize { case full, standard, compact }

extension WaylineTheme {
    struct FeedbackMetrics: Sendable {
        let fullSymbol: CGFloat = 40, standardSymbol: CGFloat = 28, smallSymbol: CGFloat = 16
        let title = Font.system(size: 20, weight: .semibold)
        let textWidth: CGFloat = 420
        let noticeFill = 0.11
        let delay = Duration.milliseconds(180)
    }
}

/// Keep the reset action distinct from the trailing view builder.
struct WaylineFilterReset {
    let title: String
    let perform: () -> Void

    init(searchOnly: Bool = false, perform: @escaping () -> Void) {
        title = searchOnly ? String(localized: "清除搜索") : String(localized: "清除筛选")
        self.perform = perform
    }
}

/// The page owns the recovery action so resetting a filter never changes the underlying data.
struct WaylineEmptyState<Actions: View>: View {
    @Environment(\.wayline) private var theme
    let title: String
    let symbol: String?
    let artwork: Image?
    let artworkSaturation: Double
    let detail: String?
    let size: WaylineFeedbackSize
    let reset: WaylineFilterReset?
    let actions: Actions
    let tone: WaylineStatusTone

    init(title: String, symbol: String? = nil, artwork: Image? = nil,
         artworkSaturation: Double = 1, detail: String? = nil,
         size: WaylineFeedbackSize = .full, reset: WaylineFilterReset? = nil,
         tone: WaylineStatusTone = .neutral,
         @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.title = title
        self.symbol = symbol
        self.artwork = artwork
        self.artworkSaturation = artworkSaturation
        self.detail = detail
        self.size = size
        self.reset = reset
        self.tone = tone
        self.actions = actions()
    }

    var body: some View {
        let m = theme.metrics
        let compact = size == .compact
        let diameter = switch size {
        case .full: m.feedback.fullSymbol
        case .standard: m.feedback.standardSymbol
        case .compact: m.feedback.smallSymbol
        }
        let font = switch size {
        case .full: m.feedback.title
        case .standard: theme.fonts.section
        case .compact: theme.fonts.compactBody
        }
        VStack(spacing: size == .full ? m.medium : m.small) {
            if let artwork {
                artwork.saturation(artworkSaturation).frame(width: diameter, height: diameter).accessibilityHidden(true)
            } else if !compact || symbol != nil {
                Image(systemName: symbol ?? (reset == nil ? "tray" : "magnifyingglass"))
                    .font(.system(size: diameter)).foregroundStyle(tone.color(theme.colors))
                    .accessibilityHidden(true)
            }
            Text(title).font(font).foregroundStyle(compact && tone == .neutral ? theme.colors.muted : theme.colors.ink)
            if let detail {
                Text(detail).font(compact ? theme.fonts.caption : theme.fonts.compactBody)
                    .foregroundStyle(theme.colors.muted)
            }
            if let reset {
                if compact {
                    Button(reset.title, action: reset.perform).buttonStyle(.waylineGhost).controlSize(.small)
                } else {
                    Button(reset.title, action: reset.perform).buttonStyle(.waylineSecondary).controlSize(.regular)
                }
            }
            actions
        }
        .multilineTextAlignment(.center).lineLimit(nil)
        .frame(maxWidth: m.feedback.textWidth)
        .padding(compact ? 0 : m.large)
        .frame(maxWidth: .infinity, maxHeight: size == .full ? .infinity : nil)
    }
}
