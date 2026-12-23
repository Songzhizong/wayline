import SwiftUI

struct DialogSection<Content: View>: View {
    @Environment(\.wayline) private var theme
    var title = ""
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: theme.metrics.groupRadius)
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            if !title.isEmpty { Text(title).font(theme.fonts.section) }
            VStack(alignment: .leading, spacing: theme.metrics.formRowGap) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(theme.metrics.medium)
                .background(theme.materials.dialogGroup, in: shape)
                .overlay(shape.strokeBorder(theme.materials.cardBorder).allowsHitTesting(false))
        }
    }
}
