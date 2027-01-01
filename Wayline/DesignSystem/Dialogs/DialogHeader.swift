import SwiftUI

struct DialogHeader: View {
    @Environment(\.wayline) private var theme
    @ViewState private var showingHelp = false
    let size: DialogSize
    let title: String
    let subtitle: String
    let symbol: String
    var icon: AnyView?
    var tint: Color?
    var source: String?
    var sourceIcon: Image?
    var accessory: AnyView?
    var helpContent: AnyView?
    var destructive = false

    var body: some View {
        let color = tint ?? (destructive ? theme.colors.error : theme.colors.accent)
        let side = size == .small ? theme.metrics.fieldHeight
            : subtitle.isEmpty ? theme.metrics.dialogIcon : theme.metrics.sheetIcon
        return HStack(alignment: subtitle.isEmpty ? .center : .top, spacing: theme.metrics.medium) {
            if let icon {
                icon.frame(width: side, height: side)
            } else {
                Image(systemName: symbol)
                    .font(size == .small ? theme.fonts.rowIcon : theme.fonts.dialogSymbol)
                    .foregroundStyle(color)
                    .frame(width: side, height: side)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center) {
                    Text(title).font(size == .small ? theme.fonts.cardTitle : theme.fonts.dialogTitle)
                        .lineLimit(2).truncationMode(.middle).help(title)
                        .accessibilityAddTraits(.isHeader).layoutPriority(1)
                    Spacer(minLength: 4)
                    accessory
                    if let helpContent {
                        Button { showingHelp.toggle() } label: {
                            Image(systemName: "questionmark.circle")
                        }.buttonStyle(.waylineIcon).controlSize(.small).accessibilityLabel("帮助").help("帮助")
                            .popover(isPresented: $showingHelp) { helpContent }
                    }
                    if let source {
                        Label {
                            Text(source)
                        } icon: {
                            if let sourceIcon { sourceIcon.frame(width: 16, height: 16) }
                            else { Image(systemName: "link") }
                        }.foregroundStyle(theme.colors.muted)
                            .lineLimit(1).truncationMode(.middle).help(source)
                    }
                }
                if !subtitle.isEmpty {
                    Text(subtitle).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
