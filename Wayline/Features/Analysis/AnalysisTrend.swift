import Charts
import SwiftUI
import WaylinePersistence

struct AnalysisTrend: View {
    @Environment(\.wayline) private var theme
    let snapshot: AnalysisSnapshot
    @ViewState private var plotWidth: CGFloat = 0
    let select: (DateInterval) -> Void
    @ViewState private var hover: Date?
    @ViewState private var drag: DateInterval?
    private var report: TrafficReport { snapshot.timeline }
    private var step: TimeInterval { snapshot.series.step }
    private var start: Date { snapshot.series.start }
    private var end: Date { max(start.addingTimeInterval(step), snapshot.range.end) }

    private var intervalLabel: String {
        let unit: UnitDuration = step >= 3600 ? .hours : .minutes
        return Measurement(value: step, unit: UnitDuration.seconds).converted(to: unit)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided))
    }

    private var tick: Int {
        let peak = snapshot.series.points.reduce(0) { max($0, $1.up, $1.down) }
        let half = max(1, Double(peak) / 2)
        let unit = pow(10.0, floor(log10(half)))
        return Int(ceil(half / unit) * unit)
    }

    @ChartContentBuilder
    private func curve(_ key: KeyPath<AnalysisSeries.Point, Int> & Sendable,
                       group: KeyPath<AnalysisSeries.Point, Int> & Sendable,
                       label: String, color: Color, upload: Bool) -> some ChartContent {
        let values = snapshot.series.points
        AreaPlot(values, x: .value("t", \.time), y: .value(label, key),
                 series: .value("g", group), stacking: .unstacked)
            .foregroundStyle(.linearGradient(colors: [color.opacity(0.25), .clear],
                                             startPoint: upload ? .top : .bottom, endPoint: upload ? .bottom : .top))
            .interpolationMethod(.monotone)
        LinePlot(values, x: .value("t", \.time), y: .value(label, key), series: .value("g", group))
            .foregroundStyle(color).interpolationMethod(.monotone)
        PointPlot(values, x: .value("t", \.time), y: .value(label, key))
            .foregroundStyle(color).symbolSize(values.count < 24 ? 18 : 5)
    }

    var body: some View {
        let values = snapshot.series.points
        let interval = tick
        let upload = analysisText("上传")
        let download = analysisText("下载")
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(analysisText("流量趋势")).font(theme.fonts.contentTitle)
                Spacer()
                Text("● " + upload).foregroundStyle(theme.colors.mint)
                Text("● " + download).foregroundStyle(theme.colors.accent)
                Text(intervalLabel).foregroundStyle(.secondary)
            }
            Chart {
                if snapshot.series.usesBars(width: plotWidth, end: end) {
                    ForEach(values, id: \.time) { point in
                        let duration = min(step, end.timeIntervalSince(point.time))
                        let left = point.time.addingTimeInterval(duration * 0.12)
                        let right = point.time.addingTimeInterval(duration * 0.88)
                        RectangleMark(xStart: .value("t", left), xEnd: .value("t", right),
                                      yStart: .value("bytes", 0), yEnd: .value(upload, point.up))
                            .foregroundStyle(theme.colors.mint).cornerRadius(1)
                        RectangleMark(xStart: .value("t", left), xEnd: .value("t", right),
                                      yStart: .value("bytes", 0), yEnd: .value(download, point.downloadY))
                            .foregroundStyle(theme.colors.accent).cornerRadius(1)
                    }
                } else {
                    curve(\.up, group: \.uploadGroup, label: upload, color: theme.colors.mint, upload: true)
                    curve(\.downloadY, group: \.group, label: download, color: theme.colors.accent, upload: false)
                }
                if let hover { RuleMark(x: .value("t", hover)).foregroundStyle(.secondary) }
                if let drag {
                    RectangleMark(xStart: .value("a", drag.start), xEnd: .value("b", drag.end))
                        .foregroundStyle(theme.colors.accent.opacity(0.14))
                }
            }
            .chartPlotStyle { plot in
                plot.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { plotWidth = $0 }
            }
            .chartXScale(domain: start...end)
            .chartYScale(domain: (-2 * interval)...(2 * interval))
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 5)) { tick in
                    AxisValueLabel {
                        if let date = tick.as(Date.self) {
                            Text(snapshot.range.duration <= 86400 ? date.formatted(.dateTime.hour().minute()) :
                                 date.formatted(.dateTime.month(.defaultDigits).day()))
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: [-2 * interval, -interval, 0, interval, 2 * interval]) { tick in
                    if tick.as(Int.self) == 0 {
                        AxisGridLine().foregroundStyle(.secondary)
                    } else {
                        AxisGridLine(stroke: StrokeStyle(dash: [3, 3]))
                    }
                    AxisValueLabel { if let value = tick.as(Int.self) { Text(value == 0 ? "0" : trafficSize(abs(value))) } }
                }
            }
            .chartOverlay { proxy in overlay(proxy) }
            // Give Charts one positive series per direction for accessibility and audio graphs.
            .accessibilityRepresentation {
                Chart {
                    LinePlot(values, x: .value("t", \.time), y: .value(upload, \.up), series: .value("g", \.uploadGroup))
                    LinePlot(values, x: .value("t", \.time), y: .value(download, \.down), series: .value("g", \.group))
                }
            }
            if !report.gaps.isEmpty || report.partial && snapshot.range.end < Date.now.addingTimeInterval(-60) {
                Label(analysisText("记录有缺口或边缘时段不完整"), systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
        }.font(.callout)
    }

    private func bucket(_ x: CGFloat, _ plot: CGRect) -> Date {
        let ratio = min(0.999999, max(0, (x - plot.minX) / max(1, plot.width)))
        return start.addingTimeInterval(floor(end.timeIntervalSince(start) * ratio / step) * step)
    }

    private func overlay(_ proxy: ChartProxy) -> some View {
        GeometryReader { geometry in
            if let anchor = proxy.plotFrame {
                let plot = geometry[anchor]
                Color.clear.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case let .active(point) = phase, plot.contains(point) { hover = bucket(point.x, plot) }
                        else { hover = nil }
                    }
                    .gesture(DragGesture(minimumDistance: 3).onChanged { value in
                        let a = bucket(value.startLocation.x, plot), b = bucket(value.location.x, plot)
                        drag = .init(start: min(a, b), end: min(end, max(a, b).addingTimeInterval(step)))
                    }.onEnded { _ in
                        if let drag {
                            // Pin the live bucket to its boundary so a subsequent query keeps it.
                            let resolution = Double(report.resolution)
                            let upper = ceil(drag.end.timeIntervalSince1970 / resolution) * resolution
                            select(DateInterval(start: drag.start, end: Date(timeIntervalSince1970: upper)))
                        }
                        drag = nil
                        hover = nil
                    })
                if let hover, hover >= start, hover < end {
                    let range = DateInterval(start: hover, end: min(end, hover.addingTimeInterval(step)))
                    let row = snapshot.series.points.first { $0.time == hover }
                    VStack(alignment: .leading) {
                        Text((drag ?? range).analysisLabel)
                        if let row, drag == nil {
                            Text("↓ " + trafficSize(row.down) + "   ↑ " + trafficSize(row.up))
                        } else if drag == nil { Text(analysisText("此范围暂无记录")) }
                        if report.gaps.contains(where: { $0.intersects(drag ?? range) }) { Text(analysisText("记录有缺口")) }
                    }.font(.caption).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .frame(maxWidth: .infinity, alignment: hover.timeIntervalSince(start) > end.timeIntervalSince(start) / 2 ? .leading : .trailing)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}
