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
    let groups: Int
    let maximum: Int

    init(_ rows: [DNSRecord]) {
        successes = rows.count { $0.diagnosticResult.tone == .success }
        // Resolver order matters for the direct HTTPS check, but not for grouping.
        groups = Set(rows.map { Set($0.address.dnsWords) }.filter { !$0.isEmpty }).count
        maximum = max(1, rows.map(\.ms).max() ?? 0)
    }
}

struct DNSComparison: View {
    @Environment(\.wayline) private var theme
    let rows: [DNSRecord]
    @Binding var selected: UUID?

    private let source = WaylineTableColumn(196)
    private let latency = WaylineTableColumn(248)

    var body: some View {
        let summary = DNSComparisonSummary(rows)
        VStack(alignment: .leading, spacing: theme.metrics.medium) {
            HStack {
                Text("解析对比", tableName: "DNS").font(theme.fonts.cardTitle)
                Spacer()
                HStack(spacing: theme.metrics.small) {
                    if summary.successes == rows.count {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.colors.success)
                            .accessibilityHidden(true)
                        Text("\(summary.successes) 项成功", tableName: "DNS")
                    } else {
                        Text("\(summary.successes) / \(rows.count) 项成功", tableName: "DNS")
                    }
                    Text(verbatim: "·")
                    Text("\(summary.groups) 组地址", tableName: "DNS")
                }
                .font(theme.fonts.formLabel).foregroundStyle(theme.colors.muted).monospacedDigit()
            }

            VStack(spacing: 0) {
                WaylineTableHeader(embedded: true) {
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
                            .waylineListRow(selected: selected == row.id, separator: rows.last?.id != row.id)
                    }
                    .buttonStyle(.waylineRow)
                    .accessibilityAddTraits(selected == row.id ? .isSelected : [])
                    .contextMenu {
                        if !row.address.isEmpty {
                            Button(String(localized: "复制返回地址", table: "DNS"), systemImage: "doc.on.doc") {
                                WaylineClipboard.write(row.address)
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
        .padding(.horizontal, theme.metrics.large).padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}
