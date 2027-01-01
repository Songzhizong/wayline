import SwiftUI

struct AnalysisWelcome: View {
    let session: AppSession
    @Environment(\.wayline) private var theme
    private var monitor: TrafficMonitor { session.traffic }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    AnalyticsIllustration()
                        .frame(maxWidth: geometry.size.height < 540 ? 480 : 620)
                        .padding(.bottom, 24)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { heading }
                        VStack(spacing: 8) { heading }
                    }
                    Text(analysisText("按本机应用和局域网来源 IP 记录流量，查看访问的服务和使用的出口。"))
                        .font(.system(size: 16)).foregroundStyle(theme.colors.muted)
                        .frame(maxWidth: 560).padding(.top, 14)
                    if monitor.failed {
                        Label(analysisText("网络统计不可用"), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(theme.colors.warning).padding(.top, 12)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) { actions }
                        VStack(spacing: 10) { actions }
                    }
                    .controlSize(.large).padding(.top, geometry.size.height < 540 ? 24 : 36)
                    if let usage = monitor.usage {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "lock.shield").accessibilityHidden(true)
                            Text(analysisText(usage.earliest == nil
                                ? "统计仅保存在本机，默认保留 30 天。网站明细需单独开启。"
                                : "历史数据仍按原保留期清理。重新开启后可查看，网站明细需单独开启。"))
                        }
                        .font(.body).foregroundStyle(theme.colors.muted)
                        .frame(maxWidth: 560).padding(.top, 22)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .background(theme.colors.card.opacity(0.86))
        .toolbar { WaylinePageHeader(page: .analysis, compact: true) { EmptyView() } }
    }

    @ViewBuilder private var heading: some View {
        Text(analysisText("了解流量去向"))
            .font(theme.fonts.compactWelcome).foregroundStyle(theme.colors.ink)
            .accessibilityAddTraits(.isHeader)
        Text(analysisText("实验性功能"))
            .font(.body.weight(.medium)).foregroundStyle(theme.colors.accent)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(theme.colors.accent.opacity(0.11), in: Capsule())
    }

    @ViewBuilder private var actions: some View {
        if monitor.failed {
            Button(analysisText("重试")) { Task { await monitor.change() } }
                .buttonStyle(.waylinePrimary).waylineLoading(monitor.busy)
        } else if monitor.usage != nil {
            Button {
                Task {
                    guard var prefs = monitor.usage?.preferences, !prefs.enabled else { return }
                    prefs.enabled = true
                    await monitor.change(prefs)
                }
            } label: {
                Text("启用网络分析", tableName: "Settings").frame(minWidth: 136)
            }
            .buttonStyle(.waylinePrimary).waylineLoading(monitor.busy)
        } else {
            ProgressView().controlSize(.small)
        }
        Button { session.navigation.show(.networkHistory) } label: {
            Text(analysisText("分析设置")).frame(minWidth: 96)
        }
        .buttonStyle(.waylineSecondary)
    }
}

private struct AnalyticsIllustration: View {
    @Environment(\.wayline) private var theme
    @Environment(\.colorScheme) private var scheme
    private var blue: Color { theme.colors.accent }
    private var green: Color { theme.colors.mint }
    private var surface: Color { scheme == .dark ? theme.colors.field : theme.colors.card }

    var body: some View {
        GeometryReader { proxy in
            let scale = proxy.size.width / 620
            ZStack {
                Canvas { context, _ in
                    for x in stride(from: 10, through: 610, by: 20) {
                        for y in stride(from: 10, through: 190, by: 20) {
                            let fade = 1 - pow(Double(x - 310) / 310, 2) - pow(Double(y - 100) / 125, 2)
                            let dot = CGRect(x: x, y: y, width: 2, height: 2)
                            context.fill(Path(ellipseIn: dot), with: .color(blue.opacity(max(0, fade) * 0.18)))
                        }
                    }
                    func route(_ color: Color, _ points: [CGPoint]) {
                        var path = Path()
                        path.move(to: points[0])
                        for (a, b) in zip(points, points.dropFirst()) {
                            let mid = (a.x + b.x) / 2
                            path.addCurve(to: b, control1: .init(x: mid, y: a.y), control2: .init(x: mid, y: b.y))
                        }
                        context.stroke(path, with: .color(color.opacity(0.8)),
                                       style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                    }
                    route(blue, [.init(x: 94, y: 42), .init(x: 166, y: 81)])
                    route(blue, [.init(x: 94, y: 100), .init(x: 166, y: 81), .init(x: 200, y: 81),
                                 .init(x: 270, y: 98), .init(x: 396, y: 98), .init(x: 494, y: 56), .init(x: 526, y: 56)])
                    route(green, [.init(x: 94, y: 158), .init(x: 200, y: 132), .init(x: 270, y: 106),
                                  .init(x: 396, y: 106), .init(x: 494, y: 144), .init(x: 526, y: 144)])
                    for (x, y, color) in [(200, 81, blue), (200, 132, green), (494, 56, blue), (494, 144, green)] {
                        let rect = CGRect(x: x - 5, y: y - 5, width: 10, height: 10)
                        context.fill(Path(ellipseIn: rect.insetBy(dx: -3, dy: -3)), with: .color(surface))
                        context.fill(Path(ellipseIn: rect), with: .color(color))
                    }
                }
                tile("safari.fill", blue).position(x: 61, y: 42)
                tile("square.grid.2x2.fill", blue).position(x: 61, y: 100)
                tile("video.fill", green).position(x: 61, y: 158)
                Image(systemName: "globe").font(.system(size: 42, weight: .light))
                    .foregroundStyle(blue).position(x: 562, y: 56)
                Image(systemName: "server.rack").font(.system(size: 40, weight: .light))
                    .foregroundStyle(green, theme.colors.muted).position(x: 562, y: 144)
                Capsule().fill(theme.colors.muted.opacity(0.6))
                    .frame(width: 56, height: 12).rotationEffect(.degrees(45)).offset(x: 46, y: 46)
                Circle().fill(surface)
                    .overlay { Circle().strokeBorder(theme.colors.line, lineWidth: 1) }
                    .frame(width: 94, height: 94)
                    .shadow(color: .black.opacity(0.16), radius: 8, y: 5)
                    .overlay {
                        HStack(alignment: .bottom, spacing: 4) {
                            ForEach(1...4, id: \.self) { n in
                                RoundedRectangle(cornerRadius: 2).fill(blue)
                                    .frame(width: 8, height: CGFloat(n * 7 + 6))
                            }
                        }
                    }
            }
            .frame(width: 620, height: 200)
            .scaleEffect(scale, anchor: .topLeading)
        }
        .aspectRatio(3.1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    private func tile(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol).font(.system(size: 29)).foregroundStyle(color)
            .frame(width: 46, height: 46)
            .background(surface, in: RoundedRectangle(cornerRadius: 11))
            .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(theme.colors.line, lineWidth: 0.6) }
            .shadow(color: .black.opacity(0.12), radius: 5, y: 3)
    }
}
