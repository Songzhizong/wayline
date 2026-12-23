import SwiftUI

/// Pair with a visible status or an accessible description on the parent.
struct WaylineStatusDot: View {
    @Environment(\.wayline) private var theme
    private let tone: WaylineStatusTone
    private let size: WaylineBadgeSize
    private let outlined: Bool
    private let selected: Bool

    init(_ tone: WaylineStatusTone, size: WaylineBadgeSize = .regular,
         outlined: Bool = false, selected: Bool = false) {
        self.tone = tone
        self.size = size
        self.outlined = outlined
        self.selected = selected
    }

    var body: some View {
        let diameter = theme.metrics.badge[size].dot
        Circle().fill(selected ? .white : tone.color(theme.colors))
            .frame(width: diameter, height: diameter)
            .overlay {
                if outlined { Circle().stroke(.white.opacity(0.7), lineWidth: 1) }
                else if theme.increasedContrast && !selected { Circle().strokeBorder(theme.colors.ink) }
            }
            .allowsHitTesting(false)
    }
}
