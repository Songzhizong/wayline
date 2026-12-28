import SwiftUI

/// Keep the title and its controls together in the native, draggable window toolbar.
/// Pages provide trailing actions with standard toolbar items so macOS can overflow them.
struct WaylinePageHeader<Controls: View>: ToolbarContent {
    @Environment(\.wayline) private var theme
    let page: Destination
    var compact = false
    @ViewBuilder let controls: () -> Controls

    var body: some ToolbarContent {
        // On macOS 15, reusing an ID across pages can leave an empty item after navigation.
        // AppKit can retain the previous layout's width and center the new controls in it.
        ToolbarItem(id: "pageTitle.\(page.rawValue)" + (compact ? ".compact" : ""), placement: .navigation) {
            PageTitleLayout {
                HStack(spacing: theme.metrics.large) {
                    Text(page.localizedTitle).font(theme.fonts.itemTitle).fixedSize().accessibilityAddTraits(.isHeader)
                    controls().controlSize(.regular)
                }
            }
            // The native navigation item already starts 4 pt inside the detail column.
            .padding(.leading, theme.metrics.large - 4)
            .foregroundStyle(theme.colors.ink)
        }
        .waylineIndependentToolbarItem()
        ToolbarItem(placement: .automatic) { Spacer() }
    }
}

/// AppKit centers the item in a whole-point slot. Keep any rounding space after the controls.
struct PageTitleLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        var size = subviews[0].sizeThatFits(proposal)
        size.width = size.width.rounded(.up)
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
    }
}

extension WaylineTheme.Metrics {
    /// macOS 15 already separates adjacent toolbar buttons. On macOS 26+,
    /// items with hidden glass backgrounds need spacing between their custom faces.
    var toolbarActionSpacing: CGFloat {
        if #available(macOS 26.0, *) { return small }
        return 0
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
