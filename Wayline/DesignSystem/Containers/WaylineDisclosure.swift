import SwiftUI

struct WaylineDisclosureArrow: View {
    @Environment(\.wayline) private var theme
    let expanded: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(theme.fonts.caption.weight(.semibold))
            .foregroundStyle(theme.colors.muted)
            .frame(width: theme.metrics.large)
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .animation(theme.materials.animation, value: expanded)
            .accessibilityHidden(true)
    }
}

struct WaylineDisclosureHeader<Label: View>: View {
    @Environment(\.wayline) private var theme
    let expanded: Bool
    var grouped = false
    let toggle: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: theme.metrics.small) {
                WaylineDisclosureArrow(expanded: expanded)
                label()
                Spacer(minLength: 0)
            }
            .font(theme.fonts.label)
            .padding(.horizontal, grouped ? theme.metrics.small : 0)
            .frame(minHeight: grouped ? 30 : 28)
            .background {
                if grouped {
                    RoundedRectangle(cornerRadius: theme.metrics.iconRadius).fill(theme.materials.control)
                }
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityValue(expanded ? String(localized: "已展开") : String(localized: "已折叠"))
    }
}

struct WaylineDisclosure: View {
    let title: String
    @Binding var expanded: Bool

    var body: some View {
        WaylineDisclosureHeader(expanded: expanded, toggle: { expanded.toggle() }) {
            Text(title).multilineTextAlignment(.leading)
        }
    }
}

struct WaylineDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.wayline) private var theme

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            WaylineDisclosureHeader(expanded: configuration.isExpanded, toggle: {
                configuration.isExpanded.toggle()
            }) { configuration.label }
            if configuration.isExpanded { configuration.content }
        }
    }
}
