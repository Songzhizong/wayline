import SwiftUI

/// Keep native selection and keyboard handling while matching the translucent row fill.
struct WaylineRowSelection: ViewModifier {
    @Environment(\.wayline) private var theme
    @Environment(\.appearsActive) private var active
    static let radius: CGFloat = 6
    nonisolated static let stripeOpacity = 0.055
    private static let stroke: CGFloat = 1.5

    /// Zero-based position in the displayed group. Omit for standard separators.
    var stripedRowIndex: Int? = nil
    let selected: Bool
    var joinsAbove = false
    var joinsBelow = false
    let focused: Bool
    var menu: (() -> NSMenu)? = nil

    func body(content: Content) -> some View {
        content.waylineScrollContent()
            .background {
                SelectionAnchor(accent: theme.colors.accent, joinsAbove: joinsAbove, joinsBelow: joinsBelow, menu: menu)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .listRowSeparator(selected || stripedRowIndex != nil ? .hidden : .automatic)
            .listRowBackground(
                WaylineRowFill(index: stripedRowIndex, selected: selected, focused: focused && active,
                               joinsAbove: joinsAbove, joinsBelow: joinsBelow)
            )
    }

    struct SelectionAnchor: NSViewRepresentable {
        let accent: Color
        let joinsAbove, joinsBelow: Bool
        var menu: (() -> NSMenu)? = nil

        var nativeBackground: WaylineTheme.Resolved?

        func makeNSView(context: Context) -> Anchor { Anchor() }
        func updateNSView(_ view: Anchor, context: Context) {
            view.updateBackground(nativeBackground)
            view.target.makeMenu = menu
            view.target.joinsAbove = joinsAbove
            view.target.joinsBelow = joinsBelow
            view.target.accent = NSColor(accent)
        }

        final class Anchor: NSView {
            let target = MenuTarget()
            private var backgroundObservation: NSKeyValueObservation?
            private var fill: WaylineNativeRowFill?

            func updateBackground(_ theme: WaylineTheme.Resolved?) {
                guard let theme else { return }
                if fill == nil { fill = WaylineNativeRowFill() }
                fill?.theme = theme
                fill?.needsDisplay = true
            }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                target.removeFromSuperview()
                backgroundObservation = nil
                fill?.removeFromSuperview()
                guard window != nil, let table = enclosingScrollView?.documentView as? NSTableView else { return }
                if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
                var parent = superview
                while let view = parent, !(view is NSTableRowView) { parent = view.superview }
                guard let row = parent as? NSTableRowView else { return }
                if let fill {
                    // Keep Table's alternating layout (no separators) but replace
                    // the opaque backgrounds AppKit reapplies when rows move.
                    backgroundObservation = row.observe(\.backgroundColor, options: [.initial, .new]) { row, change in
                        guard change.newValue != .clear else { return }
                        MainActor.assumeIsolated { row.backgroundColor = .clear }
                    }
                    fill.frame = row.bounds
                    fill.autoresizingMask = [.width, .height]
                    row.addSubview(fill, positioned: .below, relativeTo: nil)
                }
                guard target.makeMenu != nil else { return }
                target.frame = row.bounds
                target.autoresizingMask = [.width, .height]
                row.addSubview(target)
            }
        }

        // AppKit draws a white contextual ring for selected table rows. Own the
        // contextual click only, leaving regular clicks and scrolling to List.
        final class MenuTarget: NSView {
            var makeMenu: (() -> NSMenu?)?
            var accent = NSColor.controlAccentColor
            var joinsAbove = false
            var joinsBelow = false
            var outlining = false { didSet { needsDisplay = true } }

            override var isFlipped: Bool { true }

            override func draw(_ dirtyRect: NSRect) {
                guard outlining else { return }
                // Extend only the joined ends past the clip so adjacent rows
                // share their outside edges without a horizontal stroke.
                var rect = bounds
                if joinsAbove { rect.origin.y -= radius; rect.size.height += radius }
                if joinsBelow { rect.size.height += radius }
                let inset = stroke / 2
                let path = NSBezierPath(roundedRect: rect.insetBy(dx: inset, dy: inset),
                                        xRadius: radius - inset, yRadius: radius - inset)
                path.lineWidth = stroke
                accent.setStroke()
                path.stroke()
            }

            override func hitTest(_ point: NSPoint) -> NSView? {
                guard let event = NSApp.currentEvent, event.type == .rightMouseDown ||
                      (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
                return super.hitTest(point)
            }

            override func rightMouseDown(with event: NSEvent) { present(event) }
            override func mouseDown(with event: NSEvent) { present(event) }

            private func present(_ event: NSEvent) {
                guard let menu = makeMenu?() else { return }
                var targets = [self]
                if let row = superview as? NSTableRowView, row.isSelected,
                   let table = enclosingScrollView?.documentView as? NSTableView {
                    table.enumerateAvailableRowViews { other, _ in
                        guard other !== row, other.isSelected,
                              let target = other.subviews.compactMap({ $0 as? MenuTarget }).first else { return }
                        targets.append(target)
                    }
                }
                for target in targets {
                    if let row = target.superview as? NSTableRowView,
                       let fill = row.subviews.compactMap({ $0 as? WaylineNativeRowFill }).first {
                        target.joinsAbove = fill.edges.above
                        target.joinsBelow = fill.edges.below
                    }
                    target.outlining = true
                }
                defer { targets.forEach { $0.outlining = false } }
                NSMenu.popUpContextMenu(menu, with: event, for: self)
            }
        }
    }
}

struct WaylineRowFill: View {
    @Environment(\.wayline) private var theme
    let index: Int?
    let selected: Bool
    var focused = true
    var joinsAbove = false
    var joinsBelow = false

