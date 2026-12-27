import SwiftUI

struct WaylineSettingsSection<Icon: View, Content: View, Actions: View>: View {
    private let title: String
    private let icon: Icon
    private let spacing: CGFloat
    private let actions: Actions
    private let content: Content

    init(_ title: String, icon: Icon, spacing: CGFloat = 0, @ViewBuilder actions: () -> Actions = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = NSLocalizedString(title, comment: "")
        self.icon = icon
        self.spacing = spacing
        self.actions = actions()
        self.content = content()
    }

    var body: some View {
        WaylineCard {
            VStack(alignment: .leading, spacing: 0) {
                WaylineCardHeader(title, size: .compact, icon: icon, divided: true) { actions }
                VStack(alignment: .leading, spacing: spacing) { content }
                    .padding(.top, spacing)
            }
        }
    }
}
