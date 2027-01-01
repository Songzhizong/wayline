import SwiftUI
import WaylineDomain
import WaylinePersistence

struct TrafficBar: View {
    let value, maximum: Int
    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(Color.secondary.opacity(0.12)).overlay(alignment: .leading) {
                Capsule().fill(Color.accentColor).frame(width: geometry.size.width * CGFloat(value) / CGFloat(max(1, maximum)))
            }
        }.frame(height: 5).accessibilityHidden(true)
    }
}

struct AnalysisOverview: View {
    @Environment(\.wayline) private var theme
    let snapshot: AnalysisSnapshot
    let labels: AnalysisLabels
    let state: AnalysisNavigation
    let width: CGFloat
    @ViewState private var counts = false
    private var wide: Bool { width >= 940 }
    private var sourceCounts: String {
        let lan = snapshot.apps.lanCount
        let local = snapshot.apps.identifiedCount - lan
        return analysisText("本机") + " " + local.formatted() + " · " + analysisText("局域网 IP") + " " + lan.formatted()
    }

    var body: some View {
        @Bindable var navigation = state
        WaylineScrollView {
            VStack(spacing: 14) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: wide ? 4 : 2), spacing: 14) {
                    metric("总流量", "arrow.up.arrow.down", .blue, trafficSize(snapshot.total),
                           "↓ " + trafficSize(snapshot.results.reduce(0) { $0 + $1.downloaded }) +
                           "   ↑ " + trafficSize(snapshot.results.reduce(0) { $0 + $1.uploaded }))
                    metric("代理流量", "paperplane.fill", .indigo, trafficSize(snapshot.proxy),
                           analysisText("代理占比") + "  " + trafficShare(snapshot.proxy, of: snapshot.total))
                    metric("活跃来源", "square.grid.2x2.fill", .teal, snapshot.apps.identifiedCount.formatted(), sourceCounts)
                        .help(analysisText("访问目标") + "  " + (snapshot.targets.identifiedCount == 0
                              ? analysisText("未记录") : snapshot.targets.identifiedCount.formatted()))
                    metric("新建连接", "point.3.connected.trianglepath.dotted", .orange, snapshot.connections.formatted(),
                           analysisText("已记录失败") + "  " + snapshot.failures.formatted())
                }.id("metrics")
                let layout = wide ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 14))
                layout {
                    WaylineCard {
                        AnalysisTrend(snapshot: snapshot) { state.query.zoom = $0 }.frame(height: 215)
                    }
                    WaylineCard { distribution.frame(height: 215) }.frame(width: wide ? max(width * 0.37, 355) : nil)
                }.id("trend")
                if wide {
                    HStack(spacing: 14) {
                        ranking(.app, snapshot.apps.rows)
                        ranking(.service, snapshot.services)
                        ranking(.path, snapshot.outlets)
                    }.id("apps")
                } else {
                    ranking(.app, snapshot.apps.rows).id("apps")
                    ranking(.service, snapshot.services).id("services")
                    ranking(.path, snapshot.outlets).id("paths")
                }
            }.scrollTargetLayout().padding(16)
        }.scrollPosition(id: $navigation.detailPosition)
    }

    private func metric(_ title: String, _ symbol: String, _ color: Color, _ value: String, _ note: String) -> some View {
        WaylineCard {
            HStack {
                Image(systemName: symbol).foregroundStyle(.white).frame(width: 25, height: 25)
                    .background(color.gradient, in: RoundedRectangle(cornerRadius: 7))
                Text(analysisText(title)).font(.headline)
            }
            Text(value).font(.system(size: 27, weight: .semibold)).monospacedDigit()
            Text(note).font(.callout).foregroundStyle(.secondary)
        }.lineLimit(1).minimumScaleFactor(0.75)
    }

    private func amount(_ row: TrafficSummary) -> Int { counts ? row.connections : row.bytes }
    private func color(_ key: String) -> Color {
        switch Connection.Result(rawValue: key) {
        case .proxy: theme.colors.accent
        case .direct: theme.colors.mint
        case .reject: .red
        default: .gray
        }
    }

    private var distribution: some View {
        let rows = snapshot.results.filter { counts || $0.key != Connection.Result.reject.rawValue }
        let total = rows.reduce(0) { $0 + amount($1) }
        let proxy = rows.first { $0.key == Connection.Result.proxy.rawValue }.map(amount) ?? 0
        return VStack(spacing: 12) {
            HStack {
                Text(analysisText("流量分流")).font(theme.fonts.contentTitle)
                Spacer()
                WaylineSegments(title: analysisText("流量分流"), values: [false, true], selection: $counts) {
                    analysisText($0 ? "连接数" : "流量")
                }.controlSize(.small).frame(width: 170)
            }
            HStack(spacing: 16) {
                // The adjacent buttons carry each segment's accessible label and exact value.
                Canvas { context, size in
                    guard total > 0 else { return }
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    let radius = min(center.x, center.y)
                    let width = radius * 0.27
                    var start = -90.0
                    for row in rows where amount(row) > 0 {
                        let sweep = 360 * Double(amount(row)) / Double(total)
                        let gap = sweep == 360 ? 0 : min(1, sweep / 4)
                        var arc = Path()
                        arc.addArc(center: center, radius: radius - width / 2,
                                   startAngle: .degrees(start + gap), endAngle: .degrees(start + sweep - gap),
                                   clockwise: false)
                        context.stroke(arc, with: .color(color(row.key)), lineWidth: width)
                        start += sweep
                    }
                }.frame(width: 147, height: 147)
                .overlay {
                    VStack {
                        Text(trafficShare(proxy, of: total)).font(.title3.bold())
                        Text(analysisText("代理占比")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                VStack(spacing: 12) {
                    ForEach(rows, id: \.key) { row in
                        Button {
                            state.query.filter(.result, row.key)
                        } label: {
                            HStack {
                                Circle().fill(color(row.key)).frame(width: 8, height: 8)
                                Text(labels.name(.result, row.key))
                                Spacer()
                                Text(counts ? row.connections.formatted() : trafficSize(row.bytes)).monospacedDigit()
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    Divider()
                    HStack { Text(analysisText("合计")); Spacer(); Text(counts ? total.formatted() : trafficSize(total)) }
                        .foregroundStyle(.secondary)
                }.lineLimit(1).minimumScaleFactor(0.75)
            }
        }
    }

    private func ranking(_ field: TrafficDimension, _ rows: [TrafficSummary]) -> some View {
        WaylineCard {
            VStack(spacing: 12) {
                HStack {
                    Text(analysisText(field == .app ? "来源排行" : field == .service ? "服务排行" : "代理出口排行")).font(theme.fonts.contentTitle)
                    Spacer()
                    Button(analysisText("全部") + " ›") {
                        state.open(field)
                    }.buttonStyle(.link)
                }
                if rows.isEmpty { Text(analysisText("此范围暂无记录")).foregroundStyle(.secondary) }
                ForEach(rows, id: \.key) { row in
                    Button {
                        state.open(field, key: row.key)
                    } label: {
                        HStack(spacing: 9) {
                            if field == .app {
                                labels.icon(.app, row.key, size: 24)
                            } else if field == .service {
                                RoutingLogo(service: labels.model.personal.value.services.service(row.key), size: 21)
                            } else {
                                Image(systemName: "network").foregroundStyle(theme.colors.accent).frame(width: 22)
                            }
                            Text(labels.name(field, row.key)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            TrafficBar(value: row.bytes, maximum: rows.first?.bytes ?? 0).frame(maxWidth: 78)
                            Text(trafficSize(row.bytes)).monospacedDigit().frame(minWidth: 68, alignment: .trailing).fixedSize()
                        }.frame(height: 27).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(labels.name(field, row.key))
                }
            }.frame(minHeight: wide ? 217 : nil, alignment: .top)
        }
    }
}