    var body: some View {
        let top = joinsAbove ? 0 : WaylineRowSelection.radius
        let bottom = joinsBelow ? 0 : WaylineRowSelection.radius
        UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                               bottomTrailingRadius: bottom, topTrailingRadius: top, style: .circular)
            .fill(theme.rowColor(index: index, selected: selected, focused: focused))
    }
}

private extension WaylineTheme.Resolved {
    func rowColor(index: Int?, selected: Bool, focused: Bool) -> Color {
        if selected { return colors.accent.opacity(increasedContrast ? 0.24 : focused ? metrics.list.selection : 0.09) }
        return index?.isMultiple(of: 2) == false ? colors.muted.opacity(WaylineRowSelection.stripeOpacity) : .clear
    }
}

/// Resolve positions from the native viewport, including sorting and collapsed groups.
final class WaylineNativeRowFill: NSView {
    var theme: WaylineTheme.Resolved?
    var phase = 0
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var edges: (index: Int, above: Bool, below: Bool) {
        guard let row = superview as? NSTableRowView,
              let table = enclosingScrollView?.documentView as? NSTableView else { return (0, false, false) }
        let index = table.row(for: row)
        guard index >= 0, index < table.numberOfRows else { return (0, false, false) }
        let outline = table as? NSOutlineView
        let parent = outline?.parent(forItem: outline?.item(atRow: index))
        let offset = parent.flatMap { outline?.row(forItem: $0) }.map { $0 + 1 } ?? 0
        func joins(_ other: Int) -> Bool {
            guard row.isSelected, other >= offset, other < table.numberOfRows, table.isRowSelected(other) else { return false }
            return outline?.level(forRow: index) == outline?.level(forRow: other)
        }
        return (index - offset + phase, joins(index - 1), joins(index + 1))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let theme, let row = superview as? NSTableRowView else { return }
        let (index, above, below) = edges
        let radius = WaylineRowSelection.radius
        var rect = bounds
        if above { rect.origin.y -= radius; rect.size.height += radius }
        if below { rect.size.height += radius }
        NSColor(theme.rowColor(index: index, selected: row.isSelected, focused: row.isEmphasized)).setFill()
        bounds.clip()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }
}

/// Retain NSTableView's native selection, accessibility and cell reuse.
final class WaylineTableRowView: NSTableRowView {
    let fill = WaylineNativeRowFill()
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override var isSelected: Bool { didSet { fill.needsDisplay = true } }
    override var isEmphasized: Bool { didSet { fill.needsDisplay = true } }
    override func drawSelection(in dirtyRect: NSRect) {}

    static func refresh(_ table: NSTableView, phase: Int = 0) {
        table.enumerateAvailableRowViews { row, _ in
            guard let view = row as? WaylineTableRowView else { return }
            view.fill.phase = phase
            view.fill.needsDisplay = true
        }
    }

    func installMenu(_ make: @escaping () -> NSMenu?) {
        let target = subviews.compactMap { $0 as? WaylineRowSelection.SelectionAnchor.MenuTarget }.first
            ?? WaylineRowSelection.SelectionAnchor.MenuTarget()
        target.makeMenu = make
        target.frame = bounds
        target.autoresizingMask = [.width, .height]
        if let theme = fill.theme { target.accent = NSColor(theme.colors.accent) }
        addSubview(target, positioned: .above, relativeTo: nil)
    }

    static func make(in table: NSTableView, theme: WaylineTheme.Resolved, phase: Int = 0) -> WaylineTableRowView {
        let id = NSUserInterfaceItemIdentifier("WaylineTableRow")
        let row = table.makeView(withIdentifier: id, owner: nil) as? WaylineTableRowView ?? WaylineTableRowView()
        row.identifier = id
        row.fill.theme = theme
        row.fill.phase = phase
        row.fill.frame = row.bounds
        row.fill.autoresizingMask = [.width, .height]
        if row.fill.superview == nil { row.addSubview(row.fill, positioned: .below, relativeTo: nil) }
        row.fill.needsDisplay = true
        return row
    }
}

struct WaylineRowMenu: NSViewRepresentable {
    // A standalone NSHostingMenu does not inherit the presenting view's locale.
    static func hosting(_ content: some View) -> NSMenu {
        NSHostingMenu(rootView: content.environment(\.locale, .current))
    }

    let accent: Color
    let menu: () -> NSMenu

    func makeNSView(context: Context) -> WaylineRowSelection.SelectionAnchor.MenuTarget { .init() }
    func updateNSView(_ view: WaylineRowSelection.SelectionAnchor.MenuTarget, context: Context) {
        view.accent = NSColor(accent)
        view.makeMenu = menu
    }
}
