import SwiftUI

struct WaylineFormField<Content: View>: View {
    @Environment(\.wayline) private var theme
    let title: String?
    var inline = false
    var help: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.formLabelGap) {
            if inline {
                HStack(spacing: theme.metrics.medium) {
                    label
                    content()
                }
            } else {
                label
                content()
            }
            if let message = help {
                Text(message).font(theme.fonts.compactBody)
                    .foregroundStyle(theme.colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var label: some View {
        if let title {
            Text(title).font(theme.fonts.formLabel).fixedSize(horizontal: inline, vertical: true)
        }
    }
}
