import SwiftUI

enum WaylineCardHeight { case content, fill }

/// The parent owns the grid and its row heights. Detail pages use intrinsic height.
struct WaylineCard<Content: View>: View {
    @Environment(\.wayline) private var theme
    private let height: WaylineCardHeight
    private let selected: Bool?
    private let focused: Bool
    private let content: Content

    init(height: WaylineCardHeight = .content, selected: Bool? = nil, focused: Bool = false,
         @ViewBuilder content: () -> Content) {
        self.height = height
        self.selected = selected
        self.focused = focused
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.cardContentGap) { content }
            .padding(.horizontal, theme.metrics.cardInset)
            .padding(.vertical, theme.metrics.cardVertical)
            .fixedSize(horizontal: false, vertical: height == .content)
            .frame(maxWidth: .infinity, maxHeight: height == .fill ? .infinity : nil, alignment: .leading)
            .waylineCardSurface(selected: selected, focused: focused)
    }
}
