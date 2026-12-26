import SwiftUI
import WaylineBridgeMihomo

struct DNSQueryFilter: Hashable {
    let text, kind, source: String
    let errorsOnly: Bool

    static func recent(in records: [DNSRecord], errorsOnly: Bool) -> [DNSRecord] {
        Array(records.lazy.filter { !errorsOnly || isError($0) }.prefix(6))
    }

    private static func isError(_ record: DNSRecord) -> Bool {
        !record.status.hasPrefix("NOERROR")
    }

    func apply(to records: [DNSRecord]) -> [DNSRecord] {
        guard !text.isEmpty || !kind.isEmpty || !source.isEmpty || errorsOnly else { return records }
        return records.filter { row in
            (kind.isEmpty || row.kind == kind) && (source.isEmpty || row.sourceTitle == source) &&
            (!errorsOnly || Self.isError(row)) &&
            (text.isEmpty || row.name.localizedCaseInsensitiveContains(text) ||
             row.address.localizedCaseInsensitiveContains(text) || row.sourceTitle.localizedCaseInsensitiveContains(text) ||
             row.ruleTitle.localizedCaseInsensitiveContains(text))
        }
    }
}

extension DNSPage {
    var queries: some View {
        let records = model.hasStatistics ? (paused ?? model.currentRecords) : []
        let criteria = DNSQueryFilter(text: query, kind: filter, source: querySource, errorsOnly: extra)
        let rows = criteria.apply(to: records)
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: m.medium) {
                dnsNotices
                queryToolbar(records)
            }
            .padding(.horizontal, m.large).padding(.vertical, m.medium)
            theme.listDivider
            DNSQueryResults(rows: rows, available: model.hasStatistics, paused: paused != nil,
                            showDetails: showsQueryDetails, selection: requestedQuery) {
                emptyTable(hasData: !records.isEmpty)
            } details: { record in
                queryDetails(record)
            }
            .id(criteria)
            .onAppear { requestedQuery = nil }
            .onChange(of: model.currentRecords.isEmpty) { _, empty in
                if empty { paused = nil }
            }
            .background(c.card.opacity(0.76))
        }
        .frame(minWidth: 0, minHeight: 0)
    }

    private func queryToolbar(_ records: [DNSRecord]) -> some View {
        let sources = Set(records.lazy.map(\.sourceTitle)).union([querySource]).subtracting([""]).sorted()
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: m.small))
                             : AnyLayout(HStackLayout(spacing: m.small))
        return layout {
            HStack(spacing: m.small) {
                searchField(String(localized: "搜索域名、IP 或来源", table: "DNS")).disabled(model.unavailableStatistics)
                if compact { queryActions(empty: records.isEmpty) }
            }
            HStack(spacing: m.small) {
                filterPicker(String(localized: "全部类型"), ["A","AAAA","HTTPS","CNAME","TXT","MX","PTR"])
                let all = String(localized: "全部来源")
                WaylinePicker(title: all, selection: $querySource, choices: [("", all)] + sources.map { ($0, $0) }, style: .compact)
                    .frame(width: 152)
                Toggle(String(localized: "仅异常", table: "DNS"), isOn: $extra).waylineCheckbox(.compact)
            }.disabled(model.unavailableStatistics).fixedSize()
            if !compact { queryActions(empty: records.isEmpty) }
        }
    }

    private func queryActions(empty: Bool) -> some View {
        let recording = model.recording && model.hasStatistics
        let pause = paused == nil ? String(localized: "暂停显示", table: "DNS") : String(localized: "继续显示", table: "DNS")
        let toggle = showsQueryDetails ? String(localized: "隐藏查询详情", table: "DNS") : String(localized: "显示查询详情", table: "DNS")
        return HStack(spacing: m.small) {
            Divider().frame(height: 20)
            Button { panel = .advanced("缓存与记录") } label: {
                HStack(spacing: 5) {
                    WaylineStatusDot(recording ? .success : .neutral)
                    Text(recording ? String(localized: "记录中", table: "DNS") : String(localized: "缓存与记录"))
                        .foregroundStyle(c.ink)
                }
            }.buttonStyle(.waylineGhost)
            Button(pause, systemImage: paused == nil ? "pause.circle" : "play.circle") {
                paused = paused == nil ? model.currentRecords : nil
            }.buttonStyle(.waylineIcon).help(pause).disabled(!recording)
            Button(String(localized: "清空查询记录", table: "DNS"), systemImage: "trash") {
                paused = nil
                model.erase()
            }.buttonStyle(.waylineIcon).help(String(localized: "清空查询记录", table: "DNS")).disabled(empty || !model.canManageStatistics)
            Button(toggle, systemImage: "sidebar.right") { showsQueryDetails.toggle() }
                .buttonStyle(.waylineIcon).help(toggle).disabled(empty)
                .keyboardShortcut("i", modifiers: [.option, .command])
        }.fixedSize()
    }

    private func queryDetails(_ record: DNSRecord) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("查询详情", tableName: "DNS").font(f.label)
                Spacer()
                Button(String(localized: "隐藏查询详情", table: "DNS"), systemImage: "xmark") { showsQueryDetails = false }
                    .buttonStyle(.waylineIcon).controlSize(.small)
            }.padding(.horizontal, m.large).padding(.top, m.small)
            WaylineScrollView {
                VStack(alignment: .leading, spacing: m.medium) {
                    queryValue(record.name, copy: String(localized: "复制域名", table: "DNS"))
                    HStack {
                        WaylineStatusBadge(record.queryStatus, style: .inline, marker: .symbol)
                        if record.status == "NOERROR" {
                            Text(verbatim: record.status).foregroundStyle(c.muted)
                        }
                    }
                    theme.listDivider
                    if let failure = record.failureTitle {
                        WaylineInfoRow(String(localized: "失败原因", table: "DNS"), value: failure, column: 100)
                    }
                    Text("解析路径", tableName: "DNS").font(f.label)
                    WaylineInfoRow(String(localized: "命中策略", table: "DNS"), value: record.ruleTitle.isEmpty ? "—" : record.ruleTitle, column: 100)
                    WaylineInfoRow(record.sourceLabel, value: record.sourceTitle.isEmpty ? "—" : record.sourceTitle, column: 100)
                    WaylineInfoRow(String(localized: "解析协议", table: "DNS"), value: record.transport.isEmpty ? "—" : record.transport, column: 100)
                    WaylineInfoRow(String(localized: "查询出口", table: "DNS"), value: record.routeTitle, column: 100)
                    theme.listDivider
                    Text("返回地址", tableName: "DNS").font(f.label)
                    if record.address.isEmpty {
                        Text("无地址记录", tableName: "DNS").foregroundStyle(c.muted)
                    } else {
                        queryValue(record.address, copy: String(localized: "复制地址", table: "DNS")).monospaced()
                    }
                    WaylineInfoRow("TTL", value: String(localized: "\(record.ttl) 秒", table: "DNS"))
                    theme.listDivider
                    Text("查询信息", tableName: "DNS").font(f.label)
                    WaylineInfoRow(String(localized: "时间"), value: record.queryTime, column: 100)
                    WaylineInfoRow(String(localized: "类型"), value: record.kind, column: 100)
                    WaylineInfoRow(String(localized: "耗时"), value: "\(record.ms) ms", column: 100)
                }
                .textSelection(.enabled).padding(m.large)
            }.id(record.id)
            if !model.readOnly {
                VStack(spacing: m.small) {
                    Button { diagnose(record.name) } label: {
                        Label(String(localized: "诊断此域名", table: "DNS"), systemImage: "waveform.path.ecg")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.waylineGhost).background(c.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: m.buttonRadius))
                    Button { panel = .rule(newRule(record.name)) } label: {
                        Label(String(localized: "创建分域规则", table: "DNS"), systemImage: "plus")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.waylineSecondary)
                }.controlSize(.regular).padding(m.large)
            }
        }
    }

    private func queryValue(_ value: String, copy: String) -> some View {
        HStack(alignment: .top, spacing: m.small) {
            Text(verbatim: value).font(f.cardTitle).fixedSize(horizontal: false, vertical: true)
            WaylineCopyButton(title: copy) { value }.buttonStyle(.waylineIcon).controlSize(.small)
        }
    }
}

