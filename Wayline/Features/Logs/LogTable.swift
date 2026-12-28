import SwiftUI
import WaylineApplication

/// AppKit requests only visible cells. Keep selection in journal IDs across rollover.
struct LogTable: NSViewRepresentable {
    @Environment(\.wayline) private var theme
    let rows: [LogGroup]
    let version: Int
    let replacement: Int
    let wrap: Bool
    let scrollRequest: Int
    let focusRequest: Int
    @Binding var selection: Set<Int>
    @Binding var following: Bool
    let content: (LogGroup) -> AnyView
    let menu: (Set<Int>) -> NSMenu
    let copy: (Set<Int>) -> Void

    final class Table: NSTableView {
        weak var owner: Coordinator?
        override func menu(for event: NSEvent) -> NSMenu? {
            let index = row(at: convert(event.locationInWindow, from: nil))
            return owner?.menu(at: index)
        }

        @objc func copy(_ sender: Any?) {
            guard let model = owner?.model, !model.selection.isEmpty else { return }
            model.copy(model.selection)
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var model: LogTable
        var updating = false
        var stripePhase = 0
        init(_ model: LogTable) { self.model = model }
        // The inspector changes the clip height after SwiftUI's update pass.
        @objc func viewportChanged(_ notification: Notification) {
            guard let clip = notification.object as? NSClipView,
                  let table = clip.documentView as? Table else { return }
            DispatchQueue.main.async { [weak self, weak table] in
                guard let self, let table, table.numberOfRows > 0 else { return }
                if model.following { table.scrollRowToVisible(table.numberOfRows - 1) }
                else if table.numberOfSelectedRows == 1 { table.scrollRowToVisible(table.selectedRow) }
            }
        }

        func menu(at index: Int) -> NSMenu? {
            guard model.rows.indices.contains(index) else { return nil }
            let id = model.rows[index].id
            return model.menu(model.selection.contains(id) ? model.selection : [id])
        }

        func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = WaylineTableRowView.make(in: tableView, theme: model.theme, phase: stripePhase)
            view.installMenu { [weak self, weak view, weak tableView] in
                guard let self, let view, let tableView else { return nil }
                return menu(at: tableView.row(for: view))
            }
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard model.rows.indices.contains(row) else { return nil }
            let id = NSUserInterfaceItemIdentifier("LogRow")
            let content = model.content(model.rows[row])
            if let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSHostingView<AnyView> {
                cell.rootView = content
                return cell
            }
            let cell = NSHostingView(rootView: content)
            cell.identifier = id
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { model.rows.indices.contains($0) ? model.rows[$0].id : nil })
            WaylineTableRowView.refresh(table, phase: stripePhase)
            if !ids.isEmpty { model.following = false }
            model.selection = ids
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.useWaylineScrollers()
        let table = Table()
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.rowHeight = theme.metrics.list.journal
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        let column = NSTableColumn(identifier: .init("Event"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.owner = context.coordinator
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        scroll.documentView = table
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.viewportChanged(_:)),
                                               name: NSView.frameDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? Table else { return }
        let coordinator = context.coordinator
        let old = coordinator.model
        let changed = old.theme !== theme || old.version != version || old.wrap != wrap || table.numberOfRows != rows.count
        coordinator.updating = true
        defer { coordinator.updating = false }
        coordinator.model = self
        if changed {
            // A live delta can evict a prefix and append a suffix. Only the last
            // surviving group can gain repeats. A filter or page change replaces all.
            if old.theme === theme, old.replacement == replacement, old.wrap == wrap,
               let first = rows.first, let drop = old.rows.firstIndex(where: { $0.id == first.id }),
               old.rows.count - drop <= rows.count {
                let kept = old.rows.count - drop
                coordinator.stripePhase = (coordinator.stripePhase + drop) % 2
                table.beginUpdates()
                if drop > 0 { table.removeRows(at: IndexSet(integersIn: 0..<drop), withAnimation: []) }
                if kept < rows.count {
                    table.insertRows(at: IndexSet(integersIn: kept..<rows.count), withAnimation: [])
                }
                table.endUpdates()
                if old.rows.last?.repeats.count != rows[kept - 1].repeats.count {
                    table.reloadData(forRowIndexes: IndexSet(integer: kept - 1), columnIndexes: IndexSet(integer: 0))
                }
            } else {
                coordinator.stripePhase = 0
                table.usesAutomaticRowHeights = wrap
                table.reloadData()
            }
        }
        if changed || Set(table.selectedRowIndexes.compactMap({ rows.indices.contains($0) ? rows[$0].id : nil })) != selection {
            var indexes = IndexSet()
            if !selection.isEmpty {
                for (index, row) in rows.enumerated() where selection.contains(row.id) {
                    indexes.insert(index)
                    if indexes.count == selection.count { break }
                }
            }
            if indexes != table.selectedRowIndexes { table.selectRowIndexes(indexes, byExtendingSelection: false) }
        }
        if changed || old.selection != selection { WaylineTableRowView.refresh(table, phase: coordinator.stripePhase) }
        if old.focusRequest != focusRequest { table.window?.makeFirstResponder(table) }
        if following && (changed || old.scrollRequest != scrollRequest), !rows.isEmpty {
            table.scrollRowToVisible(rows.count - 1)
        }
    }
}
