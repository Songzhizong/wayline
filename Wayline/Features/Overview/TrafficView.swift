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
        let kind: LocalProxy.SampleKind
        // Separate series prevent Charts from joining the two lines across the plot.
        var downloadSeries: Int { 0 }
        var uploadSeries: Int { 1 }
    }

    private func history(at date: Date) -> [Sample] {
        guard let start = model.started else {
            return (0...Self.historySeconds).map { Sample(id: $0, down: 0, up: 0, kind: .missing) }
        }
        let elapsed = Int(date.timeIntervalSince(start))
        return (0...Self.historySeconds).map { index in
            let tick = elapsed - (Self.historySeconds - index)
            let beforeReset = model.trafficClearedAt.map { reset in
                date.addingTimeInterval(Double(tick - elapsed)) < reset
            } ?? false
            guard tick >= 0, !beforeReset else { return Sample(id: index, down: 0, up: 0, kind: .missing) }
            let point = model.local?.chartRate(at: tick, through: elapsed)
                ?? (rate: model.traffic(tick), kind: .measured)
            return Sample(id: index, down: point.rate.down, up: point.rate.up, kind: point.kind)
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: paused || !model.running || activity.occluded)) { context in
            let values = history(at: context.date)
            let current = model.currentTraffic(at: context.date)
            VStack(alignment: .leading, spacing: 6) {
                WaylineCardHeader(String(localized: "实时流量", table: "Overview"), size: .compact) {
                    Text("最近 \(Self.historySeconds) 秒", tableName: "Overview").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
                HStack(spacing: theme.metrics.large) {
                    rate(current.down, "arrow.down", theme.colors.accent)
                    rate(current.up, "arrow.up", theme.colors.mint)
                }
                Chart {
                    AreaPlot(values, x: .value(String(localized: "时间"), \.id), y: .value(String(localized: "下载"), \.down))
                        .foregroundStyle(.linearGradient(colors: [theme.materials.chartFill, .clear],
                                                         startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LinePlot(values, x: .value(String(localized: "时间"), \.id), y: .value(String(localized: "下载"), \.down),
                             series: .value(String(localized: "下载"), \.downloadSeries))
                        .foregroundStyle(theme.colors.accent).interpolationMethod(.monotone)
                    LinePlot(values, x: .value(String(localized: "时间"), \.id), y: .value(String(localized: "上传"), \.up),
                             series: .value(String(localized: "上传"), \.uploadSeries))
                        .foregroundStyle(theme.colors.mint).interpolationMethod(.monotone)
                    if let latest = values.last, latest.kind != .missing {
                        PointMark(x: .value(String(localized: "时间"), latest.id), y: .value(String(localized: "下载"), latest.down))
                            .foregroundStyle(theme.colors.accent).symbolSize(28)
                        PointMark(x: .value(String(localized: "时间"), latest.id), y: .value(String(localized: "上传"), latest.up))
                            .foregroundStyle(theme.colors.mint).symbolSize(28)
                    }
                }
                .chartXScale(domain: 0...Self.historySeconds)
                .chartYScale(domain: 0...max(16, values.map { max($0.down, $0.up) }.max() ?? 0))
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 5)) { value in
                        AxisGridLine(stroke: StrokeStyle(dash: [3,3])).foregroundStyle(theme.materials.controlBorder)

                    }
                }
                .chartOverlay { proxy in
                    if model.started != nil, !paused, !activity.occluded {
                        Inspector(proxy: proxy, samples: values, date: context.date, model: model)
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

                }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted).lineLimit(1).minimumScaleFactor(0.75)
                    .help(model.local == nil ? String(localized: "最近 60 秒内的模拟流量", table: "Overview") : String(localized: "当前内核会话累计流量", table: "Overview"))
            }
        }
    }

    private struct Inspector: View {
        @Environment(\.wayline) private var theme
        @ViewState private var selection: Int?
        private let readoutWidth: CGFloat = 132
        let proxy: ChartProxy
        let samples: [Sample]
        let date: Date
        let model: OverviewModel

        var body: some View {
            GeometryReader { geometry in
                if let anchor = proxy.plotFrame {
                    let plot = geometry[anchor]
                    Color.clear.contentShape(Rectangle())
                        .onContinuousHover { phase in
                            guard case let .active(point) = phase, plot.contains(point),
                                  let value = proxy.value(atX: point.x - plot.minX, as: Double.self) else {
                                selection = nil
                                return
                            }
                            selection = min(historySeconds, max(0, Int(value.rounded())))
                        }
                    if let selection, let x = proxy.position(forX: selection) {
                        let sample = samples[selection]
                        let center = plot.minX + x
                        ZStack(alignment: .topLeading) {
                            Rectangle().fill(theme.colors.ink.opacity(0.45))
                                .frame(width: 1, height: plot.height)
                                .position(x: center, y: plot.midY)
                            if sample.kind != .missing {
                                marker(sample.down, theme.colors.accent, center, plot)
                                marker(sample.up, theme.colors.mint, center, plot)
                            }
                            let offset = readoutWidth / 2 + 10
                            readout(sample)
                                .position(x: center + (center < plot.midX ? offset : -offset), y: plot.midY)
                        }
                        .allowsHitTesting(false)
                    }
                }
            }
        }

        @ViewBuilder
        private func marker(_ value: Double, _ color: Color, _ x: CGFloat, _ plot: CGRect) -> some View {
            if let y = proxy.position(forY: value) {
                Circle().fill(color).overlay(Circle().stroke(.background, lineWidth: 1.5))
                    .frame(width: 8, height: 8).position(x: x, y: plot.minY + y)
            }
        }

        private func readout(_ sample: Sample) -> some View {
            let time = date.addingTimeInterval(Double(sample.id - historySeconds))
            let appearance = model.settings.settings.appearance
            return VStack(spacing: 2) {
                HStack(spacing: 5) {
                    Text(time, format: .dateTime.hour().minute().second())
                    if sample.kind == .estimated { Text("估算", tableName: "Overview") }
                }.foregroundStyle(theme.colors.muted)
                if sample.kind == .missing {
                    Text("无数据", tableName: "Overview")
                } else {
                    HStack {
                        Image(systemName: "arrow.down").foregroundStyle(theme.colors.accent)
                        Spacer()
                        Text(verbatim: appearance.rate(sample.down))
                    }
                    HStack {
                        Image(systemName: "arrow.up").foregroundStyle(theme.colors.mint)
                        Spacer()
                        Text(verbatim: appearance.rate(sample.up))
                    }
                }
            }
            .font(theme.fonts.caption).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 9).padding(.vertical, 5).frame(width: readoutWidth)
            .background(.background, in: RoundedRectangle(cornerRadius: theme.metrics.fieldRadius))
            .overlay(RoundedRectangle(cornerRadius: theme.metrics.fieldRadius).stroke(theme.colors.line))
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
        HStack(spacing: 6) {
            Image(systemName: icon).font(theme.fonts.compactBody).foregroundStyle(color)
                .frame(width: 22, height: 22).background(color.opacity(0.1), in: Circle())
            let parts = model.settings.settings.appearance.rate(value).split(separator: " ", maxSplits: 1)
            Text(parts.first.map(String.init) ?? "—").monospacedDigit()
            if parts.count > 1 { Text(String(parts[1])).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted) }
        }.font(theme.fonts.metric).lineLimit(1).minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
