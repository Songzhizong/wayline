import SwiftUI
import WaylineDomain
import WaylineApplication

struct ConnectionRow: Identifiable {
    let item: Connection
    let elapsed: Int
    var children: [Self]?
    var groupID: String { "source:" + item.sourceKey }
    var id: String { children == nil ? item.id.uuidString : groupID }
    var source: String { item.sourceLabel }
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

    static func groups(_ rows: [Self], preservingOrder: Bool) -> [Self] {
        let buckets = Dictionary(grouping: rows, by: { $0.groupID })
        var seen = Set<String>()
        let groups: [Self] = rows.compactMap { row in
            let key = row.groupID
            guard seen.insert(key).inserted else { return nil }
            var group = row
            group.children = buckets[key]
            return group
        }
        // New flows arrive first. Keep other sources in place unless the user chose a sort.
        if preservingOrder { return groups }
        return groups.sorted {
            let comparison = $0.source.localizedStandardCompare($1.source)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
    }

    static func countLabel(_ count: Int) -> String {
        count == 1 ? String(localized: "1 个连接", table: "Connections")
            : String(localized: "\(count) 个连接", table: "Connections")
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

extension Connection.Source.Kind {
    var title: String {
        switch self {
        case .lan: String(localized: "局域网", table: "Connections")
        case .local: String(localized: "本机")
        case .core: String(localized: "内核内部")
        case .unknown: String(localized: "来源未知", table: "Connections")
        }
    }
}

struct ConnectionSourceIcon: View {
    let item: Connection
    let size: CGFloat

    var body: some View {
        if item.source.kind == .lan {
            LANSourceIcon(size: size)
        } else {
            ConnectionIcon(process: item.process, size: size)
        }
    }
}

struct LANSourceIcon: View {
    let size: CGFloat

    var body: some View {
        // Three linked displays represent the LAN without implying a device type.
        Path { path in
            for origin in [CGPoint(x: 7, y: 2), CGPoint(x: 1, y: 15), CGPoint(x: 13, y: 15)] {
                path.addRoundedRect(in: CGRect(origin: origin, size: CGSize(width: 10, height: 7)),
                                    cornerSize: CGSize(width: 1, height: 1))
            }
            path.move(to: CGPoint(x: 12, y: 9))
            path.addLine(to: CGPoint(x: 12, y: 12))
            path.addLines([CGPoint(x: 6, y: 15), CGPoint(x: 6, y: 12),
                           CGPoint(x: 18, y: 12), CGPoint(x: 18, y: 15)])
        }
        .stroke(.tint, style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
        .frame(width: 24, height: 24).scaleEffect(size / 24)
        .frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct ConnectionIcon: View {
    let process: Connection.Process
    let size: CGFloat
    private static let icons: NSCache<NSString, ApplicationIconArtwork> = {
        let cache = NSCache<NSString, ApplicationIconArtwork>()
        cache.countLimit = 128
        return cache
    }()

    private var icon: ApplicationIconArtwork? {
        guard let key = process.bundle ?? process.bundleID else { return nil }
        if let cached = Self.icons.object(forKey: key as NSString) { return cached }
        // Prefer the exact installation that owned the connection, including nonstandard paths.
        let path = process.bundle.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            ?? process.bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path }
        guard let path else { return nil }
        let image = ApplicationIconArtwork(NSWorkspace.shared.icon(forFile: path))
        Self.icons.setObject(image, forKey: key as NSString)
        return image
    }

    var body: some View {
        Group {
            if let icon { icon.view(size: size) }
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
    let detailed: Bool
    let history: Bool
    let layout: ConnectionTableLayout
    let split: Bool
    @Binding var selection: Set<String>
    @Binding var order: [KeyPathComparator<ConnectionRow>]
    @SceneStorage("Wayline.connections.columns") private var columns = TableColumnCustomization<ConnectionRow>()
    @Binding var expanded: Set<String>
    private typealias Row = ConnectionRow

    var rowMenu: ((Set<String>) -> NSMenu)?

    private func tinted<Cell: View>(_ color: Color, @ViewBuilder cell: () -> Cell) -> some View {
        cell().foregroundStyle(color)
    }

    private var trafficTitle: String {
        guard detailed else { return String(localized: "下载") }
        return history ? String(localized: "流量", table: "Connections") : String(localized: "速率", table: "Connections")
    }

    private func caption(_ text: String) -> some View {
        tinted(theme.colors.muted) {
            Text(verbatim: text).font(theme.fonts.caption).truncationMode(.middle)
        }
    }

    private func source(_ row: Row) -> some View {
        let group = row.children != nil
        let size: CGFloat = detailed ? (group ? 24 : grouped ? 20 : 26) : 22
        return HStack(spacing: detailed ? 8 : 6) {
            ConnectionSourceIcon(item: row.item, size: size)
            if let children = row.children {
                let count = ConnectionRow.countLabel(children.count)
                let name = Text(verbatim: row.source).fontWeight(.semibold).truncationMode(.middle)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        name
                        caption(count)
                    }
                    HStack(spacing: 5) {
                        name
                        caption(String(children.count)).fixedSize().accessibilityLabel(count)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.source).fontWeight(.medium).truncationMode(.middle)
                    if detailed {
                        if row.item.source.kind == .lan || (row.item.source.kind == .local && row.item.process.name == nil) {
                            caption(row.item.source.kind.title)
                        } else if let name = row.item.process.name, !name.isEmpty, name != row.source {
                            caption(name)
                        }
                    }
                }
            }
        }
        // AppKit adds 4 pt above and below the cell in the inset table.
        .frame(minHeight: detailed && grouped && !group ? 42 : nil)
        .help(row.item.source.kind == .lan ? row.item.source.kind.title + " · " + row.source : row.item.process.path ?? row.source)
        .background {
            ConnectionTableAnchor(layout: layout)
            WaylineRowSelection.SelectionAnchor(accent: theme.colors.accent, joinsAbove: false, joinsBelow: false,
                menu: rowMenu.map { make in { make(selection.contains(row.id) ? selection : [row.id]) } },
                nativeBackground: theme)
        }
    }

    @ViewBuilder private func target(_ row: Row) -> some View {
        if row.children == nil {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.item.target).truncationMode(.middle)
                if detailed { caption(row.item.inbound + " · " + row.item.transport) }
            }.help(row.item.target)
        }
    }

    @ViewBuilder private func rule(_ row: Row) -> some View {
        if let children = row.children {
            if detailed {
                let count = children.count { $0.item.origin == .personal }
                if count > 0 { Text("分流规则 \(count)", tableName: "Connections") }
            }
        } else {
            let item = row.item
            let personal = item.origin == .personal
            VStack(alignment: .leading, spacing: 2) {
                tinted(personal ? theme.colors.indigo : theme.colors.ink) {
                    HStack(spacing: 4) {
                        if personal { Image(systemName: "person").accessibilityHidden(true) }
                        Text(verbatim: detailed ? item.ruleTitle : item.rule).truncationMode(.middle)
                    }
                }
                if detailed {
                    let detail = item.ruleValue ?? item.origin.localizedTitle
                    if detail != item.ruleTitle { caption(detail) }
                }
            }.help([item.origin.localizedTitle, item.rule, item.ruleValue].compactMap { $0 }.joined(separator: " · "))
        }
    }

    @ViewBuilder private func outlet(_ row: Row) -> some View {
        if let children = row.children {
            if detailed {
                let counts = children.reduce(into: [Connection.Result:Int]()) { $0[$1.item.exit.result, default: 0] += 1 }
                let parts = Connection.Result.allCases.compactMap { result in
                    counts[result].map { result.localizedTitle + " " + String($0) }
                }
                let summary = parts.joined(separator: " · ")
                ViewThatFits(in: .horizontal) {
                    Text(summary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(parts.first ?? "")
                        if parts.count > 1 { caption(parts.dropFirst().joined(separator: " · ")) }
                    }
                }.help(summary)
            }
        } else {
            let item = row.item
            let exit = item.exit
            let label = exit.result == .unknown ? exit.result.localizedTitle : exit.name
            let subtitle = exit.group ?? (item.relayPaths.count == 1 ? item.relayPaths.first?.chain : nil)
                ?? (item.origin == .personal ? String(localized: "指定出口", table: "Connections") : nil)
            HStack(spacing: 5) {
                if detailed {
                    WaylineStatusDot(exit.result.routeTone, size: .compact)
                        .accessibilityHidden(true)
                }
                if detailed && exit.result != .proxy {
                    Text(exit.result.localizedTitle)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        let member = tinted(exit.result.color(theme)) {
                            MemberLabel(label, region: exit.region)
                        }
                        if detailed {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 5) {
                                    Text(exit.result.localizedTitle)
                                    member
                                }
                                member
                            }
                            if let subtitle, subtitle != label { caption(subtitle) }
                        } else {
                            member
                        }
                    }
                }
            }.help([label, subtitle].compactMap { $0 }.joined(separator: " · "))
        }
    }

