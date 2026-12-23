import SwiftUI

struct WaylineSettingsSection<Content: View, Actions: View>: View {
    private let title: String
    private let symbol: String
    private let spacing: CGFloat
    private let actions: Actions
    private let content: Content

    init(_ title: String, symbol: String, spacing: CGFloat = 0, @ViewBuilder actions: () -> Actions = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = NSLocalizedString(title, comment: "")
        self.symbol = symbol
        self.spacing = spacing
        self.actions = actions()
        self.content = content()
    }

    var body: some View {
        WaylineCard {
            VStack(alignment: .leading, spacing: 0) {
                WaylineCardHeader(title, symbol: symbol, divided: true) { actions }
                VStack(alignment: .leading, spacing: spacing) { content }
                    .padding(.top, spacing)
            }
        }
    }
}
