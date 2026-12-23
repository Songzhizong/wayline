import SwiftUI

extension WaylineTheme {
    enum SurfaceStyle: Sendable { case solid, frost }

    struct Materials {
        let window: Color
        let usesBackdrop: Bool
        let divider: Color
        let card: Color
        let cardBorder: Color
        let shadow: Color
        let control: Color
        let controlBorder: Color
        let accentWash: Color
        let chartFill: Color
        let routeFill: Double
        let dialog: Color
        let usesDialogBackdrop: Bool
        let dialogGroup, dialogField, dialogBorder: Color
        let animation: Animation?

        init(style: SurfaceStyle, colors: Palette, dark: Bool, contrast: Bool,
             reduceTransparency: Bool, reduceMotion: Bool) {
            let frost = style == .frost
            let tone: Color = dark ? .white : .black
            usesBackdrop = frost && !reduceTransparency && !contrast
            let veil = dark ? Color(white: 0.10) : Color.white
            window = usesBackdrop ? veil.opacity(dark ? 0.50 : 0.39) : colors.page
            divider = tone.opacity(contrast ? 0.48 : dark ? 0.19 : 0.16)
            // Frost cards stay visibly separate from the cool window veil while
            // retaining enough translucency for the backdrop to remain present.
            card = usesBackdrop ? (dark ? Color.white.opacity(0.085) : Color.white.opacity(0.46)) : colors.card
            cardBorder = contrast ? colors.line : usesBackdrop
                ? (dark ? Color.white.opacity(0.16) : Color.white.opacity(0.72))
                : colors.line.opacity(0.5)
            shadow = frost ? .clear : .black.opacity(0.075)
            control = tone.opacity(dark ? 0.09 : 0.06)
            controlBorder = contrast ? colors.line : tone.opacity(0.09)
            accentWash = colors.accent.opacity(dark ? 0.04 : 0.085)
            chartFill = colors.accent.opacity(0.22)
            routeFill = dark ? 0.17 : 0.09
            let solid = !frost || reduceTransparency || contrast
            usesDialogBackdrop = !solid
            dialog = solid ? colors.page : Color(white: dark ? 0.23 : 0.97).opacity(0.42)
            dialogGroup = solid ? colors.card : tone.opacity(dark ? 0.08 : 0.065)
            dialogField = solid ? colors.field : colors.field.opacity(dark ? 0.82 : 0.90)
            dialogBorder = contrast ? colors.line : tone.opacity(dark ? 0.24 : 0.20)
            animation = reduceMotion ? nil : .easeInOut(duration: 0.16)
        }
    }
}

struct WaylineWindowBackground: View {
    var dialog = false
    @Environment(\.wayline) private var theme

    var body: some View {
        let surface = theme.materials
        ZStack {
            if dialog ? surface.usesDialogBackdrop : surface.usesBackdrop {
                WindowBlur()
            }
            if dialog { surface.dialog } else { surface.window }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct WindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        // Sidebar material heavily desaturates the backdrop across the entire split view.
        view.material = .popover
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct ControlSurface: ViewModifier {
    @Environment(\.wayline) private var theme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: theme.metrics.buttonRadius)
        content
            .background(theme.materials.control, in: shape)
            .overlay(shape.strokeBorder(theme.materials.controlBorder))
            .contentShape(shape)
    }
}

extension View {
    func waylineControlSurface() -> some View {
        modifier(ControlSurface())
    }
}
