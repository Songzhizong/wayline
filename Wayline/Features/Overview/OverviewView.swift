import SwiftUI
import WaylineApplication
import WaylineDomain

struct OverviewView: View {
    @Environment(\.wayline) private var theme
    @Bindable var model: OverviewModel
    let activity: MacPanel.Activity
    let openRules, openPorts: () -> Void

    let subscriptions: SubscriptionStore
    let openGuide: () -> Void
    let openProfile: () -> Void
    let openConnections: (UUID?) -> Void

    var body: some View {
        GeometryReader { geometry in
            let paused = activity.closed || activity.retainedPage == .overview
            let gap = theme.metrics.cardGap
            let width = max(0, geometry.size.width - 2 * theme.metrics.large)
            let statusWidth = max(284, (width - gap) * 0.44)
            let narrow = width < 850
            // Align the two right-hand cards when the network controls share the middle row.
            let rightWidth = (width - 2 * gap) * 0.40
            let middle: CGFloat = 216 + (model.mode == .global ? 30 : 0)
            let extra = narrow ? 98 + gap : 0
            let fixedHeight = 2 * theme.metrics.large + 2 * gap + middle + extra
            let available = geometry.size.height - fixedHeight
            // Leave room for the card title, column header and six compact rows.
            let detailHeight = 2 * theme.metrics.cardVertical + 8 * theme.metrics.list.compact
            let activityHeight = min(200, max(186, available - detailHeight))
            let bottomHeight = min(352, max(216, available - activityHeight))
            WaylineScrollView {
                if activity.suspended {
                    Color.clear.frame(height: activityHeight + bottomHeight + fixedHeight)
                } else {
                    VStack(spacing: gap) {
                        HStack(spacing: gap) {
                            WaylineCard(height: .fill) { StatusView(model: model, compact: statusWidth < 365, paused: paused, occluded: activity.occluded) }
                                .frame(width: statusWidth)
                            WaylineCard(height: .fill) {
                                if !activity.closed {
                                    TrafficView(model: model, activity: activity, paused: paused, open: { openConnections(nil) })
                                }
                            }
                        }.frame(height: activityHeight)

                        if narrow { network(compact: true).frame(height: 98) }
                        HStack(spacing: gap) {
                            if !narrow { network(compact: false).frame(width: (width - 2 * gap) * 0.26) }
                            WaylineCard(height: .fill) {
                                if !activity.closed {
                                    DistributionSummary(model: model, open: openConnections, openRules: openRules,
                                                        paused: paused || activity.occluded)
                                }
                            }
                            WaylineCard(height: .fill) { OverviewProfile(model: model, store: subscriptions, openGuide: openGuide, open: openProfile) }
                                .frame(width: narrow ? (width - gap) * 0.52 : rightWidth)
                        }.frame(height: middle)

                        HStack(spacing: gap) {
                            WaylineCard(height: .fill) {
                                if !activity.closed { RecentConnections(model: model, open: openConnections) }
                            }
                            WaylineCard(height: .fill) { ServicesView(model: model) }
                                .frame(width: max(286, rightWidth))
                        }.frame(height: bottomHeight)
                    }.padding(theme.metrics.large)
                }
            }
        }
        .font(theme.fonts.body)
        .foregroundStyle(theme.colors.ink)
    }

