import SwiftUI
import WaylineBridgeMihomo

struct DNSQueryTable: NSViewRepresentable {
    @Environment(\.wayline) private var theme
    let rows: ArraySlice<DNSRecord>
    let selected: UUID?
    let jump: Int
    let width: CGFloat
    let select: (UUID) -> Void
    let scrolled: (Bool) -> Void

    private enum Field: Int, CaseIterable {
        case time, domain, type, source, duration, status

        var title: String {
            switch self {
            case .time: String(localized: "时间")
            case .domain: String(localized: "查询域名", table: "DNS")
            case .type: String(localized: "类型")
            case .source: String(localized: "解析来源", table: "DNS")
            case .duration: String(localized: "耗时")
            case .status: String(localized: "状态")
            }
        }
    }

    private final class Row: NSTableRowView {
        var accent = NSColor.controlAccentColor
        override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
        override func drawSelection(in dirtyRect: NSRect) {
            accent.withAlphaComponent(0.15).setFill()
            bounds.fill()
            accent.setFill()
            NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
        }
    }

    private final class Cell: NSTableCellView {
        let label = NSTextField(labelWithString: "")

        init(field: Field) {
            super.init(frame: .zero)
            label.lineBreakMode = .byTruncatingMiddle
            label.maximumNumberOfLines = 1
            switch field {
            case .time, .duration:
                label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
                if field == .duration { label.alignment = .right }
            case .domain: label.font = .systemFont(ofSize: 14, weight: .medium)
            case .status:
                let marker = NSImageView()
                addSubview(marker)
                imageView = marker
                marker.setAccessibilityElement(false)
            default: break
            }
            textField = label
            addSubview(label)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            let inset: CGFloat = imageView == nil ? 5 : 23
            imageView?.frame = NSRect(x: 6, y: floor(bounds.midY - 7), width: 14, height: 14)
            label.frame = NSRect(x: inset, y: floor(bounds.midY - 9), width: max(0, bounds.width - inset - 5), height: 18)
        }

        func configure(_ row: DNSRecord, field: Field, theme: WaylineTheme.Resolved) {
            let colors = theme.colors
            label.textColor = NSColor(field == .time ? colors.muted : colors.ink)
            switch field {
            case .time: label.stringValue = row.queryTime
            case .domain: label.stringValue = row.name
            case .type: label.stringValue = row.kind
            case .source: label.stringValue = row.sourceTitle
            case .duration: label.stringValue = "\(row.ms) ms"
            case .status:
                let status = row.queryStatus
                let success = status.tone == .success
                let symbol = success ? "circle.fill" : (status.tone == .info ? "bolt.fill" : status.tone.symbol)
                let color = NSColor(status.tone.color(colors))
                imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: success ? 8 : 12, weight: .medium))
                imageView?.contentTintColor = color
                label.stringValue = status.title
                if !success && !theme.increasedContrast { label.textColor = color }
            }
            toolTip = label.stringValue
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var model: DNSQueryTable
        var updating = false
        var atTop = true

        init(_ model: DNSQueryTable) { self.model = model }

        func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("Query")
            let view = tableView.makeView(withIdentifier: id, owner: self) as? Row ?? Row()
            view.identifier = id
            view.accent = NSColor(model.theme.colors.accent)
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let id = column?.identifier, let index = Int(id.rawValue), let field = Field(rawValue: index),
                  row >= 0, row < model.rows.count else { return nil }
            let cell = tableView.makeView(withIdentifier: id, owner: self) as? Cell ?? Cell(field: field)
            cell.identifier = id
            cell.configure(model.rows[model.rows.startIndex + row], field: field, theme: model.theme)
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
        table.rowHeight = theme.metrics.list.compact + 4
        table.gridStyleMask = .solidHorizontalGridLineMask
        table.allowsEmptySelection = false
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        for field in Field.allCases {
            let column = NSTableColumn(identifier: .init(String(field.rawValue)))
            column.title = field.title
            column.minWidth = 0
            table.addTableColumn(column)
        }
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        scroll.documentView = table
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.moved(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    private var widths: [CGFloat] {
        // Collapse secondary fields into the inspector before squeezing the domain.
        let time: CGFloat = width >= 487 ? 82 : 0
        let source: CGFloat = width >= 614 ? min(180, floor(width * 0.18)) : 0
        let duration: CGFloat = width >= 404 ? 82 : 0
        let type: CGFloat = width >= 310 ? 62 : 0
        let status: CGFloat = width >= 540 ? 112 : 102
        let domain = max(0, floor(width) - time - source - duration - type - status)
        return [time, domain, type, source, duration, status]
    }

    var header: some View {
        let sizes = widths
        return WaylineTableHeader(density: .regular) {
            HStack(spacing: 0) {
                ForEach(Field.allCases, id: \.rawValue) { field in
                    let size = sizes[field.rawValue]
                    if size > 0 {
                        Text(field.title)
                            .padding(.horizontal, 7)
                            .frame(width: size, alignment: field == .duration ? .trailing : .leading)
                    }
                }
            }
        }
    }

    private func sizeColumns(_ table: NSTableView) {
        for (column, size) in zip(table.tableColumns, widths) {
            if column.isHidden != (size == 0) { column.isHidden = size == 0 }
            if size > 0 && column.width != size { column.width = size }
        }
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        let old = coordinator.model
        coordinator.updating = true
        defer { coordinator.updating = false }
        coordinator.model = self
        sizeColumns(table)
        table.gridColor = NSColor(rows.isEmpty ? .clear : theme.colors.line.opacity(0.55))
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
