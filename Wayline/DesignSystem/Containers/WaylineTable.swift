import SwiftUI

/// Put this outside the scrolling document. Use the same column definitions for header and rows.
struct WaylineTableHeader<Columns: View>: View {
    @Environment(\.wayline) private var theme
    var density: WaylineListDensity = .regular
    var embedded = false
    @ViewBuilder let columns: () -> Columns

    var body: some View {
        columns()
            .font(theme.fonts.compactBody.weight(.medium))
            .foregroundStyle(theme.colors.muted)
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: theme.metrics.list.height(density), alignment: .leading)
            .background(embedded ? Color.clear : theme.materials.control)
            .overlay(alignment: .bottom) { theme.listDivider }
            .accessibilityAddTraits(.isHeader)
    }
}

struct WaylineTableColumn {
    let width: CGFloat?
    let alignment: Alignment

    init(_ width: CGFloat? = nil, alignment: Alignment = .leading) {
        self.width = width
        self.alignment = alignment
    }
}

extension View {
    @ViewBuilder func waylineColumn(_ column: WaylineTableColumn) -> some View {
        if let width = column.width {
            frame(width: width, alignment: column.alignment)
        } else {
            frame(maxWidth: .infinity, alignment: column.alignment)
        }
    }

    func waylineNumberColumn(_ width: CGFloat? = nil) -> some View {
        monospacedDigit().waylineColumn(.init(width, alignment: .trailing))
    }
}
