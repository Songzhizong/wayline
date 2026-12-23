import SwiftUI

enum WaylineFieldSize { case standard, compact }

/// Shared surface for form fields, search and compound inputs.
struct WaylineField<Content: View>: View {
    @Environment(\.wayline) private var theme
    var symbol: String? = nil
    let focused: Bool
    var size: WaylineFieldSize = .standard
    var invalid = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        let metrics = theme.metrics
        HStack(spacing: metrics.medium) {
            if let symbol {
                Image(systemName: symbol).font(theme.fonts.fieldIcon)
                    .foregroundStyle(theme.colors.muted).frame(width: 20).accessibilityHidden(true)
            }
            content()
        }
        .textFieldStyle(.plain).font(theme.fonts.input)
        .padding(.horizontal, size == .compact ? metrics.compactFieldInset : metrics.fieldInset)
        .frame(minHeight: size == .compact ? metrics.secondaryHeight : metrics.fieldHeight)
        .modifier(WaylineFieldSurface(focused: focused, invalid: invalid))
    }
}

struct WaylineFieldSurface: ViewModifier {
    @Environment(\.wayline) private var theme
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false
    let focused: Bool
    var invalid = false

    func body(content: Content) -> some View {
        let metrics = theme.metrics
        let border = RoundedRectangle(cornerRadius: metrics.fieldRadius)
        let tint = invalid ? theme.colors.error : theme.colors.accent
        let active = focused && enabled
        let idle = hovered && enabled ? theme.colors.muted : theme.materials.dialogBorder
        content
            .background(theme.materials.dialogField, in: border)
            .overlay {
                border.stroke(active || invalid ? tint : idle)
                    .allowsHitTesting(false)
                if active {
                    border.inset(by: -1.5).stroke(tint.opacity(0.32), lineWidth: 3)
                        .allowsHitTesting(false)
                }
            }
            .opacity(enabled ? 1 : theme.increasedContrast ? 0.8 : 0.65)
            .onHover { hovered = $0 }
    }
}
