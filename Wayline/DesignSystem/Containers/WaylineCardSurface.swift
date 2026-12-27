import SwiftUI

enum WaylineCardStyle { case standard, compact, list, dialogList }

private struct CardInteraction: ViewModifier {
    @Environment(\.wayline) private var theme
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false
    let shape: RoundedRectangle

    func body(content: Content) -> some View {
        content
            .background(theme.colors.accent.opacity(enabled && hovered ? theme.metrics.list.hover : 0), in: shape)
            .opacity(enabled ? 1 : 0.55)
            .onHover { hovered = $0 }
    }
}

/// Decoration only. The caller keeps native buttons, keyboard handling and scroll ownership.
private struct WaylineCardSurface: ViewModifier {
    @Environment(\.wayline) private var theme
    let style: WaylineCardStyle
    let selected: Bool?
    let focused: Bool
    let tint: Color?

    func body(content: Content) -> some View {
        let compact = style == .compact || style == .dialogList
        let shape = RoundedRectangle(cornerRadius: compact ? theme.metrics.groupRadius : theme.metrics.cardRadius)
        let active = selected == true
        let border = style == .dialogList ? theme.materials.dialogBorder : theme.materials.cardBorder
        let subtle = style == .standard && !theme.increasedContrast
        let outline = active ? theme.colors.accent.opacity(subtle ? 0.42 : 1) : tint ?? border
        let selection = style == .standard ? theme.materials.accentWash : theme.colors.accent.opacity(theme.metrics.list.selection)
        let fill = active ? selection : tint?.opacity(0.12)
        // A single layout root lets LazyVGrid skip offscreen cells during large jumps.
        ZStack {
            if style == .list || style == .dialogList {
                content.clipShape(shape)
            } else if style == .compact && selected != nil {
                content.modifier(CardInteraction(shape: shape))
            } else {
                content
            }
        }
        .background {
            if style == .standard && !theme.materials.usesBackdrop {
                shape.fill(theme.materials.card)
                    .shadow(color: theme.materials.shadow, radius: 5, y: 3)
                    .allowsHitTesting(false)
            } else {
                shape.fill(theme.materials.card).allowsHitTesting(false)
            }
            if let fill { shape.fill(fill).allowsHitTesting(false) }
        }
        .overlay {
            shape.strokeBorder(outline, lineWidth: active && !subtle ? 1.5 : 1).allowsHitTesting(false)
            if focused {
                shape.inset(by: 3).strokeBorder(theme.colors.muted, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    func waylineCardSurface(_ style: WaylineCardStyle = .standard, selected: Bool? = nil,
                            focused: Bool = false, tint: Color? = nil) -> some View {
        modifier(WaylineCardSurface(style: style, selected: selected, focused: focused, tint: tint))
    }
}
