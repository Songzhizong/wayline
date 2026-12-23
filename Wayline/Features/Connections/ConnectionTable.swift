import SwiftUI
import WaylineDomain

struct ConnectionRow: Identifiable {
    let item: Connection
    let elapsed: Int
    var children: [Self]?
    var id: String { children == nil ? item.id.uuidString : "app:" + item.process.key }
    var app: String { item.process.label }
    var down: Int { children?.reduce(0) { $0 + $1.down } ?? item.down }
    var up: Int { children?.reduce(0) { $0 + $1.up } ?? item.up }
    var received: Int { children?.reduce(0) { $0 + $1.received } ?? item.downloaded }
    var sent: Int { children?.reduce(0) { $0 + $1.sent } ?? item.uploaded }
    var downloadValue: Int { item.ended == nil ? down : received }
    var uploadValue: Int { item.ended == nil ? up : sent }
    var duration: String {
        elapsed < 3600 ? String(format: "%02d:%02d", elapsed / 60, elapsed % 60)
            : String(format: "%d:%02d:%02d", elapsed / 3600, elapsed / 60 % 60, elapsed % 60)
    }

    init(_ item: Connection, date: Date) {
        self.item = item
        elapsed = max(0, Int((item.ended ?? date).timeIntervalSince(item.started)))
    }

    static func groups(_ rows: [Self]) -> [Self] {
        let buckets = Dictionary(grouping: rows, by: { $0.item.process.key })
        var seen = Set<String>()
        return rows.compactMap { row in
            let key = row.item.process.key
            guard seen.insert(key).inserted else { return nil }
            var group = row
            group.children = buckets[key]
            return group
        }
    }

    static func bytes(_ n: Int) -> String {
        n == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .decimal)
    }
    static func rate(_ n: Int) -> String {
        if n < 1000 { return "\(n) B/s" }
        if n < 1_000_000 { return "\(n / 1000) KB/s" }
        return String(format: "%.1f MB/s", Double(n) / 1_000_000)
    }
}

