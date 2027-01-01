import SwiftUI
import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI

struct StatusView: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let compact: Bool
    var paused = false
    var occluded = false
    @ViewState private var details = false
    @ViewState private var consent = false
    private var inspection: ExitInspection { model.exitIP }
    private var enabled: Bool { model.local == nil || model.settings.state.detectExitIP == true }
    private var hidden: Bool { model.settings.state.hideExitIP == true }

    private var cardStatus: WaylineStatus {
        let status = model.runtimeStatus
        if model.local?.capture?.recoveryNeedsAttention == true { return .init(String(localized: "接管待核实", table: "Overview"), .warning) }
        guard status.tone == .success else { return status }
        let power = model.power
        if power.bothActive { return .init(String(localized: "系统代理 + TUN", table: "Overview"), .success) }
        if power.usingSystem { return .init(String(localized: "系统代理已开启", table: "Overview"), .success) }
        if power.usingTUN { return .init(String(localized: "TUN 已开启", table: "Overview"), .success) }
        return .init(String(localized: "仅本地代理"), .success)
    }

    @ViewBuilder private var duration: some View {
        if !paused, let start = model.started {
            Image(systemName: "clock")
            Text(timerInterval: start...Date.distantFuture, countsDown: false)
                .monospacedDigit().frame(width: 62, alignment: .leading)
                .help(String(localized: "运行时长", table: "Overview"))
        }
    }

    var body: some View {
        let status = cardStatus
        let request = ExitInspection.Key(path: model.exitLookupPath, enabled: enabled,
                                         refresh: inspection.refresh, network: inspection.network)
        VStack(alignment: .leading, spacing: 4) {
            WaylineCardHeader(compact ? String(localized: "状态", table: "Overview") : String(localized: "运行状态"), size: .compact) {
                WaylineStatusBadge(status, marker: .dot, size: .compact)
                    .minimumScaleFactor(0.8).help(status.title + " · " + model.runtimeNotice)
            } actions: {
                if !compact { duration }
                options
            }.font(theme.fonts.caption)
            HStack(spacing: 6) {
                if enabled {
                    if let address = inspection.address {
                        identity(address)
                    } else if inspection.loading {
                        WaylineLoadingState(String(localized: "正在检测出口…", table: "Overview"), style: .local, delayed: true)
                    } else if inspection.failed {
                        WaylineNotice(String(localized: "出口检测失败", table: "Overview"), kind: .error, inline: true)
                    } else {
                        WaylineStatusBadge(.init(String(localized: "等待网络就绪", table: "Overview"), .neutral), style: .text)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Button(String(localized: "开启出口 IP 检测…", table: "Overview")) { consent = true }
                            .buttonStyle(.waylineGhost).controlSize(.small)
                        Text("查看国家、网络组织和 IP 信誉", tableName: "Overview").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    }
                }
                Spacer(minLength: 0)
                Button { model.togglePower() } label: {
                    Image(systemName: "power")
                        .font(.system(size: compact ? 19 : 23, weight: .medium))
                        .frame(width: compact ? 44 : 56, height: compact ? 44 : 56)
                }
                .buttonStyle(CapturePowerStyle(tone: status.tone, captured: model.power.capturing,
                                               paused: paused || occluded))
                .accessibilityLabel(model.powerAction).help(model.powerAction)
            }.frame(maxHeight: .infinity)
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "globe").foregroundStyle(theme.colors.muted).accessibilityHidden(true)
                if !compact { Text(model.power.capturing ? String(localized: "检测出口", table: "Overview") : String(localized: "公网 IP", table: "Overview")) }
                let route = inspection.address?.route ?? model.runtimeNotice
                Text(route).foregroundStyle(theme.colors.ink).lineLimit(1).truncationMode(.middle).help(route)
                Spacer(minLength: 0)
                let refreshFailed = inspection.detected != nil && (inspection.failed || inspection.reportFailed)
                if compact && !refreshFailed { duration }
                if enabled {
                    if let time = inspection.detected, refreshFailed {
                        let label = inspection.failed ? String(localized: "刷新失败", table: "Overview") : String(localized: "信誉刷新失败", table: "Overview")
                        let last = inspection.failed ? time : inspection.checked ?? time
                        Text("\(label) · \(last, style: .time)")
                            .foregroundStyle(theme.colors.warning).fixedSize()
                            .help(String(localized: "\(label)，上次成功于 \(last.formatted())", table: "Overview"))
                    } else if let time = inspection.detected, !compact {
                        Text("IP.SB · ") + Text(time, style: .time)
                    }
                    Button { inspection.refresh += 1 } label: {
                        Image(systemName: "arrow.clockwise")
                    }.buttonStyle(.waylineIcon).controlSize(.small).waylineLoading(inspection.loading)
                    .help("重新检测").accessibilityLabel("重新检测").disabled(!request.ready)
                }
            }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted).padding(.top, 5)
        }
        .buttonStyle(.plain)
        .task(id: paused && enabled ? nil : request) {
            if !paused || !enabled { await inspection.monitor(request) }
        }
        .sheet(isPresented: $details) { ExitDetails(inspection: inspection, hidden: hidden) }
        .alert(String(localized: "开启出口 IP 检测？", table: "Overview"), isPresented: $consent) {
            Button("取消", role: .cancel) {}
            Button("开启") { model.settings.updateState { $0.detectExitIP = true } }
        } message: {
            Text("概览会向 IP.SB 查询公网 IP，并将该 IP 发给 IPLocate、IPQuery、ProxyCheck，必要时也会发给 ipapi.is。接管时通过内核分流查询。未接管时通过当前系统网络查询，包括仅本地代理运行时。可随时在运行状态菜单关闭。", tableName: "Overview")
        }
    }

    private func identity(_ address: ExitAddress) -> some View {
        HStack(alignment: .top, spacing: compact ? 6 : 10) {
            if let country = address.country {
                ExitFlag(country: country, size: compact ? 28 : 36)
                    .padding(.top, 4)
            }
            VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                HStack(spacing: 7) {
                    Button { details = true } label: {
                        Text(hidden ? "•••.•••.•••.•••" : address.ip)
                            .font(compact ? theme.fonts.cardTitle : theme.fonts.metric)
                            .lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.74)
                    }.help(hidden ? String(localized: "出口 IP 详情", table: "Overview") : address.ip)
                    if !hidden {
                        WaylineCopyButton(title: String(localized: "复制 IP", table: "Overview")) { address.ip }
                            .labelStyle(.iconOnly).foregroundStyle(theme.colors.muted)
                    }
                }
                let regionLayout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: theme.metrics.titleGap))
                                           : AnyLayout(HStackLayout(spacing: 5))
                regionLayout {
                    Text(address.region ?? String(localized: "未知")).lineLimit(1).font(theme.fonts.compactBody)
                    if let quality = inspection.quality {
                        Button { details = true } label: { ExitBadges(quality: quality, full: false) }
                            .help(String(localized: "查看各来源和评分依据", table: "Overview"))
                    } else if inspection.loading { WaylineLoadingState(String(localized: "正在检测 IP 信誉", table: "Overview"), style: .inline) }
                }
                Text(address.network ?? String(localized: "组织未知", table: "Overview")).font(theme.fonts.compactBody)
                    .lineLimit(1).foregroundStyle(theme.colors.muted).help(address.summary)
            }
        }.frame(maxWidth: compact ? 175 : 260, alignment: .leading)
    }

    private var options: some View {
        Menu {
            if enabled {
                Button(String(localized: "出口 IP 详情", table: "Overview")) { details = true }.disabled(inspection.address == nil)
                Toggle(String(localized: "隐藏 IP", table: "Overview"), isOn: Binding(get: { hidden }, set: { value in
                    model.settings.updateState { $0.hideExitIP = value }
                }))
            }
            if model.local != nil {
                Button(enabled ? String(localized: "关闭出口 IP 检测", table: "Overview") : String(localized: "开启出口 IP 检测…", table: "Overview")) {
                    if enabled {
                        inspection.disable()
                        model.settings.updateState { $0.detectExitIP = false }
                    }
                    else { consent = true }
                }
            }
        } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize().accessibilityLabel(String(localized: "运行状态选项", table: "Overview"))
    }
}

