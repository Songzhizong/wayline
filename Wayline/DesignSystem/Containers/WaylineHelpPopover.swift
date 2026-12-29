import SwiftUI

/// Native popover supplies the material and dismissal. Only the body scrolls.
struct WaylineHelpPopover<Content: View>: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    let title: String
    var width: CGFloat = 360
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.medium) {
            HStack {
                Text(title).font(theme.fonts.section).accessibilityAddTraits(.isHeader)
                Spacer()
                close
            }
            ViewThatFits(in: .vertical) {
                details.fixedSize(horizontal: false, vertical: true)
                WaylineScrollView(parentInset: theme.metrics.large) { details }
            }.frame(maxHeight: 380)
        }
        .padding(theme.metrics.large).frame(width: width)
        // A popover with only text has no first responder. Keep Escape in this
        // popover instead of letting the presenting sheet discard its draft.
        .focusable().focusEffectDisabled().focused($focused)
        .onAppear { focused = true }
        .onExitCommand { dismiss() }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: theme.metrics.medium, content: content)
            .font(theme.fonts.body).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var close: some View {
        let button = Button("关闭帮助", systemImage: "xmark") { dismiss() }
            .labelStyle(.iconOnly).controlSize(.small).help("关闭帮助")
        if #available(macOS 26.0, *), theme.materials.usesBackdrop {
            button.buttonStyle(.glass)
        } else {
            button.buttonStyle(.waylineIcon)
        }
    }
}