struct ConnectionIcon: View {
    let process: Connection.Process
    let size: CGFloat
    private static let icons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    private var icon: NSImage? {
        guard let key = process.bundle ?? process.bundleID else { return nil }
        if let cached = Self.icons.object(forKey: key as NSString) { return cached }
        // Prefer the exact installation that owned the connection, including nonstandard paths.
        let path = process.bundle.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            ?? process.bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path }
        guard let path else { return nil }
        let image = NSWorkspace.shared.icon(forFile: path)
        Self.icons.setObject(image, forKey: key as NSString)
        return image
    }

    var body: some View {
        Group {
            if let icon { Image(nsImage: icon).resizable() }
            else if process.isCore {
                Image(systemName: "cpu").resizable().scaledToFit().padding(3).foregroundStyle(.secondary)
            } else {
                Image(systemName: process.name == nil ? "questionmark.app" : process.app == nil ? "terminal" : "square.grid.2x2.fill")
                    .resizable().scaledToFit().padding(3).foregroundStyle(.secondary)
            }
        }.frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

extension Connection {
    var statusBadge: WaylineStatus {
        .init(status, failure != nil ? .error : ended == nil ? .success : .neutral)
    }
}

extension Connection.Result {
    var localizedTitle: String {
        switch self {
        case .proxy: String(localized: "connection.result.proxy", defaultValue: "Proxied", table: "Connections")
        case .reject: String(localized: "connection.result.reject", defaultValue: "Rejected", table: "Connections")
        default: NSLocalizedString(rawValue, comment: "")
        }
    }

    var outboundTitle: String {
        switch self {
        case .proxy: String(localized: "connection.outbound.proxy", defaultValue: "Proxy outbound", table: "Connections")
        case .direct: String(localized: "connection.outbound.direct", defaultValue: "Direct outbound", table: "Connections")
        case .reject: String(localized: "connection.outbound.reject", defaultValue: "Rejected outbound", table: "Connections")
        case .unknown: String(localized: "connection.outbound.unknown", defaultValue: "Unknown outbound", table: "Connections")
        }
    }

    var routeTone: WaylineStatusTone {
        switch self {
        case .proxy: .info
        case .direct: .success
        case .reject: .error
        case .unknown: .neutral
        }
    }

    func color(_ theme: WaylineTheme.Resolved) -> Color { routeTone.color(theme.colors) }
}

struct ConnectionTable: View {
    @Environment(\.wayline) private var theme
    let rows: [ConnectionRow]
    let grouped: Bool
    let layout: ConnectionTableLayout
    let split: Bool
    @Binding var selection: Set<String>
    @Binding var order: [KeyPathComparator<ConnectionRow>]
    @SceneStorage("Wayline.connections.columns") private var columns = TableColumnCustomization<ConnectionRow>()
    private typealias Row = ConnectionRow

    // The native table changes the selection background as keyboard focus moves.
    // Inherit its text color for selected cells in both active and inactive windows.
    @ViewBuilder private func tinted<Cell: View>(_ row: Row, _ color: Color, @ViewBuilder cell: () -> Cell) -> some View {
        if selection.contains(row.id) { cell() }
        else { cell().foregroundStyle(color) }
    }

    var body: some View {
        Table(grouped ? Row.groups(rows) : rows, children: \.children, selection: $selection,
              sortOrder: $order, columnCustomization: $columns) {
            TableColumn("应用", value: \.app) { row in
                HStack(spacing: 6) {
                    ConnectionIcon(process: row.item.process, size: 22)
                    Text(row.app).fontWeight(.medium)
                }.help(row.item.process.path ?? row.app)
                    .background { ConnectionTableAnchor(layout: layout) }
            }.width(min: 102, ideal: 124).customizationID("application")
            TableColumn("目标地址", value: \.item.target) { row in
                if let children = row.children { Text("\(children.count) 个连接", tableName: "Connections").foregroundStyle(.secondary) }
                else { Text(row.item.target).truncationMode(.middle).help(row.item.target) }
            }.width(min: 142, ideal: 216).customizationID("target")
            TableColumn("命中规则", value: \.item.rule) { row in
                if row.children == nil {
                    let personal = row.item.origin == .personal
                    tinted(row, personal ? theme.colors.indigo : theme.colors.ink) {
                        HStack(spacing: 4) {
                            if personal { Image(systemName: "person") }
                            Text(row.item.rule)
                        }
                    }.help(row.item.origin.localizedTitle + " · " + row.item.rule)
                }
            }.width(min: 76, ideal: 96).customizationID("rule")
            TableColumn("出口", value: \.item.exit.name) { row in
                if row.children == nil {
                    tinted(row, row.item.exit.result.color(theme)) {
                        MemberLabel(row.item.exit.name, region: row.item.exit.region)
                    }.help(row.item.exit.name)
                }
            }.width(min: 72, ideal: 94).customizationID("exit")
            TableColumn("下载", value: \.downloadValue) { row in
                Text(row.item.ended == nil ? Row.rate(row.down) : Row.bytes(row.received)).waylineNumberColumn()
            }.width(min: 75, ideal: 86).customizationID("download")
            TableColumn(String(localized: "时长", table: "Connections"), value: \.elapsed) { row in
                if row.children == nil { Text(row.duration).waylineNumberColumn() }
            }.width(min: 54, ideal: 60).customizationID("duration")
            extra
        }
        .onChange(of: split, initial: true) { layout.setSplit(split) }
        .scrollContentBackground(.hidden)
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .font(theme.fonts.compactBody.monospacedDigit()).lineLimit(1)
    }

    @TableColumnBuilder<Row, KeyPathComparator<Row>>
    private var extra: some TableColumnContent<Row, KeyPathComparator<Row>> {
        TableColumn("上传", value: \.uploadValue) { Text($0.item.ended == nil ? Row.rate($0.up) : Row.bytes($0.sent)).waylineNumberColumn() }.customizationID("up").defaultVisibility(.hidden)
        TableColumn("入站", value: \.item.inbound) { if $0.children == nil { Text($0.item.inbound) } }.customizationID("inbound").defaultVisibility(.hidden)
        TableColumn("协议", value: \.item.transport) { if $0.children == nil { Text($0.item.transport) } }.customizationID("protocol").defaultVisibility(.hidden)
        TableColumn(String(localized: "进程", table: "Connections")) { if $0.children == nil { Text($0.item.process.name ?? String(localized: "未知")) } }.customizationID("process").defaultVisibility(.hidden)
        TableColumn("PID") { if $0.children == nil { Text($0.item.process.pid.map(String.init) ?? String(localized: "未知")).waylineNumberColumn() } }.customizationID("pid").defaultVisibility(.hidden)
        TableColumn("目标 IP") { if $0.children == nil { Text($0.item.ip ?? String(localized: "未知")) } }.customizationID("ip").defaultVisibility(.hidden)
        TableColumn(String(localized: "规则来源", table: "Connections"), value: \.item.origin.localizedTitle) { if $0.children == nil { Text($0.item.origin.localizedTitle) } }.customizationID("source").defaultVisibility(.hidden)
        TableColumn("策略组") { if $0.children == nil { Text($0.item.exit.group ?? "—") } }.customizationID("group").defaultVisibility(.hidden)
        totals
    }

    @TableColumnBuilder<Row, KeyPathComparator<Row>>
    private var totals: some TableColumnContent<Row, KeyPathComparator<Row>> {
        TableColumn(String(localized: "累计上传", table: "Connections"), value: \.sent) { Text(Row.bytes($0.sent)) }.customizationID("sent").defaultVisibility(.hidden)
        TableColumn(String(localized: "累计下载", table: "Connections"), value: \.received) { Text(Row.bytes($0.received)) }.customizationID("received").defaultVisibility(.hidden)
        TableColumn(String(localized: "建立时间", table: "Connections"), value: \.item.started) { if $0.children == nil { Text($0.item.started, style: .time) } }.customizationID("start").defaultVisibility(.hidden)
        TableColumn(String(localized: "出站接口", table: "Connections")) { if $0.children == nil { Text($0.item.interface ?? String(localized: "未知")) } }.customizationID("interface").defaultVisibility(.hidden)
        TableColumn("状态", value: \.item.status) { row in
            if row.children == nil {
                if selection.contains(row.id) { Text(row.item.status) }
                else { WaylineStatusBadge(row.item.statusBadge, style: .text) }
            }
        }.customizationID("status").defaultVisibility(.hidden)
    }
}
