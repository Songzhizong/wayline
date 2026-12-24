import SwiftUI

/// The native uniform autoresizer redistributes the previous widths on every resize.
/// Keep the same table (including scroll position and expanded rows) and size from
/// the viewport instead. Only the address column takes up the remaining space.
@MainActor
final class ConnectionTableLayout: NSObject {
    private weak var table: NSTableView?
    struct Mode: Hashable {
        let split: Bool
        let detailed: Bool
    }
    private var mode = Mode(split: false, detailed: true)
    private var overrides = [Mode: [String: CGFloat]]()
    private var scheduled = false
    private var applying = false
    private var scrollerObservation: NSKeyValueObservation?
    private var columnObservations = [NSKeyValueObservation]()

    func setMode(_ value: Mode) {
        mode = value
        schedule()
    }

    func attach(_ table: NSTableView) {
        guard let scroll = table.enclosingScrollView else { return }
        if self.table !== table {
            self.table = table
            table.columnAutoresizingStyle = .noColumnAutoresizing
            let center = NotificationCenter.default
            center.removeObserver(self)
            scroll.contentView.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(schedule), name: NSView.frameDidChangeNotification, object: scroll.contentView)
            // Selection can reset the style during a SwiftUI update. Correct it before
            // AppKit draws this frame. Defer column sizing only, never the scroller style.
            scrollerObservation = scroll.observe(\.scrollerStyle) { scroll, _ in
                MainActor.assumeIsolated { scroll.useWaylineScrollers() }
            }
            columnObservations = table.tableColumns.flatMap { column in
                [column.observe(\.isHidden) { [weak self] _, _ in Task { @MainActor in self?.schedule() } },
                 column.observe(\.width, options: [.old, .new]) { [weak self] column, change in
                     guard change.oldValue != change.newValue else { return }
                     MainActor.assumeIsolated { self?.columnResized(column) }
                 }]
            }
            schedule()
        } else if scroll.scrollerStyle != .overlay || !scroll.autohidesScrollers {
            schedule()
        }
    }

    private func columnResized(_ column: NSTableColumn) {
        guard !applying, !column.isHidden else { return }
        // Only a header gesture should take the column out of automatic sizing.
        guard let event = NSApp.currentEvent, event.window === table?.window,
              [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) else { return }
        overrides[mode, default: [:]][column.title] = column.width
        schedule()
    }

    @objc private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.scheduled = false
            self?.apply()
        }
    }

    private func apply() {
        guard let table, let scroll = table.enclosingScrollView else { return }
        applying = true
        defer { applying = false }
        scroll.useWaylineScrollers()
        let inset = scroll.contentInsets
        let viewport = scroll.contentSize.width - inset.left - inset.right
        let visible = table.tableColumns.indices.filter { !table.tableColumns[$0].isHidden }
        guard viewport > 0, let first = visible.first else { return }
        // Measure AppKit's inset and cell spacing, which vary with the system style.
        let padding = visible.reduce(2 * table.rect(ofColumn: first).minX) {
            $0 + table.rect(ofColumn: $1).width - table.tableColumns[$1].width
        }
        let compact = mode.split || viewport < 820
        // Scale the secondary columns gradually, leaving the rest for the address.
        let space = min(1, max(0, (viewport - 680) / 360))
        let speed: CGFloat = 86 + floor(18 * space)
        let defaults: [String: CGFloat] = [
            String(localized: "应用"): mode.detailed ? 116 + floor(56 * space) : compact ? 104 : 136,
            String(localized: "命中规则"): mode.detailed ? 88 + floor(64 * space) : compact ? 78 : 115,
            String(localized: "出口"): mode.detailed ? 94 + floor(62 * space) : compact ? 77 : 114,
            String(localized: "下载"): compact ? 79 : 94,
            String(localized: "速率", table: "Connections"): speed,
            String(localized: "流量", table: "Connections"): speed,
            String(localized: "时长", table: "Connections"): mode.detailed ? 60 + floor(12 * space) : compact ? 54 : 68
        ]
        var remaining = viewport - padding
        var address: NSTableColumn?
        for index in visible {
            let column = table.tableColumns[index]
            let custom = overrides[mode]?[column.title]
            if column.title == String(localized: "目标地址"), custom == nil {
                address = column
                continue
            }
            let width = max(column.minWidth, custom ?? defaults[column.title] ?? column.width)
            if column.width != width { column.width = width }
            remaining -= column.width
        }
        if let address {
            let width = max(address.minWidth, remaining)
            if address.width != width { address.width = width }
        }
    }
}

/// Resolve the actual enclosing table from a cell without traversing SwiftUI's private window hierarchy.
struct ConnectionTableAnchor: NSViewRepresentable {
    let layout: ConnectionTableLayout
    let groupTint: Color?

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        view.layoutOwner = layout
        if view.groupTint != groupTint {
            view.groupTint = groupTint
            view.needsLayout = true
        }
        view.connect()
    }

    final class Anchor: NSView {
        weak var layoutOwner: ConnectionTableLayout?
        var groupTint: Color?
        private var stripe: CALayer?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stripe?.removeFromSuperlayer()
            connect()
            needsLayout = true
        }

        func connect() {
            if let table = enclosingScrollView?.documentView as? NSTableView { layoutOwner?.attach(table) }
        }

        override func layout() {
            super.layout()
            guard let groupTint, let table = enclosingScrollView?.documentView as? NSTableView else {
                stripe?.removeFromSuperlayer()
                stripe = nil
                return
            }
            let index = table.row(for: self)
            guard index >= 0, let row = table.rowView(atRow: index, makeIfNecessary: false),
                  let layer = row.layer else { return }
            let background = stripe ?? CALayer()
            if background.superlayer !== layer {
                background.frame = layer.bounds.insetBy(dx: 0, dy: 1)
                background.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
                background.cornerRadius = 6
                layer.insertSublayer(background, at: 0)
                stripe = background
            }
            background.backgroundColor = NSColor(groupTint).cgColor
        }
    }
}
