import SwiftUI

/// Only pass display-safe values. The caller decides which fields to mask or omit.
struct WaylineInfoRow<Content: View>: View {
    @Environment(\.wayline) private var theme
    let title: String
    let column: CGFloat?
    @ViewBuilder let content: () -> Content

    init(_ title: String, column: CGFloat? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.column = column
        self.content = content
    }

    var body: some View {
        let label = Text(title).foregroundStyle(theme.colors.muted)
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: theme.metrics.medium) {
                label.fixedSize().frame(width: column, alignment: .leading)
                HStack(spacing: theme.metrics.small) { content() }
                    .multilineTextAlignment(column == nil ? .trailing : .leading)
                    .frame(minWidth: theme.metrics.shortNumberWidth, maxWidth: .infinity,
                           alignment: column == nil ? .trailing : .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: theme.metrics.settingDetailGap) {
                label
                HStack(spacing: theme.metrics.small) { content() }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension WaylineInfoRow where Content == Text {
    init(_ title: String, value: String, column: CGFloat? = nil) {
        self.init(title, column: column) { Text(verbatim: value) }
    }
}