extension ExitAddress {
    var region: String? {
        country.map { Locale.current.localizedString(forRegionCode: $0) ?? $0 }
    }
    var network: String? { organization ?? asn }
    var summary: String {
        let parts = [region, network].compactMap { $0 }
        return parts.isEmpty ? String(localized: "地区及组织未知", table: "Overview") : parts.joined(separator: "  ·  ")
    }
}

struct ExitBadges: View {
    let quality: ExitQuality
    let full: Bool
    var body: some View {
        HStack(spacing: 5) {
            WaylineTag(quality.kind?.localizedTitle ?? String(localized: "未知"))
            if let score = quality.score, let grade = quality.grade {
                let tone: WaylineStatusTone = score >= 80 ? .success : score >= 50 ? .warning : .error
                WaylineStatusBadge(.init(full ? String(localized: "\(grade) · \(score) 分", table: "Overview") : grade, tone), size: .compact)
            } else { WaylineTag(String(localized: "未评级", table: "Overview")) }
        }.fixedSize()
    }

}

private struct CapturePowerStyle: ButtonStyle {
    @Environment(\.wayline) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hovered = false
    let tone: WaylineStatusTone
    let captured: Bool
    let paused: Bool

    private var tint: Color {
        switch tone {
        case .warning: theme.colors.warning
        case .error: theme.colors.error
        case .progress: theme.colors.action
        default: captured ? theme.colors.action : .gray
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        let animate = !reduceMotion && !paused
        configuration.label
            .foregroundStyle(.white)
            .background(tint.gradient, in: Circle())
            .background {
                if captured && tone == .success {
                    let halo = Circle().fill(EllipticalGradient(
                        colors: [.cyan.opacity(0.62), tint.opacity(0.24), tint.opacity(0)],
                        center: .center, startRadiusFraction: 0.25, endRadiusFraction: 0.5
                    )).padding(-15)
                    if animate {
                        halo.phaseAnimator([false, true]) { glow, bright in
                            glow.scaleEffect(bright ? 1 : 0.88)
                                .opacity(bright || hovered ? 1 : 0.6)
                        } animation: { _ in .easeInOut(duration: 1.5) }
                    } else {
                        halo.opacity(0.7)
                    }
                }
            }
            .overlay {
                if tone == .progress {
                    CaptureProgressRing(animate: animate)
                }
            }
            .contentShape(Circle())
            .scaleEffect(reduceMotion ? 1 : configuration.isPressed ? 0.95 : hovered ? 1.04 : 1)
            .brightness(configuration.isPressed ? -0.1 : hovered ? 0.05 : 0)
            .animation(animate ? .easeOut(duration: 0.14) : nil, value: hovered)
            .animation(animate ? .easeOut(duration: 0.12) : nil, value: configuration.isPressed)
            .onHover { hovered = $0 }
    }
}

private struct CaptureProgressRing: View {
    @Environment(\.wayline) private var theme
    @ViewState private var spinning = false
    let animate: Bool

    var body: some View {
        Circle().trim(from: 0, to: 0.72)
            .stroke(theme.colors.action, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .padding(-4)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .animation(animate ? .linear(duration: 1).repeatForever(autoreverses: false) : nil, value: spinning)
            .onChange(of: animate, initial: true) { spinning = animate }
    }
}
