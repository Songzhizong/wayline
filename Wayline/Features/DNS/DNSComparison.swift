import SwiftUI
import WaylineBridgeMihomo
import WaylineDomain

extension DNSRecord {
    var policyLabel: String? {
        guard probe?.policy == true else { return nil }
        return String(localized: "当前策略", table: "DNS")
    }

    var diagnosticSource: String {
        guard let policyLabel, !sourceTitle.isEmpty, sourceTitle != policyLabel else {
            return sourceTitle.isEmpty ? policyLabel ?? "—" : sourceTitle
        }
        return policyLabel + " · " + sourceTitle
    }

    var diagnosticResult: WaylineStatus {
        // NOERROR can also mean that this record type has no addresses.
        if address.isEmpty && status == "NOERROR" {
            return .init(String(localized: "无地址记录", table: "DNS"), .neutral)
        }
        return DNSPage.diagnosticStatus(status)
    }
}

struct DNSComparisonSummary {
    let successes: Int
    let targets: [DNSHTTPSTarget]
    let maximum: Int

    init(_ rows: [DNSRecord]) {
        successes = rows.count { $0.diagnosticResult.tone == .success }
        // Core returns canonical IP literals. Preserve first appearance across
        // resolvers and associate each source only once with each address.
        var order = [String]()
        var sources = [String: [String]]()
        for row in rows where row.diagnosticResult.tone == .success {
            var seen = Set<String>()
            for ip in row.address.dnsWords where seen.insert(ip).inserted {
                if sources[ip] == nil { order.append(ip) }
                sources[ip, default: []].append(row.policyLabel ?? row.diagnosticSource)
            }
        }
        targets = order.map { DNSHTTPSTarget(ip: $0, sources: sources[$0] ?? []) }
        maximum = max(1, rows.map(\.ms).max() ?? 0)
    }
}

struct DNSComparison: View {
    @Environment(\.waylineNotify) private var notify
    @Environment(\.wayline) private var theme
    let rows: [DNSRecord]
    let summary: DNSComparisonSummary
    @Binding var selected: UUID?

    private let source = WaylineTableColumn(196)
    private let latency = WaylineTableColumn(248)

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack {
                Text("DNS 解析", tableName: "DNS").font(theme.fonts.cardTitle)
                Spacer()
                DNSSuccessCount(successes: summary.successes, total: rows.count)
                Divider().frame(height: 14)
                Text("\(summary.targets.count) 个唯一 IP", tableName: "DNS")
                    .font(theme.fonts.formLabel).foregroundStyle(theme.colors.muted)
            }

            VStack(spacing: 0) {
                WaylineTableHeader(density: .compact, embedded: true) {
                    HStack(spacing: theme.metrics.medium) {
                        Text("解析来源", tableName: "DNS").waylineColumn(source)
                        Text("返回地址", tableName: "DNS").waylineColumn(.init())
                        Text("DNS 耗时", tableName: "DNS").waylineColumn(latency)
                    }.padding(.horizontal, theme.metrics.large)
                }
                .background(theme.materials.accentWash)
                ForEach(rows) { row in
                    Button { selected = row.id } label: {
                        columns(row, maximum: summary.maximum)
                            .waylineListRow(.compact, selected: selected == row.id, separator: rows.last?.id != row.id)
                    }
                    .buttonStyle(.waylineRow)
                    .accessibilityAddTraits(selected == row.id ? .isSelected : [])
                    .contextMenu {
                        if !row.address.isEmpty {
                            Button(String(localized: "复制返回地址", table: "DNS"), systemImage: "doc.on.doc") {
                                notify.copy(row.address)
                            }
                        }
                    }
                }
            }.waylineCardSurface(.dialogList)
        }
    }

    private func columns(_ row: DNSRecord, maximum: Int) -> some View {
        let result = row.diagnosticResult
        let addresses = row.address.dnsWords
        return HStack(spacing: theme.metrics.medium) {
            HStack(spacing: theme.metrics.small) {
                if let policy = row.policyLabel {
                    Text(policy).font(theme.fonts.formLabel).fixedSize()
                    if !row.sourceTitle.isEmpty && row.sourceTitle != policy {
                        WaylineTag(row.sourceTitle, kind: .highlighted)
                    }
                } else {
                    Text(verbatim: row.diagnosticSource).lineLimit(1).truncationMode(.middle)
                }
            }
            .help(row.diagnosticSource).waylineColumn(source)
            VStack(alignment: .leading, spacing: 3) {
                if !addresses.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: addresses.joined(separator: "   |   ")).fixedSize()
                        Text(verbatim: addresses.joined(separator: "\n")).fixedSize(horizontal: false, vertical: true)
                    }
                    .monospacedDigit()
                }
                if result.tone != .success {
                    WaylineStatusBadge(result, style: .inline, marker: .symbol)
                }
            }
            .waylineColumn(.init())
            HStack(spacing: theme.metrics.small) {
                GeometryReader { track in
                    Capsule().fill(theme.colors.muted.opacity(0.16))
                        .overlay(alignment: .leading) {
                            Capsule().fill(theme.colors.accent)
                                .frame(width: track.size.width * CGFloat(row.ms) / CGFloat(maximum))
                        }
                }
                .frame(height: 8).accessibilityHidden(true)
                Text(verbatim: "\(row.ms) ms").waylineNumberColumn(74)
            }.waylineColumn(latency)
        }
        .font(theme.fonts.input)
        .padding(.horizontal, theme.metrics.large).padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