    @ViewBuilder private func traffic(_ row: Row) -> some View {
        let down = row.downloadValue
        let download = history ? Row.bytes(down) : Row.rate(down)
        if detailed {
            let up = row.uploadValue
            let upload = history ? Row.bytes(up) : Row.rate(up)
            VStack(alignment: .trailing, spacing: 2) {
                tinted(down == 0 ? theme.colors.muted : theme.colors.accent) { Text("↓ " + download) }
                tinted(up == 0 ? theme.colors.muted : theme.colors.success) { Text("↑ " + upload) }
            }.waylineNumberColumn()
        } else {
            tinted(down == 0 ? theme.colors.muted : theme.colors.ink) { Text(download) }.waylineNumberColumn()
        }
    }

    private func expansion(_ id: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) }, set: { open in
            if open { expanded.insert(id) } else { expanded.remove(id) }
        })
    }

    var body: some View {
        Table(of: Row.self, selection: $selection, sortOrder: $order, columnCustomization: $columns) {
            TableColumn("来源", value: \.source, content: source)
                .width(min: 102, ideal: 124).customizationID("application")
            TableColumn("目标地址", value: \.item.target, content: target)
                .width(min: 112, ideal: 216).customizationID("target")
            TableColumn("命中规则", value: \.item.rule, content: rule)
                .width(min: 76, ideal: 96).customizationID("rule")
            TableColumn("出口", value: \.item.exit.name, content: outlet)
                .width(min: 72, ideal: 94).customizationID("exit")
            TableColumn(trafficTitle, value: \.downloadValue, content: traffic)
                .width(min: 75, ideal: 86).customizationID("download")
            TableColumn(String(localized: "时长", table: "Connections"), value: \.elapsed) { row in
                if row.children == nil {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(row.duration)
                        if detailed {
                            caption(row.item.started.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second()))
                        }
                    }.waylineNumberColumn()
                }
            }.width(min: 54, ideal: 60).customizationID("duration")
            extra
        } rows: {
            if grouped {
                ForEach(Row.groups(rows, preservingOrder: !order.isEmpty)) { group in
                    DisclosureTableRow(group, isExpanded: expansion(group.id)) {
                        ForEach(group.children ?? []) { TableRow($0) }
                    }
                }
            } else {
                ForEach(rows) { TableRow($0) }
            }
        }
        // The outline caches measured heights, including rows currently offscreen.
        // Recreate it only on density changes, keeping disclosure and selection above it.
        .id(detailed)
        .onChange(of: ConnectionTableLayout.Mode(split: split, detailed: detailed), initial: true) { _, mode in
            layout.setMode(mode)
        }
        .onChange(of: expanded) { previous, current in
            // SwiftUI can retain hidden children in the selection after a programmatic collapse.
            let closed = previous.subtracting(current)
            if !closed.isEmpty && !selection.isEmpty {
                selection.subtract(rows.lazy.filter { closed.contains($0.groupID) }.map(\.id))
            }
        }
        .scrollContentBackground(.hidden)
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        // The native disclosure button uses the table's minimum row height, including cell padding.
        .environment(\.defaultMinListRowHeight, detailed ? (grouped ? 44 : 50) : 30)
        .font(theme.fonts.compactBody.monospacedDigit()).lineLimit(1)
    }

    @TableColumnBuilder<Row, KeyPathComparator<Row>>
    private var extra: some TableColumnContent<Row, KeyPathComparator<Row>> {
        TableColumn("上传", value: \.uploadValue) { row in
            let up = row.uploadValue
            tinted(up == 0 ? theme.colors.muted : theme.colors.ink) {
                Text(history ? Row.bytes(up) : Row.rate(up))
            }.waylineNumberColumn()
        }.customizationID("up").defaultVisibility(.hidden)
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
                WaylineStatusBadge(row.item.statusBadge, style: .text)
            }
        }.customizationID("status").defaultVisibility(.hidden)
    }
}
