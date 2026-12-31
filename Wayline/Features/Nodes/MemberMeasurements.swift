import SwiftUI
import WaylineDomain

struct MemberMeasurements: View {
    struct Controls {
        @Binding var status: NodesViewModel.MeasurementStatus?
        @Binding var order: MemberFilter.Order
    }

    @Environment(\.wayline) private var theme
    let nodes: NodesViewModel
    let members: [ProxyMember]
    let speed: KernelSettings.SpeedTest
    let measure: ([ProxyNode]) -> Void
    var controls: Controls?

    var body: some View {
        Group {
            if nodes.measuring {
                HStack(spacing: theme.metrics.medium) {
                    WaylineLoadingState(String(localized: "正在测速", table: "Nodes"), style: .inline)
                    Text("测速中  \(nodes.total - nodes.pending.count) / \(nodes.total)", tableName: "Nodes").monospacedDigit()
                    Spacer()
                    Button("取消测速") { nodes.cancelBatch() }
                }.frame(height: 24)
            } else {
                let summary = nodes.summary(for: members.lazy.compactMap(\.node), speed: speed, retryScope: controls?.status)
                if let controls, summary.count > 0 || controls.status != nil {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: theme.metrics.small) {
                            statistics(summary)
                            sortButton(controls)
                            Spacer(minLength: 0)
                            lastTest(summary)
                        }
                        VStack(alignment: .trailing, spacing: theme.metrics.small) {
                            WaylineFilterBar {
                                statistics(summary)
                                sortButton(controls)
                            }
                            HStack(spacing: theme.metrics.medium) { lastTest(summary) }
                        }
                    }
                } else if summary.count > 0 {
                    HStack(spacing: theme.metrics.medium) {
                        statistics(summary)
                        Spacer(minLength: 0)
                        lastTest(summary)
                    }.frame(height: 24)
                }
            }
        }
        .buttonStyle(.waylineGhost).controlSize(.small).font(theme.fonts.compactBody)
        .foregroundStyle(theme.colors.muted)
        .padding(.bottom, theme.metrics.medium)
    }

    private func sortButton(_ controls: Controls) -> some View {
        Button {
            controls.order = controls.order == .latency ? .original : .latency
        } label: {
            Label(controls.order == .latency ? String(localized: "默认排序") :
                String(localized: "按延迟排序", table: "Nodes"), systemImage: "arrow.up.arrow.down")
        }.fixedSize()
    }

    @ViewBuilder private func lastTest(_ summary: NodesViewModel.MeasurementSummary) -> some View {
        if let date = summary.latest {
            TimelineView(.periodic(from: date, by: 60)) { context in
                Text(context.date.timeIntervalSince(date) < 60 ? String(localized: "刚刚测速", table: "Nodes") :
                    String(localized: "最近测速 ", table: "Nodes") + date.formatted(.relative(presentation: .numeric)))
            }.lineLimit(1).layoutPriority(-1)
        }
        if !summary.retry.isEmpty {
            Button("重测失败节点") { measure(summary.retry) }
                .fixedSize()
        }
    }

    @ViewBuilder private func statistics(_ summary: NodesViewModel.MeasurementSummary) -> some View {
        statistic(.normal, String(localized: "\(summary.normal) 个正常", table: "Nodes"), .success)
        statistic(.slow, String(localized: "\(summary.slow) 个高延迟", table: "Nodes"), .warning)
        if summary.timeouts > 0 || summary.failures == 0 || controls?.status == .timeout {
            statistic(.timeout, String(localized: "\(summary.timeouts) 个超时", table: "Nodes"), .error)
        }
        if summary.failures > 0 || controls?.status == .failure {
            statistic(.failure, String(localized: "\(summary.failures) 个失败", table: "Nodes"), .error)
        }
    }

    @ViewBuilder private func statistic(_ status: NodesViewModel.MeasurementStatus, _ title: String, _ tone: WaylineStatusTone) -> some View {
        if let controls {
            let selected = controls.status == status
            MeasurementChip(title: title, tone: tone, selected: selected) {
                controls.status = selected ? nil : status
            }
        } else {
            WaylineStatusBadge(.init(title, tone), style: .inline, marker: .dot).fixedSize()
        }
    }
}

struct MeasurementChip: View {
    @Environment(\.wayline) private var theme
    let title: String
    let tone: WaylineStatusTone
    let selected: Bool
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: theme.metrics.groupRadius, style: .circular)
        Button(action: action) {
            HStack(spacing: 6) {
                WaylineStatusDot(tone).accessibilityHidden(true)
                Text(verbatim: title)
            }
            .foregroundStyle(selected ? theme.colors.accent : theme.colors.muted)
            .padding(.horizontal, 10).frame(height: 28)
            .background(theme.colors.accent.opacity(selected ? 0.1 : 0), in: shape)
            .overlay(shape.strokeBorder(selected ? theme.colors.accent : theme.materials.controlBorder))
            .contentShape(shape)
        }
        .buttonStyle(.plain).fixedSize().accessibilityAddTraits(selected ? .isSelected : [])
    }
}