enum DNSHTTPSMode: CaseIterable {
    case off, rules, direct

    var title: String {
        switch self {
        case .off: String(localized: "不验证", table: "DNS")
        case .rules: String(localized: "跟随分流", table: "DNS")
        case .direct: String(localized: "直连验证", table: "DNS")
        }
    }
}

struct DNSHTTPSTarget: Identifiable {
    let ip: String
    let sources: [String]
    var id: String { ip }
}

private struct DNSSuccessCount: View {
    @Environment(\.wayline) private var theme
    let successes: Int
    let total: Int

    var body: some View {
        HStack(spacing: theme.metrics.small) {
            if successes > 0 {
                Image(systemName: "checkmark.circle.fill").accessibilityHidden(true)
            }
            Text("\(successes) / \(total) 项成功", tableName: "DNS")
        }
        .font(theme.fonts.formLabel).monospacedDigit()
        .foregroundStyle(successes > 0 ? theme.colors.success : theme.colors.muted)
    }
}

extension DNSProbeAttempt {
    var httpsResult: WaylineStatus {
        if failure == "skipped" { return .init(String(localized: "已跳过", table: "DNS"), .neutral) }
        if !failure.isEmpty { return .init(failureTitle, .warning) }
        return .init("HTTP \(code)", (200..<400).contains(code) ? .success : .warning)
    }
}

struct DNSHTTPSComparison: View {
    @Environment(\.wayline) private var theme
    let mode: DNSHTTPSMode
    let targets: [DNSHTTPSTarget]
    let results: [String: DNSProbeAttempt]
    let testing: Bool

    private let address = WaylineTableColumn(150)
    private let result = WaylineTableColumn(188)
    private let latency = WaylineTableColumn(108, alignment: .trailing)

    var body: some View {
        let successes = results.values.count { $0.httpsResult.tone == .success }
        let failed = results.values.count { $0.httpsResult.tone == .warning }
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack {
                Text(mode == .rules ? String(localized: "HTTPS 跟随分流", table: "DNS")
                                    : String(localized: "HTTPS 直连验证", table: "DNS"))
                    .font(theme.fonts.cardTitle)
                Spacer()
                DNSSuccessCount(successes: successes, total: targets.count)
                if failed > 0 {
                    Divider().frame(height: 14)
                    WaylineStatusBadge(.init(String(localized: "\(failed) 项失败", table: "DNS"), .warning),
                                       style: .inline, marker: .symbol)
                }
            }
            VStack(spacing: 0) {
                WaylineTableHeader(density: .compact, embedded: true) {
                    HStack(spacing: theme.metrics.medium) {
                        Text("目标 IP", tableName: "DNS").waylineColumn(address)
                        Text("解析来源", tableName: "DNS").waylineColumn(.init())
                        Text("验证结果", tableName: "DNS").waylineColumn(result)
                        Text("HTTPS 耗时", tableName: "DNS").waylineColumn(latency)
                    }.padding(.horizontal, theme.metrics.large)
                }
                .background(theme.materials.accentWash)
                ForEach(targets) { target in
                    let check = results[target.ip]
                    HStack(spacing: theme.metrics.medium) {
                        Text(verbatim: target.ip).monospacedDigit().textSelection(.enabled).waylineColumn(address)
                        Text(verbatim: target.sources.formatted(.list(type: .and, width: .narrow))).waylineColumn(.init())
                        Group {
                            if let check {
                                let status = check.httpsResult
                                Label(status.title, systemImage: status.tone.symbol)
                                    .font(theme.fonts.compactBody.weight(.medium))
                                    .foregroundStyle(status.tone.color(theme.colors))
                            } else {
                                Text(testing ? String(localized: "验证中…", table: "DNS") : "—")
                                    .foregroundStyle(theme.colors.muted)
                            }
                        }.waylineColumn(result)
                        Text(verbatim: check.map { $0.failure == "skipped" ? "—" : "\($0.ms) ms" } ?? "—")
                            .monospacedDigit().waylineColumn(latency)
                    }
                    .font(theme.fonts.input).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, theme.metrics.large).padding(.vertical, 3)
                    .waylineListRow(.compact, separator: target.id != targets.last?.id, interactive: false)
                }
            }.waylineCardSurface(.dialogList)
            Label(mode == .rules
                  ? String(localized: "每个 IP 仅验证一次。按当前规则分流，验证失败不影响 DNS 解析结果。", table: "DNS")
                  : String(localized: "每个 IP 仅验证一次。直连失败不影响 DNS 解析结果。", table: "DNS"),
                  systemImage: "info.circle")
                .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
        }
    }
}
