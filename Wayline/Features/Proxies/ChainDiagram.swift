import SwiftUI
import WaylineApplication
import WaylineDomain

struct ChainDiagram: View {
    @Environment(\.wayline) private var theme
    let personal: PersonalModel
    let chain: PersonalLibrary.Chain
    let relay, exit: ProxyNode
    let target: ServiceTarget
    let result: ChainMeasurement?
    let speed: KernelSettings.SpeedTest

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let compact = width < 580
            let size: CGFloat = compact ? 32 : 39
            let left = min(48, width * 0.07)
            let right = min(68, width * 0.115)
            let step = (width - left - right) / 3
            let gap = max(0, step - size - 28)
            let y: CGFloat = 24
            Group {
                Image(systemName: "laptopcomputer").resizable().scaledToFit()
                    .frame(width: size + 6, height: size)
                    .foregroundStyle(theme.colors.ink)
                    .position(x: left, y: y)
                connector(String(localized: "中转建连", table: "Proxies"), result?.relayMS, width: gap)
                    .position(x: left + 0.5 * step, y: y)
                    .help(String(localized: "中转代理建立到出口的通道所用时间。无法分段计时时显示 —。", table: "Proxies"))
                Group {
                    if chain.mode == .fixed { ServerRegionIcon(region: personal.region(relay), size: size) }
                    else {
                        Image(systemName: "point.3.connected.trianglepath.dotted").font(.title2)
                            .foregroundStyle(.white).frame(width: size, height: size).background(theme.colors.accent, in: Circle())
                    }
                }.position(x: left + step, y: y)
                connector(String(localized: "出口建连", table: "Proxies"), result?.exitMS, width: gap)
                    .position(x: left + 1.5 * step, y: y)
                    .help(String(localized: "中转通道就绪后，出口代理完成拨号所用时间。无法分段计时时显示 —。", table: "Proxies"))
                ServerRegionIcon(region: personal.region(exit), size: size)
                    .position(x: left + 2 * step, y: y)
                arrow(dotted: true).frame(width: gap)
                    .position(x: left + 2.5 * step, y: y)
                ServiceIcon(item: target, size: size)
                    .position(x: width - right, y: y)
            }
            Group {
                caption(String(localized: "本机"), "", compact)
                    .frame(width: left * 2).position(x: left, y: 72)
                caption(chain.mode == .fixed ? MemberIdentity.displayName(relay.name) : chain.mode.title,
                        chain.mode == .fixed ? String(localized: "前置中转 · ", table: "Proxies") + relay.source :
                            String(localized: "\(chain.relays.count) 个节点", table: "Proxies"), compact)
                    .frame(width: step - 6).position(x: left + step, y: 72)
                caption(MemberIdentity.displayName(exit.name), String(localized: "最终出口 · ", table: "Proxies") + exit.source, compact)
                    .frame(width: step - 6).position(x: left + 2 * step, y: 72)
                caption(target.name, String(localized: "测速目标", table: "Proxies"), compact)
                    .frame(width: min(2 * right, step - 6)).position(x: width - right, y: 72)
            }
        }.frame(height: 94)
    }

    private func caption(_ name: String, _ detail: String, _ compact: Bool) -> some View {
        VStack(spacing: 3) {
            Text(verbatim: name).font(compact ? theme.fonts.compactBody.bold() : theme.fonts.label)
            Text(verbatim: detail.isEmpty ? " " : detail).font(theme.fonts.caption)
                .foregroundStyle(theme.colors.muted)
        }.lineLimit(1).truncationMode(.middle).help([name, detail].joined(separator: " "))
    }

    private func connector(_ label: String, _ value: Int?, width: CGFloat) -> some View {
        VStack(spacing: 0) {
            Text(value.map { "\($0) ms" } ?? "—")
                .font(theme.fonts.body.weight(.semibold)).monospacedDigit()
                .foregroundStyle(theme.colors.latencyColor(value.map { speed.latencyLevel(milliseconds: $0) }))
                .frame(height: 18)
            arrow(dotted: false)
            Text(label).font(theme.fonts.caption).foregroundStyle(theme.colors.muted).frame(height: 18)
        }.lineLimit(1).frame(width: width)
    }

    private func arrow(dotted: Bool) -> some View {
        GeometryReader { geo in
            let end = geo.size.width
            Path { path in
                path.move(to: CGPoint(x: 0, y: 5))
                path.addLine(to: CGPoint(x: end, y: 5))
            }.stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: dotted ? [0.5, 4] : []))
            Path { path in
                path.move(to: CGPoint(x: end - 5, y: 0))
                path.addLine(to: CGPoint(x: end, y: 5))
                path.addLine(to: CGPoint(x: end - 5, y: 10))
            }.stroke(style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }.frame(height: 10).foregroundStyle(theme.colors.accent).accessibilityHidden(true)
    }
}
