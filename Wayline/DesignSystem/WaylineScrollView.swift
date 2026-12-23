import SwiftUI

/// Keep the scroll viewport at the edges of its panel. Insets belong to content.
struct WaylineScrollView<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            content().waylineScrollContent()
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

extension NSScrollView {
    func useWaylineScrollers() {
        if scrollerStyle != .overlay { scrollerStyle = .overlay }
        if !autohidesScrollers { autohidesScrollers = true }
    }
}

extension View {
    /// Attach inside the document, including a List row or a Table cell.
    func waylineScrollContent() -> some View {
        background { ScrollAnchor().allowsHitTesting(false).accessibilityHidden(true) }
    }
}

private struct ScrollAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        private var styleObservation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            styleObservation = nil
            guard window != nil, let scroll = enclosingScrollView else { return }
            scroll.useWaylineScrollers()
            // SwiftUI can reset the style during layout. Observe the style itself
            // so ordinary viewport resizes don't schedule another layout pass.
            styleObservation = scroll.observe(\.scrollerStyle) { scroll, _ in
                MainActor.assumeIsolated { scroll.useWaylineScrollers() }
            }
        }
    }
}