private struct DNSQueryResults<Empty: View, Details: View>: View {
    @Environment(\.wayline) private var theme
    let rows: [DNSRecord]
    let available, paused, showDetails: Bool
    @ViewState var selection: UUID?
    @ViewBuilder let empty: () -> Empty
    @ViewBuilder let details: (DNSRecord) -> Details
    @ViewState private var anchor: UUID?
    @ViewState private var jump = 0

    var body: some View {
        // Keep the first displayed ID while reading history. Only the live buffer owns
        // records, so expiry and rollover still remove rows from the displayed tail.
        let pending = anchor.flatMap { id in rows.firstIndex { $0.id == id } } ?? 0
        let displayed = rows.dropFirst(pending)
        let active = selection.flatMap { id in displayed.first { $0.id == id } } ?? displayed.first
        GeometryReader { proxy in
            let inspector = showDetails && active != nil ? min(344, max(248, floor(proxy.size.width * 0.31))) : 0
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    let table = DNSQueryTable(rows: displayed, selected: active?.id, jump: jump,
                                              width: proxy.size.width - inspector, select: { selection = $0 }) { top in
                        if top && pending == 0 { anchor = nil }
                        if !top && anchor == nil { anchor = displayed.first?.id }
                    }
                    table.header
                    table.overlay {
                        if displayed.isEmpty { empty().padding(.horizontal, theme.metrics.medium) }
                    }
                    theme.listDivider
                    HStack(spacing: theme.metrics.small) {
                        if available { Text("共 \(rows.count) 条", tableName: "DNS").monospacedDigit() }
                        Spacer(minLength: 0)
                        if pending > 0 {
                            Button { latest() } label: {
                                Label(String(localized: "\(pending) 条新记录", table: "DNS"), systemImage: "arrow.up")
                                    .padding(.horizontal, theme.metrics.small)
                            }.buttonStyle(.waylineGhost).controlSize(.small)
                                .keyboardShortcut(.upArrow, modifiers: .command)
                                .background(theme.colors.accent.opacity(0.12), in: Capsule())
                        }
                        Spacer(minLength: 0)
                        if paused { Text("已暂停显示", tableName: "DNS") }
                        else if pending == 0 || proxy.size.width - inspector > 450 {
                            Text("仅保存在内存中", tableName: "DNS")
                        }
                    }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                        .padding(.horizontal, theme.metrics.medium).frame(minHeight: theme.metrics.list.regular)
                }
                if let active, showDetails {
                    details(active).frame(width: inspector).overlay(alignment: .leading) { Divider() }
                }
            }
        }
        .onChange(of: paused) { _, stopped in if !stopped { latest() } }
        .onChange(of: rows.first?.id) { _, first in
            if anchor != nil && pending == 0 && anchor != first { latest() }
        }
    }

    private func latest() {
        anchor = nil
        selection = nil
        jump += 1
    }
}
