import SwiftUI

/// Keep the title and its controls together in the native, draggable window toolbar.
/// Pages provide trailing actions with standard toolbar items so macOS can overflow them.
struct WaylinePageHeader<Controls: View>: ToolbarContent {
    @Environment(\.wayline) private var theme
    let title: String
    @ViewBuilder let controls: () -> Controls

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            HStack(spacing: theme.metrics.large) {
                Text(title).font(theme.fonts.itemTitle).fixedSize().accessibilityAddTraits(.isHeader)
                controls().controlSize(.regular)
            }
            .foregroundStyle(theme.colors.ink)
        }
        .waylineIndependentToolbarItem()
        ToolbarItem(placement: .automatic) { Spacer() }
    }
}

extension ToolbarContent {
    /// Keep the system glass off composite titles and controls that draw their own background.
    @ToolbarContentBuilder
    func waylineIndependentToolbarItem() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            self.sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}
