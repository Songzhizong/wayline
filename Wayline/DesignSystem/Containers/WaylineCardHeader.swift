import SwiftUI

enum WaylineCardTitleSize {
    case standard, medium, compact

    func font(_ fonts: WaylineTheme.Typography) -> Font {
        switch self {
        case .standard: fonts.cardTitle
        case .medium: fonts.mediumCardTitle
        case .compact: fonts.section
        }
    }
}

/// Also used inside custom identity layouts where the title shares space with artwork.
struct WaylineCardTitle: View {
    @Environment(\.wayline) private var theme
    let title: String
    var size: WaylineCardTitleSize = .standard

    var body: some View {
        Text(verbatim: title)
            .font(size.font(theme.fonts))
            .foregroundStyle(theme.colors.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

struct WaylineCardHeader<Icon: View, Status: View, Actions: View>: View {
    @Environment(\.wayline) private var theme
    private let title: String
    private let size: WaylineCardTitleSize
    private let icon: Icon
    private let divided: Bool
    private let status: Status
    private let actions: Actions

    init(_ title: String, size: WaylineCardTitleSize = .standard, icon: Icon = EmptyView(),
         divided: Bool = false, @ViewBuilder status: () -> Status, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.size = size
        self.icon = icon
        self.divided = divided
        self.status = status()
        self.actions = actions()
    }

    init(_ title: String, size: WaylineCardTitleSize = .standard, icon: Icon = EmptyView(),
         divided: Bool = false, @ViewBuilder actions: () -> Actions = { EmptyView() }) where Status == EmptyView {
        self.init(title, size: size, icon: icon, divided: divided, status: { EmptyView() }, actions: actions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack(spacing: theme.metrics.small) {
                icon
                    .font(size.font(theme.fonts))
                    .foregroundStyle(theme.colors.accent)
                    .accessibilityHidden(true)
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
