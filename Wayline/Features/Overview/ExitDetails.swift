import SwiftUI
import WaylineDomain

struct ExitDetails: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    let inspection: ExitInspection
    let hidden: Bool
    @ViewState private var expanded = Set<ExitSource>()
    @Environment(\.dialogHeight) private var available

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("出口 IP 详情", tableName: "Overview").font(theme.fonts.cardTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("关闭", systemImage: "xmark") { dismiss() }
                    .buttonStyle(.waylineIcon).controlSize(.small).keyboardShortcut(.cancelAction).help("关闭")
            }
            if let address = inspection.address {
                HStack {
                    Text(hidden ? "•••.•••.•••.•••" : address.ip).font(theme.fonts.metric)
                        .lineLimit(1).minimumScaleFactor(0.55).textSelection(.enabled)
                    if let quality = inspection.quality { ExitBadges(quality: quality, full: true) }
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        if let country = address.country { ExitFlag(country: country, size: 18) }
                        Text([address.summary, address.organization == nil ? nil : address.asn].compactMap { $0 }.joined(separator: "  ·  "))
                    }
                    Text("IP.SB  ·  " + (address.route ?? String(localized: "仅代表本次检测请求的出口", table: "Overview")))
                }.foregroundStyle(theme.colors.muted).lineLimit(1)
            }
            if let quality = inspection.quality {
                HStack {
                    Text("来源对比", tableName: "Overview").font(theme.fonts.label)
                    Spacer()
                    Text("\(quality.reports.filter { !$0.failed }.count) / \(quality.reports.count) 个来源已返回", tableName: "Overview")
                        .foregroundStyle(theme.colors.muted)
                }
                WaylineTableHeader(density: .compact) {
                    row(String(localized: "来源"), String(localized: "网络类型", table: "Overview"), ["VPN", String(localized: "exitInspection.flag.proxy", defaultValue: "Proxy", table: "Overview"), "Tor", String(localized: "滥用")], source: nil)
                }
                WaylineScrollView(parentInset: theme.metrics.large) {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(quality.reports) { report in
                            sourceRow(report)
                            if report.id != quality.reports.last?.id { theme.listDivider }
                        }
                        Text("— 表示来源未提供该项数据", tableName: "Overview").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        ForEach(quality.reasons, id: \.self) { line in
                            HStack {
                                Image(systemName: "info.circle").foregroundStyle(theme.colors.accent)
                                Text(line)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Spacer()
                if inspection.loading { WaylineLoadingState(String(localized: "正在检测…", table: "Overview"), style: .local).frame(maxWidth: .infinity) }
                else { Text(inspection.failed ? String(localized: "检测失败，请稍后重试", table: "Overview") : String(localized: "等待网络就绪", table: "Overview")) }
                Spacer()
            }
            DialogDivider()
            HStack {
                if inspection.failed, let date = inspection.detected {
                    Text("IP 刷新失败，上次检测于 \(date.formatted(date: .abbreviated, time: .standard))", tableName: "Overview")
                        .foregroundStyle(theme.colors.warning)
                } else if inspection.reportFailed, let date = inspection.checked {
                    Text("信誉刷新失败，上次检测于 \(date.formatted(date: .abbreviated, time: .standard))", tableName: "Overview")
                        .foregroundStyle(theme.colors.warning)
                } else if let date = inspection.checked {
                    Text("信誉检测于 \(date.formatted(date: .abbreviated, time: .standard))", tableName: "Overview").foregroundStyle(theme.colors.muted)
                }
                Spacer()
                Button { inspection.refresh += 1 } label: { Label("重新检测", systemImage: "arrow.clockwise") }
                    .buttonStyle(.waylineGhost).controlSize(.small).waylineLoading(inspection.loading)
            }
        }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.ink).buttonStyle(.plain)
            .padding(theme.metrics.large)
            .frame(width: 594, height: min(500, theme.metrics.dialogLimit(available)))
            .dialogSurface()
    }

    @ViewBuilder private func sourceRow(_ report: ExitReport) -> some View {
        let name = report.id.localizedTitle
        let type = report.failed ? String(localized: "检测失败") : (report.kind?.localizedTitle ?? String(localized: "未知")) + (report.inferred ? String(localized: "（推断）", table: "Overview") : "")
        Button {
            if !expanded.insert(report.id).inserted { expanded.remove(report.id) }
        } label: {
            row(name, type, [report.vpn, report.proxy, report.tor, report.abuse].map { flag in
                flag.map { $0 ? String(localized: "是") : String(localized: "否") } ?? "—"
            }, source: report.id)
        }.buttonStyle(.waylineRow)
            .waylineListRow(.compact, radius: theme.metrics.iconRadius)
            .disabled(report.failed).accessibilityLabel(String(localized: "\(name)，\(type)，展开或收起来源信息", table: "Overview"))
        if expanded.contains(report.id), !report.failed {
            let info = [report.asn, report.organization, report.inferred ? String(localized: "未标记为机房或移动网络", table: "Overview") : nil].compactMap { $0 }
            Text(info.isEmpty ? String(localized: "来源未提供组织和 ASN", table: "Overview") : info.joined(separator: "  ·  "))
                .foregroundStyle(theme.colors.muted).padding(.leading, 22).textSelection(.enabled)
        }
    }

    private func row(_ title: String, _ kind: String, _ flags: [String], source: ExitSource?) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 4) {
                WaylineDisclosureArrow(expanded: source.map(expanded.contains) == true)
                    .opacity(source == nil ? 0 : 1)
                Text(title).fontWeight(.medium)
            }.waylineColumn(.init(153))
            Text(kind).waylineColumn(.init(109))
            ForEach(flags.indices, id: \.self) { index in
                let hit = flags[index] == String(localized: "是")
                if source == nil {
                    Text(flags[index]).frame(maxWidth: .infinity)
                } else {
                    WaylineStatusBadge(.init(flags[index], hit ? .warning : .neutral),
                                       style: hit ? .capsule : .text, size: .compact)
                        .frame(maxWidth: .infinity)
                }
            }
        }.frame(height: 30).contentShape(Rectangle())
    }
}