    private func network(compact: Bool) -> some View {
        WaylineCard(height: .fill) {
            let layout = compact ? AnyLayout(HStackLayout(spacing: theme.metrics.medium)) : AnyLayout(VStackLayout(spacing: 6))
            layout {
                VStack(alignment: .leading, spacing: 0) {
                    WaylineCardHeader(String(localized: "网络接入", table: "Overview"), size: .compact) {
                        Button(String(localized: "本地代理设置", table: "Overview"), systemImage: "gearshape", action: openPorts)
                            .buttonStyle(.waylineIcon).help(String(localized: "本地代理设置", table: "Overview"))
                    }
                    if compact || model.waitingForNetwork || model.waitingForProxy {
                        Text(model.runtimeNotice).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                            .lineLimit(2)
                    }
                }
                if compact { Divider() }
                VStack(spacing: 0) {
                    capture("系统代理", symbol: "desktopcomputer", color: .blue, mode: .system, value: $model.systemProxyEnabled)
                    Divider()
                    capture("TUN 模式", symbol: "globe", color: .indigo.mix(with: .purple, by: 0.45),
                            mode: .tun, value: $model.tunEnabled)
                }
                Divider()
                LocalPorts(model: model, open: openPorts)
            }
        }
    }

    private func capture(_ title: LocalizedStringKey, symbol: String, color: Color, mode: CaptureMode, value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            HStack(spacing: theme.metrics.small) {
                WaylineSymbolTile(symbol: symbol, color: color, compact: true)
                Text(title).lineLimit(1)
            }
        }
        .waylineSwitch(.compact, fillsWidth: true)
        .frame(maxHeight: .infinity)
        .disabled(!model.canToggle(mode))
        .help(model.runtimeNotice + " · " + model.captureHelp)
    }
}

private struct LocalPorts: View {
    @Environment(\.waylineNotify) private var notify
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let open: () -> Void

    var body: some View {
        let current = model.local?.status?.listeners
        let ports = current ?? model.settings.settings.proxy
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack(spacing: theme.metrics.small) {
                WaylineSymbolTile.localProxy
                Text("本地代理").font(theme.fonts.compactBody)
                Spacer()
                if current != nil && (model.power.capturing || !model.power.supportsSystem) {
                    Text("运行中").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                } else if model.power.supportsSystem {
                    Toggle("本地代理", isOn: Binding(get: { current != nil }, set: { enabled in
                        if enabled { model.settings.startLocal() } else { model.settings.stopPower() }
                    }))
                    .waylineSwitch(.compact).labelsHidden()
                    .disabled(model.power.capturing || model.power.stopping || model.settings.checkingPorts ||
                              (model.power.phase != .stopped && model.power.phase != .failed && model.power.phase != .localOnly))
                    .help(model.power.capturing ? String(localized: "请先停止网络接管", table: "Overview") : String(localized: "启动或停止本地代理", table: "Overview"))
                } else { Text("已保存").font(theme.fonts.caption).foregroundStyle(theme.colors.muted) }
            }.frame(height: 20)
            HStack(spacing: 3) {
                Menu {
                    if let http = ports.httpAddress { Button("HTTP  " + http, systemImage: "doc.on.doc") { notify.copy(http) } }
                    if let socks = ports.socksAddress { Button("SOCKS5  " + socks, systemImage: "doc.on.doc") { notify.copy(socks) } }
                    Button(String(localized: "复制取消终端代理命令"), systemImage: "terminal") {
                        notify.copy(ProxySettings.unsetTerminalCommand)
                    }.help(String(localized: "在当前终端清除小写代理变量，不会恢复之前的值。"))
                    Button(String(localized: "本地代理设置…", table: "Overview"), action: open)
                } label: {
                    Text(ports.httpAddress ?? ports.socksAddress ?? String(localized: "设置端口…", table: "Overview")).lineLimit(1).minimumScaleFactor(0.8)
                }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                Spacer(minLength: 0)
                if let address = ports.httpAddress ?? ports.socksAddress {
                    WaylineCopyButton(title: String(localized: "复制地址", table: "Overview")) { address }.buttonStyle(.waylineIcon).controlSize(.small)
                }
                if let command = ports.terminalCommand {
                    WaylineCopyButton(title: String(localized: "复制终端命令", table: "Overview"), symbol: "terminal") { command }.buttonStyle(.waylineIcon).controlSize(.small)
                }
            }.font(theme.fonts.compactBody).frame(height: theme.metrics.list.compact)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
