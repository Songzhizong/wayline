import SwiftUI

/// A decorative SF Symbol beside a visible text label.
struct WaylineSymbolTile: View {
    @Environment(\.wayline) private var theme
    let symbol: String
    let color: Color
    var compact = false
    var rotation: Angle = .zero

    var body: some View {
        let side = compact ? theme.metrics.compactIcon : theme.metrics.navigationIcon
        Image(systemName: symbol)
            .symbolRenderingMode(.monochrome)
            .imageScale(.medium)
            .font(compact ? theme.fonts.caption.weight(.medium) : theme.fonts.navigationSymbol)
            .foregroundStyle(.white)
            .rotationEffect(rotation)
            .frame(width: side, height: side)
            .background {
                RoundedRectangle(cornerRadius: side / 4, style: .continuous)
                    .fill(color.gradient)
                    .shadow(color: .black.opacity(0.18), radius: 1, y: 1)
            }
            .accessibilityHidden(true)
    }
}

struct WaylineSectionTile<Glyph: View>: View {
    @Environment(\.wayline) private var theme
    let color: Color
    @ViewBuilder let glyph: Glyph

    var body: some View {
        let side = theme.metrics.sectionIcon
        glyph
            .symbolRenderingMode(.monochrome)
            .font(theme.fonts.navigationSymbol)
            .foregroundStyle(color)
            .frame(width: side, height: side)
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: theme.metrics.fieldRadius, style: .continuous))
            .accessibilityHidden(true)
    }
}

typealias WaylineSectionIcon = WaylineSectionTile<Image>

extension WaylineSectionIcon {
    init(_ symbol: String, _ color: Color) {
        self.init(color: color) { Image(systemName: symbol) }
    }
}
