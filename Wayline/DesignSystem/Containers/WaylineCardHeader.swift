import SwiftUI

enum WaylineCardTitleSize { case standard, compact }

/// Also used inside custom identity layouts where the title shares space with artwork.
struct WaylineCardTitle: View {
    @Environment(\.wayline) private var theme
    let title: String
    var size: WaylineCardTitleSize = .standard

    var body: some View {
        Text(verbatim: title)
            .font(size == .compact ? theme.fonts.section : theme.fonts.cardTitle)
            .foregroundStyle(theme.colors.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

struct WaylineCardHeader<Status: View, Actions: View>: View {
    @Environment(\.wayline) private var theme
    private let title: String
    private let size: WaylineCardTitleSize
    private let symbol: String?
    private let divided: Bool
    private let status: Status
    private let actions: Actions

    init(_ title: String, size: WaylineCardTitleSize = .standard, symbol: String? = nil,
         divided: Bool = false, @ViewBuilder status: () -> Status, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.size = size
        self.symbol = symbol
        self.divided = divided
        self.status = status()
        self.actions = actions()
    }

    init(_ title: String, size: WaylineCardTitleSize = .standard, symbol: String? = nil,
         divided: Bool = false, @ViewBuilder actions: () -> Actions = { EmptyView() }) where Status == EmptyView {
        self.init(title, size: size, symbol: symbol, divided: divided, status: { EmptyView() }, actions: actions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.medium) {
            HStack(spacing: theme.metrics.small) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(size == .compact ? theme.fonts.section : theme.fonts.cardTitle)
                        .foregroundStyle(theme.colors.accent).accessibilityHidden(true)
                }
                WaylineCardTitle(title: title, size: size)
                    .lineLimit(1).truncationMode(.middle).help(title)
                status
                Spacer(minLength: 0)
                actions.controlSize(.small)
            }
            if divided { Divider() }
        }
    }
}
