import SwiftUI
import Charts

struct TrafficView: View {
    @Environment(\.wayline) private var theme
    private static let historySeconds = 60
    let model: OverviewModel
    let activity: MacPanel.Activity
    let paused: Bool
    let open: () -> Void

    private struct Sample: Identifiable {
        let id: Int
        let down: Double
        let up: Double
    }

    private func history(at date: Date) -> [Sample] {
        guard let start = model.started else {
            return [Sample(id: 0, down: 0, up: 0), Sample(id: Self.historySeconds, down: 0, up: 0)]
        }
        let elapsed = Int(date.timeIntervalSince(start))
        return (0...Self.historySeconds).map { index in
            let tick = elapsed - (Self.historySeconds - index)
            let beforeReset = model.trafficClearedAt.map { reset in
                date.addingTimeInterval(Double(tick - elapsed)) < reset
            } ?? false
            let (down, up) = tick < 0 || beforeReset ? (0.0, 0.0) : model.traffic(tick)
            return Sample(id: index, down: down, up: up)
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: paused || !model.running || activity.occluded)) { context in
            let values = history(at: context.date)
            let current = model.currentTraffic(at: context.date)
            VStack(alignment: .leading, spacing: 7) {
                WaylineCardHeader(String(localized: "实时流量", table: "Overview"), size: .compact) {
                    Text("最近 \(Self.historySeconds) 秒", tableName: "Overview").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
                HStack(spacing: 18) {
                    rate(current.down, "arrow.down", theme.colors.accent)
                    rate(current.up, "arrow.up", theme.colors.mint)
                }
                Chart {
                    AreaPlot(values, x: .value(String(localized: "时间"), \.id), y: .value(String(localized: "下载"), \.down))
                        .foregroundStyle(.linearGradient(colors: [theme.materials.chartFill, .clear],
                                                         startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LinePlot(values, x: .value(String(localized: "时间"), \.id), y: .value(String(localized: "下载"), \.down))
                        .foregroundStyle(theme.colors.accent).interpolationMethod(.monotone)
                    LinePlot(values, x: .value(String(localized: "时间"), \.id), y: .value(String(localized: "上传"), \.up))
                        .foregroundStyle(theme.colors.mint).interpolationMethod(.monotone)
                }
                .chartXScale(domain: 0...Self.historySeconds)
                .chartYScale(domain: 0...max(16, values.map { max($0.down, $0.up) }.max() ?? 0))
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 5)) { value in
                        AxisGridLine(stroke: StrokeStyle(dash: [3,3])).foregroundStyle(theme.materials.controlBorder)

                    }
                }
                Divider()
                let totals = totals(at: context.date)
                HStack {
                    Text(String(localized: "下载 ", table: "Overview") + bytes(totals.down))
                    Spacer()
                    Text(String(localized: "上传 ", table: "Overview") + bytes(totals.up))
                    Spacer()
                    Button(String(localized: "\(model.connectionCount) 个活跃连接 ›", table: "Overview"), action: open)
                        .buttonStyle(.waylineGhost).controlSize(.small)

                }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).lineLimit(1).minimumScaleFactor(0.75)
                    .help(model.local == nil ? String(localized: "最近 60 秒内的模拟流量", table: "Overview") : String(localized: "当前内核会话累计流量", table: "Overview"))
            }
        }
    }

    private func totals(at date: Date) -> (down: Int64, up: Int64) {
        if let local = model.local { return local.totals }
        guard let start = model.started else { return (0, 0) }
        // Integrate the simulated rates over the displayed preview interval.
        let elapsed = max(0, Int(date.timeIntervalSince(start)))
        let cleared = max(0, Int((model.trafficClearedAt ?? start).timeIntervalSince(start)))
        let first = min(elapsed, max(cleared, elapsed - Self.historySeconds))
        var down: Int64 = 0, up: Int64 = 0
        for tick in first..<elapsed {
            let sample = model.traffic(tick)
            down += Int64(sample.down * 1_000_000)
            up += Int64(sample.up * 1_000_000)
        }
        return (down, up)
    }

    private func bytes(_ value: Int64) -> String {
        if value < 1000 { return "\(value) B" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .decimal)
    }

    private func rate(_ value: Double, _ icon: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(theme.fonts.compactBody).foregroundStyle(color)
                .frame(width: 22, height: 22).background(color.opacity(0.1), in: Circle())
            let parts = model.settings.settings.appearance.rate(value).split(separator: " ", maxSplits: 1)
            Text(parts.first.map(String.init) ?? "—").monospacedDigit()
                .frame(minWidth: 52, alignment: .trailing)
            if parts.count > 1 { Text(String(parts[1])).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted) }
        }.font(theme.fonts.itemTitle).lineLimit(1).minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
