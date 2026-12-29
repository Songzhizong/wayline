import Charts
import SwiftUI
import WaylinePersistence

struct AnalysisTrend: View {
    @Environment(\.wayline) private var theme
    let snapshot: AnalysisSnapshot
    var bars = false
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

    var body: some View {
        let values = snapshot.series.points
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(analysisText("流量趋势")).font(theme.fonts.contentTitle)
                Spacer()
                Text("● " + analysisText("下载")).foregroundStyle(theme.colors.accent)
                Text("● " + analysisText("上传")).foregroundStyle(theme.colors.mint)
                Text(intervalLabel).foregroundStyle(.secondary)
            }
            Chart {
                if bars {
                    ForEach(values, id: \.time) { point in
                        let duration = min(step, end.timeIntervalSince(point.time))
                        RectangleMark(xStart: .value("t", point.time.addingTimeInterval(duration * 0.12)),
                                      xEnd: .value("t", point.time.addingTimeInterval(duration * 0.46)),
                                      yStart: .value("bytes", 0), yEnd: .value(analysisText("下载"), point.down))
                            .foregroundStyle(theme.colors.accent).cornerRadius(2)
                        RectangleMark(xStart: .value("t", point.time.addingTimeInterval(duration * 0.54)),
                                      xEnd: .value("t", point.time.addingTimeInterval(duration * 0.88)),
                                      yStart: .value("bytes", 0), yEnd: .value(analysisText("上传"), point.up))
                            .foregroundStyle(theme.colors.mint).cornerRadius(2)
                    }
                } else {
                    AreaPlot(values, x: .value("t", \.time), y: .value(analysisText("下载"), \.down),
                             series: .value("g", \.group))
                        .foregroundStyle(.linearGradient(colors: [theme.materials.chartFill, .clear], startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LinePlot(values, x: .value("t", \.time), y: .value(analysisText("下载"), \.down), series: .value("g", \.group))
                        .foregroundStyle(theme.colors.accent).interpolationMethod(.monotone)
                    LinePlot(values, x: .value("t", \.time), y: .value(analysisText("上传"), \.up), series: .value("g", \.uploadGroup))
                        .foregroundStyle(theme.colors.mint).interpolationMethod(.monotone)
                    PointPlot(values, x: .value("t", \.time), y: .value(analysisText("下载"), \.down))
                        .foregroundStyle(theme.colors.accent).symbolSize(values.count < 24 ? 20 : 4)
                    PointPlot(values, x: .value("t", \.time), y: .value(analysisText("上传"), \.up))
                        .foregroundStyle(theme.colors.mint).symbolSize(values.count < 24 ? 20 : 4)
                }
                if let hover { RuleMark(x: .value("t", hover)).foregroundStyle(.secondary) }
                if let drag {
                    RectangleMark(xStart: .value("a", drag.start), xEnd: .value("b", drag.end))
                        .foregroundStyle(theme.colors.accent.opacity(0.14))
                }
            }
            .chartXScale(domain: start...end)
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
                AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { tick in
                    AxisGridLine(stroke: StrokeStyle(dash: [3, 3]))
                    AxisValueLabel { if let value = tick.as(Int.self) { Text(trafficSize(value)) } }
                }
            }
            .chartOverlay { proxy in overlay(proxy) }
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
