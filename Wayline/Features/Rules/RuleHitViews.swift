import SwiftUI
import WaylineApplication

private extension RuleHits {
    var hitTitle: String {
        count == 1 ? String(localized: "命中 1 次", table: "Rules") :
            String(localized: "命中 \(count.formatted()) 次", table: "Rules")
    }
}

struct RuleHitCount: View {
    @Environment(\.wayline) private var theme
    let reading: RuleHits?

    var body: some View {
        Group {
            if let reading {
                let count = reading.count
                let number = count < 10_000 ? count.formatted() :
                    count.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
                let label = count == 1 ? String(localized: "1 次", table: "Rules") :
                    String(localized: "\(number) 次", table: "Rules")
                ViewThatFits(in: .horizontal) {
                    Text(label).fixedSize()
                    Text(label).font(.caption).fixedSize()
                    Text(number).minimumScaleFactor(0.8)
                }
                .accessibilityLabel(reading.hitTitle)
                .help(reading.hitTitle)
            } else {
                Text(verbatim: "—")
            }
        }
        .font(theme.fonts.caption).monospacedDigit().foregroundStyle(theme.colors.muted)
        .lineLimit(1).frame(width: 44)
    }
}

struct RuleHitSummary: View {
    @Environment(\.wayline) private var theme
    let reading: RuleHits?
    let reason: String?
    let group: Bool
    var showsSummary = true
    @ViewState private var showing = false

    private var summary: String {
        if let reason { return reason }
        guard let reading else { return String(localized: "统计暂不可用", table: "Rules") }
        guard reading.count > 0 else { return String(localized: "暂未命中", table: "Rules") }
        return reading.hitTitle
    }

    var body: some View {
        HStack(spacing: 4) {
            if showsSummary {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        Text(summary)
                        if let time = reading?.latest {
                            Text(verbatim: "·")
                            Text(.currentDate, format: Date.AnchoredRelativeFormatStyle(anchor: time, unitsStyle: .abbreviated))
                        }
                    }.fixedSize()
                    Text(summary).fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            Button { showing.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "命中统计", table: "Rules"))
                .help(summary)
                .popover(isPresented: $showing) {
                    WaylineHelpPopover(title: String(localized: "命中统计", table: "Rules"), width: 332) {
                        Text(summary)
                        if let reading {
                            if let time = reading.latest {
                                Text("最近命中：\(time.formatted(date: .abbreviated, time: .standard))", tableName: "Rules")
                            } else if reading.count > 0 {
                                Text("最近命中时间不可用", tableName: "Rules")
                            }
                            if group {
                                Text("已命中 \(reading.matchedMembers) / \(reading.totalMembers) 个有效成员", tableName: "Rules")
                            }
                        }
                        Divider()
                        Text("统计当前规则表生效以来的匹配次数，可能包含服务检测等内部请求。命中不代表连接成功。重新加载规则表或重启内核后重新统计。", tableName: "Rules")
                            .foregroundStyle(theme.colors.muted)
                    }
                    .foregroundStyle(theme.colors.ink).lineLimit(nil)
                }
        }.layoutPriority(-1)
    }
}
