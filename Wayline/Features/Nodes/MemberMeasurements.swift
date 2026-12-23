import SwiftUI
import WaylineDomain

struct MemberMeasurements: View {
    @Environment(\.wayline) private var theme
    let nodes: NodesViewModel
    let members: [ProxyMember]
    let speed: KernelSettings.SpeedTest
    let measure: ([ProxyNode]) -> Void

    var body: some View {
        let summary = nodes.measuring ? NodesViewModel.MeasurementSummary() : nodes.summary(for: members.lazy.compactMap(\.node), speed: speed)
        if nodes.measuring || summary.count > 0 {
            HStack(spacing: theme.metrics.medium) {
                if nodes.measuring {
                    WaylineLoadingState(String(localized: "正在测速", table: "Nodes"), style: .inline)
                    Text("测速中  \(nodes.total - nodes.pending.count) / \(nodes.total)", tableName: "Nodes").monospacedDigit()
                    Spacer()
                    Button("取消测速") { nodes.cancelMeasurement() }.foregroundStyle(theme.colors.accent)
                } else {
                    statistic(String(localized: "\(summary.normal) 个正常", table: "Nodes"), .success)
                    statistic(String(localized: "\(summary.slow) 个高延迟", table: "Nodes"), .warning)
                    if summary.timeouts > 0 || summary.failures == 0 {
                        statistic(String(localized: "\(summary.timeouts) 个超时", table: "Nodes"), .error)
                    }
                    if summary.failures > 0 {
                        statistic(String(localized: "\(summary.failures) 个失败", table: "Nodes"), .error)
                    }
                    Spacer(minLength: 0)
                    if let date = summary.latest {
                        TimelineView(.periodic(from: date, by: 60)) { context in
                            Text(context.date.timeIntervalSince(date) < 60 ? String(localized: "刚刚测速", table: "Nodes") :
                                String(localized: "最近测速 ", table: "Nodes") + date.formatted(.relative(presentation: .numeric)))
                        }.lineLimit(1).layoutPriority(-1)
                    }
                    if !summary.retry.isEmpty {
                        Button("重测失败节点") { measure(summary.retry) }
                            .foregroundStyle(theme.colors.accent).fixedSize()
                    }
                }
            }
            .buttonStyle(.link).font(theme.fonts.compactBody)
            .foregroundStyle(theme.colors.muted)
            .frame(height: 24).padding(.bottom, theme.metrics.medium)
        }
    }

    private func statistic(_ title: String, _ tone: WaylineStatusTone) -> some View {
        WaylineStatusBadge(.init(title, tone), style: .inline, marker: .dot).fixedSize()
    }
}
