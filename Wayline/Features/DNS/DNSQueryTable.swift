import SwiftUI
import WaylineBridgeMihomo

struct DNSQueryTable: NSViewRepresentable {
    @Environment(\.wayline) private var theme
    let rows: ArraySlice<DNSRecord>
    let selected: UUID?
    let jump: Int
    let select: (UUID) -> Void
    let scrolled: (Bool) -> Void

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var model: DNSQueryTable
        var updating = false
        var atTop = true

        init(_ model: DNSQueryTable) { self.model = model }

        func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            WaylineTableRowView.make(in: tableView, theme: model.theme)
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard row >= 0, row < model.rows.count else { return nil }
            let id = NSUserInterfaceItemIdentifier("DNSQueryRow")
            let content = DNSQueryRow(record: model.rows[model.rows.startIndex + row])
            if let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSHostingView<DNSQueryRow> {
                cell.rootView = content
                return cell
            }
            let cell = NSHostingView(rootView: content)
            cell.identifier = id
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView,
                  (0..<model.rows.count).contains(table.selectedRow) else { return }
            model.select(model.rows[model.rows.startIndex + table.selectedRow].id)
        }

        @objc func moved(_ note: Notification) {
            guard !updating, let clip = note.object as? NSClipView else { return }
            let top = clip.bounds.minY <= 0
            guard top != atTop else { return }
            atTop = top
            model.scrolled(top)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.useWaylineScrollers()
        let table = NSTableView()
        table.style = .plain
        table.headerView = nil
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.rowHeight = theme.metrics.list.journal
        table.allowsEmptySelection = false
        let column = NSTableColumn(identifier: .init("Query"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        scroll.documentView = table
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.moved(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    var header: some View {
        WaylineTableHeader(density: .compact) {
            DNSQueryRow(record: nil)
        }
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        let old = coordinator.model
        coordinator.updating = true
        defer { coordinator.updating = false }
        coordinator.model = self
        let changed = old.rows.first?.id != rows.first?.id || old.rows.count != rows.count
        let reset = jump != old.jump
        // Queries arrive in completion order but expire by start time. An expiry
        // in the middle of the retained range needs a reload, not a tail removal.
        if old.theme !== theme || table.numberOfRows != old.rows.count {
            table.reloadData()
        } else if changed {
            if let first = old.rows.first, let index = rows.firstIndex(where: { $0.id == first.id }),
               rows[index...].elementsEqual(old.rows.prefix(rows.endIndex - index), by: { $0.id == $1.id }) {
                let kept = rows.endIndex - index
                table.beginUpdates()
                if kept < old.rows.count {
                    table.removeRows(at: IndexSet(integersIn: kept..<old.rows.count), withAnimation: [])
                }
                if index > rows.startIndex {
                    table.insertRows(at: IndexSet(integersIn: 0..<(index - rows.startIndex)), withAnimation: [])
                }
                table.endUpdates()
                WaylineTableRowView.refresh(table)
            } else {
                table.reloadData()
            }
        }
        if let selected, let index = rows.firstIndex(where: { $0.id == selected }) {
            let row = index - rows.startIndex
            if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        }
        if reset || (changed && coordinator.atTop) {
            if !rows.isEmpty { table.scrollRowToVisible(0) }
            coordinator.atTop = true
        }
    }
}

private struct DNSQueryRow: View {
    @Environment(\.wayline) private var theme
    let record: DNSRecord?

    var body: some View {
        GeometryReader { proxy in
            Group {
                let columns = DNSQueryColumns(row: record, width: proxy.size.width)
                if record == nil { columns } else { columns.font(theme.fonts.compactBody) }
            }
                .padding(.horizontal, theme.metrics.large)
                .frame(maxHeight: .infinity)
        }
        .frame(height: record == nil ? theme.metrics.list.compact : theme.metrics.list.journal)
    }
}

struct DNSQueryColumns: View {
    @Environment(\.wayline) private var theme
    let row: DNSRecord?
    // The overview always shows all six fields. The full table folds secondary fields into the inspector.
    var width: CGFloat = .infinity

    var body: some View {
        let domain = row?.name ?? String(localized: "查询域名", table: "DNS")
        let source = row?.sourceTitle ?? String(localized: "解析来源", table: "DNS")
        return HStack(spacing: theme.metrics.small) {
            if width >= 487 {
                Text(row?.queryTime ?? String(localized: "时间")).monospacedDigit().waylineColumn(.init(64))
            }
            Text(domain).truncationMode(.middle).help(domain).waylineColumn(.init())
            if width >= 310 {
                Text(row?.kind ?? String(localized: "类型")).waylineColumn(.init(48))
            }
            if width >= 614 {
                let sourceWidth: CGFloat = width.isInfinite ? 80 : min(166, floor(width * 0.18))
                Text(source).truncationMode(.middle).help(source).waylineColumn(.init(sourceWidth))
            }
            if width >= 404 {
                Text(row.map { "\($0.ms) ms" } ?? String(localized: "耗时")).waylineNumberColumn(66)
            }
            Group {
                if let row {
                    let status = row.queryStatus
                    WaylineStatusBadge(status, style: .inline,
                                       marker: status.tone == .success ? .dot : status.tone == .info ? .icon("bolt.fill") : .symbol)
                        .help(status.title)
                } else {
                    Text("状态")
                }
            }.waylineColumn(.init(86))
        }.lineLimit(1)
    }
}
