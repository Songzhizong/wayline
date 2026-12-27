import SwiftUI

enum WaylineListDensity: Sendable {
    case compact, regular, comfortable, detailed
}

extension WaylineTheme {
    struct ListMetrics: Sendable {
        var compact: CGFloat = 28, regular: CGFloat = 36, comfortable: CGFloat = 44, detailed: CGFloat = 56
        var journal: CGFloat = 26, server: CGFloat = 68
        var hover = 0.065, selection = 0.15, press = 0.09

        func height(_ density: WaylineListDensity) -> CGFloat {
            switch density {
            case .compact: compact
            case .regular: regular
            case .comfortable: comfortable
            case .detailed: detailed
            }
        }
    }
}

extension WaylineTheme.Resolved {
    var listDivider: some View {
        materials.divider.frame(height: increasedContrast ? 1 : 0.5).allowsHitTesting(false)
    }
}

/// Visual state only. Selection, activation, drag and keyboard handling belong to the caller.
private struct WaylineListRow: ViewModifier {
    @Environment(\.wayline) private var theme
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false
    let density: WaylineListDensity
    let selected: Bool
    let separator: Bool
    let radius: CGFloat
    let interactive: Bool

    func body(content: Content) -> some View {
        let metrics = theme.metrics.list
        let opacity = selected ? metrics.selection : enabled && hovered ? metrics.hover : 0
        content
            .frame(minHeight: metrics.height(density))
            .background(theme.colors.accent.opacity(opacity), in: RoundedRectangle(cornerRadius: radius))
            .overlay(alignment: .bottom) { if separator { theme.listDivider } }
            .onHover { if interactive { hovered = $0 } }
    }
}

struct WaylineRowButtonStyle: ButtonStyle {
    @Environment(\.wayline) private var theme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .background(theme.colors.accent.opacity(configuration.isPressed ? theme.metrics.list.press : 0))
            .opacity(enabled ? 1 : 0.55)
    }
}

extension ButtonStyle where Self == WaylineRowButtonStyle {
    static var waylineRow: Self { Self() }
}

extension View {
    func waylineListRow(_ density: WaylineListDensity = .regular, selected: Bool = false,
                        separator: Bool = false, radius: CGFloat = 0, interactive: Bool = true) -> some View {
        modifier(WaylineListRow(density: density, selected: selected, separator: separator,
                                radius: radius, interactive: interactive))
    }

    /// Does not introduce a scroll view or collect the rows of a lazy stack.
    func waylineListContainer() -> some View {
        waylineCardSurface(.list)
    }

    func waylineNativeList(_ density: WaylineListDensity = .compact, parentInset: CGFloat = 0) -> some View {
        modifier(NativeListStyle(density: density))
            .padding(.horizontal, -parentInset)
    }
}

private struct NativeListStyle: ViewModifier {
    @Environment(\.wayline) private var theme
    let density: WaylineListDensity
    func body(content: Content) -> some View {
        content.listStyle(.inset).scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, theme.metrics.list.height(density))
            .font(theme.fonts.compactBody)
    }
}

struct WaylineRowActions<Actions: View>: View {
    let name: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        Menu(content: actions) { Image(systemName: "ellipsis") }
            .menuStyle(.button).buttonStyle(.waylineIcon).controlSize(.small)
            .menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(Text(verbatim: name + String(localized: "更多操作"))).help("更多操作")
    }
}
