import SwiftUI

/// The native uniform autoresizer redistributes the previous widths on every resize.
/// Keep the same table (including scroll position and expanded rows) and size from
/// the viewport instead. Only the address column takes up the remaining space.
@MainActor
final class ConnectionTableLayout: NSObject {
    private weak var table: NSTableView?
    private var split = false
    private var overrides = [Bool: [String: CGFloat]]()
    private var scheduled = false
    private var applying = false
    private var scrollerObservation: NSKeyValueObservation?
    private var columnObservations = [NSKeyValueObservation]()

    func setSplit(_ value: Bool) {
        split = value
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
        overrides[split, default: [:]][column.title] = column.width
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
        let compact = split || viewport < 820
        let defaults: [String: CGFloat] = [
            String(localized: "应用"): compact ? 104 : 136, String(localized: "命中规则"): compact ? 78 : 115,
            String(localized: "出口"): compact ? 77 : 114, String(localized: "下载"): compact ? 79 : 94, String(localized: "时长", table: "Connections"): compact ? 54 : 68
        ]
        var remaining = viewport - padding
        var address: NSTableColumn?
        for index in visible {
            let column = table.tableColumns[index]
            let custom = overrides[split]?[column.title]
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

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        view.layoutOwner = layout
        view.connect()
    }

    final class Anchor: NSView {
        weak var layoutOwner: ConnectionTableLayout?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            connect()
        }

        func connect() {
            if let table = enclosingScrollView?.documentView as? NSTableView { layoutOwner?.attach(table) }
        }
    }
}
