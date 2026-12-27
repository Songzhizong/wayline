import SwiftUI

enum WaylineFieldSize { case standard, compact }

/// Shared surface for form fields, search and compound inputs.
struct WaylineField<Content: View>: View {
    @Environment(\.wayline) private var theme
    var symbol: String? = nil
    let focused: Bool
    var size: WaylineFieldSize = .standard
    var trailingInset: CGFloat?
    var issue: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        let metrics = theme.metrics
        let inset = size == .compact ? metrics.compactFieldInset : metrics.fieldInset
        HStack(spacing: metrics.small) {
            if let symbol {
                Image(systemName: symbol).font(theme.fonts.fieldIcon)
                    .foregroundStyle(theme.colors.muted).frame(width: 16).accessibilityHidden(true)
            }
            content()
            if let issue { WaylineValidationMark(message: issue, focused: focused) }
        }
        .textFieldStyle(.plain).font(theme.fonts.input)
        .padding(.leading, inset)
        .padding(.trailing, trailingInset ?? inset)
        .frame(minHeight: size == .compact ? metrics.secondaryHeight : metrics.fieldHeight)
        .modifier(WaylineFieldSurface(focused: focused, invalid: issue != nil))
    }
}

struct WaylineFieldSurface: ViewModifier {
    enum Style { case standard, welcome }

    @Environment(\.wayline) private var theme
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false
    let focused: Bool
    var invalid = false
    var style: Style = .standard

    func body(content: Content) -> some View {
        let radius = style == .welcome ? theme.metrics.welcomeRadius : theme.metrics.fieldRadius
        let ring = theme.metrics.fieldRingWidth
        let border = RoundedRectangle(cornerRadius: radius)
        let tint = invalid ? theme.colors.error : theme.colors.accent
        let active = focused && enabled
        let idle = style == .welcome ? theme.materials.divider : theme.materials.dialogBorder
        let outline = active || invalid ? tint : (hovered && enabled ? theme.colors.muted : idle)
        content
            .background(style == .welcome ? theme.materials.control : theme.materials.dialogField, in: border)
            .overlay {
                ZStack {
                    border.strokeBorder(outline.opacity(invalid && !theme.increasedContrast ? 0.82 : 1), lineWidth: active && theme.increasedContrast ? 2 : 1)
                    if active {
                        RoundedRectangle(cornerRadius: radius + ring)
                            .strokeBorder(tint.opacity(invalid && !theme.increasedContrast ? 0.10 : 0.16), lineWidth: ring)
                            .padding(-ring)
                    }
                }
                .allowsHitTesting(false)
            }
            .waylineValidationBounds()
            .opacity(enabled ? 1 : theme.increasedContrast ? 0.8 : 0.65)
            .onHover { hovered = $0 }
    }
}
