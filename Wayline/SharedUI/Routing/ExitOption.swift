import SwiftUI
import WaylineDomain

/// One searchable exit. The caller owns selection, validation and the raw exit identifier.
struct ExitOption: View {
    @Environment(\.wayline) private var theme
    let title: String
    let symbol: String
    var region: ServerRegion?
    var kind: String?
    var delay: MemberDelay?
    let selected: Bool
    var status: String?
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: theme.metrics.small) {
                if let region {
                    MemberLabel(title, region: region, size: 19)
                } else {
                    Image(systemName: symbol).frame(width: 19).foregroundStyle(theme.colors.accent)
                    Text(verbatim: title).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if let status {
                    Text(status).foregroundStyle(theme.colors.warning).fixedSize()
                } else {
                    if let kind { Text(verbatim: kind).foregroundStyle(theme.colors.muted).font(theme.fonts.caption) }
                    delay
                }
                Image(systemName: "checkmark").foregroundStyle(theme.colors.accent)
                    .opacity(selected ? 1 : 0).accessibilityHidden(true)
            }
            .lineLimit(1).frame(minHeight: theme.metrics.list.compact).contentShape(Rectangle())
        }
        .buttonStyle(.waylineRow)
        .waylineListRow(.compact, selected: selected, radius: theme.metrics.iconRadius)
        .disabled(status != nil).help(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
