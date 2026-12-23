import SwiftUI

enum WaylineToggleSize { case regular, compact }

@MainActor extension Toggle {
    @ViewBuilder
    func waylineSwitch(_ size: WaylineToggleSize = .regular, fillsWidth: Bool = false) -> some View {
        if fillsWidth {
            toggleStyle(AlignedSwitchStyle()).modifier(WaylineToggleAppearance(size: size))
        } else {
            toggleStyle(.switch).modifier(WaylineToggleAppearance(size: size))
        }
    }

    func waylineCheckbox(_ size: WaylineToggleSize = .regular) -> some View {
        toggleStyle(.checkbox).modifier(WaylineToggleAppearance(size: size))
    }
}

private struct WaylineToggleAppearance: ViewModifier {
    @Environment(\.wayline) private var theme
    let size: WaylineToggleSize

    func body(content: Content) -> some View {
        content
            .controlSize(size == .compact ? .small : .regular)
            .font(size == .compact ? theme.fonts.compactBody : theme.fonts.input)
            .tint(theme.colors.accent)
    }
}

private struct AlignedSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(isOn: configuration.$isOn) {
            configuration.label.frame(maxWidth: .infinity, alignment: .leading)
        }.toggleStyle(.switch)
    }
}
