import SwiftUI

struct WaylineCountBadge: View {
    @Environment(\.wayline) private var theme
    let count: Int
    let size: WaylineBadgeSize
    let inline: Bool
    let prefix: String
    let suffix: String
    let tone: WaylineStatusTone

    init(_ count: Int, size: WaylineBadgeSize = .regular, inline: Bool = false, prefix: String = "", suffix: String = "",
         tone: WaylineStatusTone = .neutral) {
        self.count = count
        self.size = size
        self.inline = inline
        self.prefix = prefix
        self.suffix = suffix
        self.tone = tone
    }

    var body: some View {
        let metrics = theme.metrics.badge[size]
        Text(verbatim: prefix + String(count) + suffix)
            .font((size == .regular ? theme.fonts.compactBody : theme.fonts.caption).weight(.medium))
            .monospacedDigit().lineLimit(1).fixedSize()
            .foregroundStyle(theme.increasedContrast ? theme.colors.ink : tone.color(theme.colors))
            .padding(.horizontal, inline ? 0 : metrics.inset)
            .frame(minWidth: inline ? nil : metrics.height, minHeight: inline ? nil : metrics.height)
            .background {
                if !inline {
                    Capsule().fill(theme.materials.control)
                        .overlay { if theme.increasedContrast { Capsule().strokeBorder(theme.colors.line) } }
                        .allowsHitTesting(false)
                }
            }
    }
}
