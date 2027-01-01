import SwiftUI
import WaylineRuntimeAPI

struct DialFilter {
    var query = ""
    var retried: Bool?

    func matching(_ issues: [DialIssue]) -> [DialIssue] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return issues }
        return issues.filter {
            $0.source.localizedStandardContains(term) || $0.target.localizedStandardContains(term)
                || $0.outlet?.localizedStandardContains(term) == true
        }
    }
}

struct DialControls: View {
    let matches: [DialIssue]
    @Binding var filter: DialFilter
    let focus: FocusState<Bool>.Binding

    var body: some View {
        let successes = matches.count(where: \.retried)
        func title(_ retried: Bool?) -> String {
            switch retried {
            case nil: String(localized: "全部 \(matches.count)", table: "Connections")
            case false: String(localized: "异常 \(matches.count - successes)", table: "Connections")
            case true: String(localized: "重试成功 \(successes)", table: "Connections")
            }
        }
        return HStack(spacing: 12) {
            WaylineSegments(title: String(localized: "拨号结果", table: "Connections"),
                            values: [nil, false, true], selection: $filter.retried, label: title) { retried in
                HStack(spacing: 4) {
                    if let retried { WaylineStatusDot(retried ? .success : .warning, outlined: true).accessibilityHidden(true) }
                    Text(title(retried)).monospacedDigit()
                }
            }.controlSize(.small).frame(width: 306)
            Spacer(minLength: 0)
            WaylineSearchField(title: String(localized: "搜索来源、目标或出口", table: "Connections"), query: $filter.query, focus: focus)
                .frame(maxWidth: 540)
        }
    }
}

struct DialIssues: View {
    @Environment(\.wayline) private var theme
    @Environment(\.waylineNotify) private var notify
    let rows: [DialIssue]
    let empty: Bool
    @Binding var filter: DialFilter
    @Binding var selection: UInt64?
    @Binding var inspector: Bool
    let detailed: Bool
    let paused: Bool
    let navigate: (Destination) -> Void
    @ViewState private var order = [KeyPathComparator<DialIssue>(\.date, order: .reverse)]

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if empty {
                    WaylineEmptyState(title: String(localized: "暂无拨号异常", table: "Connections"), symbol: "checkmark.circle",
                                      detail: String(localized: "仅显示近 30 分钟内可确认的本地代理 TCP 拨号异常。", table: "Connections")) {
                        Button(String(localized: "检查代理设置", table: "Rules")) { navigate(.settings) }.buttonStyle(.waylineSecondary)
                    }
                } else if rows.isEmpty {
                    WaylineEmptyState(title: String(localized: "没有匹配的记录", table: "Connections"),
                                      detail: String(localized: "请尝试其他关键词或筛选条件。"), reset: .init { filter = DialFilter() })
                } else {
                    table
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Text("近 30 分钟 · \(rows.count) 条记录", tableName: "Connections")
                if paused {
                    WaylineStatusBadge(.init(String(localized: "已暂停刷新"), .warning), style: .inline, marker: .icon("pause.circle"))
                }
                Spacer()
            }.font(theme.fonts.compactBody.monospacedDigit()).foregroundStyle(theme.colors.muted)
                .padding(.horizontal, 16).frame(height: 40)
        }
        .onChange(of: selection) { inspector = selection != nil }
        .onChange(of: rows.map(\.id)) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
    }

    private var table: some View {
        Table(rows.sorted(using: order), selection: $selection, sortOrder: $order) {
            TableColumn("来源", value: \.source) { issue in
                HStack(spacing: 6) {
                    issue.icon(size: detailed ? 24 : 18)
                    Text(verbatim: issue.source)
                }.help(issue.source)
            }.width(min: 82, ideal: 96)
            TableColumn("目标地址", value: \.target) { issue in
                Text(verbatim: issue.target).truncationMode(.middle).help(issue.target)
            }.width(min: 104, ideal: 139)
            TableColumn(String(localized: "尝试出口", table: "Connections"), value: \.outletTitle) { issue in
                Text(verbatim: issue.outletTitle).help(issue.outletTitle)
            }.width(min: 70, ideal: 80)
            TableColumn(String(localized: "拨号结果", table: "Connections"), value: \.resultTitle) { issue in
                VStack(alignment: .leading, spacing: 2) {
                    DialResult(issue: issue)
                    if detailed {
                        Text("尝试 \(issue.attempts) 次", tableName: "Connections").font(theme.fonts.caption).foregroundStyle(.secondary)
                    }
                }.help(issue.resultTitle)
            }.width(min: 103, ideal: 116)
            TableColumn("时间", value: \.date) { issue in
                Text(issue.time).waylineNumberColumn()
            }.width(68)
        }
        .scrollContentBackground(.hidden).tableStyle(.inset(alternatesRowBackgrounds: false))
        .environment(\.defaultMinListRowHeight, detailed ? 50 : 30)
        .font(theme.fonts.compactBody.monospacedDigit()).lineLimit(1)
        .contextMenu(forSelectionType: UInt64.self) { ids in
            if let issue = rows.first(where: { ids.contains($0.id) }) {
                Button(String(localized: "复制地址", table: "DNS")) { notify.copy(issue.target) }
            }
        } primaryAction: { ids in
            if let id = ids.first { selection = id; inspector = true }
        }
        .onCopyCommand { rows.filter { $0.id == selection }.map { NSItemProvider(object: $0.target as NSString) } }
    }
}

