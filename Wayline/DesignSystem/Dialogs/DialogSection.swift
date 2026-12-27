import SwiftUI

struct DialogDivider: View {
    @Environment(\.wayline) private var theme

    var body: some View {
        Divider().opacity(theme.materials.usesBackdrop ? 0.75 : 1)
    }
}

struct DialogSection<Content: View>: View {
    @Environment(\.wayline) private var theme
    var title = ""
    var icon: WaylineSectionIcon?
    var accessory: AnyView?
    var help: String?
    @ViewBuilder let content: () -> Content
    @ViewState private var showingHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.formRowGap) {
            if let icon {
                DialogDivider()
                HStack(spacing: theme.metrics.small) {
                    icon
                    Text(title).font(theme.fonts.section).accessibilityAddTraits(.isHeader)
                    if let help {
                        Button { showingHelp.toggle() } label: { Image(systemName: "questionmark.circle") }
                            .buttonStyle(.plain).foregroundStyle(theme.colors.muted)
                            .help(help).accessibilityLabel("帮助")
                            .popover(isPresented: $showingHelp) {
                                Text(help).font(theme.fonts.body).frame(width: 270, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true).padding()
                            }
                    }
                    Spacer(minLength: 0)
                    accessory
                }
                content()
            } else {
                let shape = RoundedRectangle(cornerRadius: theme.metrics.groupRadius)
                if !title.isEmpty { Text(title).font(theme.fonts.section) }
                VStack(alignment: .leading, spacing: theme.metrics.formRowGap) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(theme.metrics.medium)
                    .background(theme.materials.dialogGroup, in: shape)
                    .overlay(shape.strokeBorder(theme.materials.cardBorder).allowsHitTesting(false))
            }
        }
    }
}