private extension DialIssue {
    var time: String { date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second()) }
    var outletTitle: String { outlet ?? String(localized: "未知") }
    var resultTitle: String { retried ? String(localized: "重试成功", table: "Connections") : reason.title }

    @ViewBuilder func icon(size: CGFloat) -> some View {
        if isLAN { LANSourceIcon(size: size) }
        else { ConnectionIcon(process: process ?? .init(), size: size) }
    }
}

private struct DialResult: View {
    @Environment(\.wayline) private var theme
    let issue: DialIssue

    var body: some View {
        HStack(spacing: 5) {
            if issue.retried { WaylineStatusDot(.success, outlined: true) }
            else { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.colors.warning) }
            Text(issue.resultTitle)
        }
    }
}

struct DialIssueInspector: View {
    @Environment(\.wayline) private var theme
    let issue: DialIssue
    let dismiss: () -> Void
    let navigate: (Destination) -> Void

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.medium) {
                HStack {
                    issue.icon(size: theme.metrics.detailIcon)
                    Text(issue.source).font(theme.fonts.contentTitle)
                    Spacer()
                    Button(String(localized: "收起详情", table: "Connections"), systemImage: "xmark", action: dismiss)
                        .buttonStyle(.waylineIcon).controlSize(.small).keyboardShortcut(.cancelAction)
                }
                Text(verbatim: issue.target).textSelection(.enabled)
                DialResult(issue: issue).font(theme.fonts.section)
                if issue.retried {
                    Text("尝试 \(issue.attempts) 次，曾出现「\(issue.reason.title)」，随后拨号成功。", tableName: "Connections")
                } else {
                    Text("尝试 \(issue.attempts) 次，最后一次\(issue.reason.title)。", tableName: "Connections")
                }
                Divider()
                WaylineInfoRow(String(localized: "时间"), value: issue.time, column: 84)
                WaylineInfoRow(String(localized: "尝试出口", table: "Connections"), value: issue.outletTitle, column: 84)
                WaylineInfoRow(String(localized: "协议"), value: "TCP", column: 84)
                Divider()
                if !issue.retried {
                    Text("处理建议", tableName: "Connections").font(theme.fonts.section)
                    if issue.reason == .resolution {
                        Button(String(localized: "查看 DNS 查询", table: "Connections")) { navigate(.dns) }
                    } else {
                        Text(issue.reason.advice)
                    }
                }
                Button(String(localized: "前往概览检测服务", table: "Connections"), systemImage: "arrow.up.right") { navigate(.overview) }
                Button(String(localized: "查看日志", table: "Connections"), systemImage: "arrow.up.right") { navigate(.logs) }
                Divider()
                Text("拨号结果不能说明应用访问是否成功。", tableName: "Connections")
                    .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            }.buttonStyle(.link).padding(theme.metrics.large)
        }
    }
}

private extension DialIssue.Reason {
    var title: String {
        switch self {
        case .timeout: String(localized: "拨号超时", table: "Connections")
        case .resolution: String(localized: "地址解析失败", table: "Connections")
        case .refused: String(localized: "连接被拒绝", table: "Connections")
        case .unreachable: String(localized: "网络或主机不可达", table: "Connections")
        case .closed: String(localized: "连接提前关闭", table: "Connections")
        case .certificate: String(localized: "证书验证失败", table: "Connections")
        case .failed: String(localized: "拨号失败", table: "Connections")
        }
    }

    var advice: String {
        switch self {
        case .refused: String(localized: "请核对服务地址和端口。", table: "Connections")
        case .certificate: String(localized: "请核对证书和系统时间。", table: "Connections")
        default: String(localized: "可在概览中检测服务，并在原应用中重试。", table: "Connections")
        }
    }
}
