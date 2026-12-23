import SwiftUI
import WaylineApplication
import WaylineDomain

struct OverviewView: View {
    @Environment(\.wayline) private var theme
    @Bindable var model: OverviewModel
    let activity: MacPanel.Activity
    let openRules, openPorts: () -> Void
    let openProxies: () -> Void

    let subscriptions: SubscriptionStore
    let openProfile: () -> Void
    let openConnections: (UUID?) -> Void

    var body: some View {
        GeometryReader { geometry in
            let paused = activity.closed || activity.retainedPage == .overview
            let gap = theme.metrics.cardGap
            let width = max(0, geometry.size.width - 2 * theme.metrics.large)
            let statusWidth = max(284, (width - gap) * 0.492)
            let narrow = width < 850
            let modes: CGFloat = narrow ? 154 : 84
            let details: CGFloat = 158
            let routes: CGFloat = 216
            let gaps = 3 * gap
            let top = max(186, geometry.size.height - 2 * theme.metrics.large - gaps - modes - details - routes)
            let activityHeight = min(240, top)
            let bottomHeight = routes + min(136, top - activityHeight)
            WaylineScrollView {
                if activity.suspended {
                    Color.clear.frame(height: activityHeight + modes + details + bottomHeight + gaps).padding(theme.metrics.large)
                } else {
                    VStack(spacing: gap) {
                        HStack(spacing: gap) {
                            WaylineCard(height: .fill) { StatusView(model: model, compact: statusWidth < 365, paused: paused) }
                                .frame(width: statusWidth)
                            WaylineCard(height: .fill) {
                                TrafficView(model: model, activity: activity, paused: paused, open: { openConnections(nil) })
                            }
                        }.frame(height: activityHeight)

                        WaylineCard(height: .fill) {
                            let layout = narrow ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 16))
                            layout {
                                routing
                                HStack(spacing: 16) {
                                    capture
                                    LocalPorts(model: model, open: openPorts)
                                }
                            }
                        }.frame(height: modes)

                        HStack(spacing: gap) {
                            WaylineCard(height: .fill) {
                                DistributionSummary(model: model, open: openConnections, openProxies: openProxies)
                            }.frame(width: (width - gap) * 0.492)
                            WaylineCard(height: .fill) { OverviewProfile(model: model, store: subscriptions, open: openProfile) }
                        }.frame(height: details)

                        HStack(spacing: gap) {
                            WaylineCard(height: .fill) { RecentConnections(model: model, open: openConnections) }
                            WaylineCard(height: .fill) { ServicesView(model: model) }
                                .frame(width: max(286, (width - gap) * 0.432))
                        }.frame(height: bottomHeight)
                    }.padding(theme.metrics.large)
                }
            }
        }
        .font(theme.fonts.body)
        .foregroundStyle(theme.colors.ink)
    }

    private var routing: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                if model.mode == .global { GlobalExitMenu(model: model) }
                else { Text("其他流量").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted) }
                WaylineSegments(title: String(localized: "其他流量"), values: RoutingMode.allCases, selection: $model.mode,
                             disabledValue: model.profile.isEmpty ? .rule : nil) { $0.localizedTitle }
            }
            Divider()
            Button(action: openRules) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("个人规则").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    HStack {
                        Image(systemName: "arrow.triangle.branch").foregroundStyle(theme.colors.accent)
                        let empty = model.personal.value.rules.isEmpty && model.personal.failure == nil && !model.personal.paused
                        Text(empty ? String(localized: "未设置") : model.ruleStatus).lineLimit(1).help(model.ruleStatus)
                        Spacer(minLength: 2)
                        Image(systemName: "chevron.right").font(theme.fonts.caption)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).frame(maxWidth: 158)
        }.frame(maxWidth: .infinity)
    }

    private var capture: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("网络接管").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            WaylinePickerMenu(style: .inline) {
                Toggle("系统代理", isOn: $model.captureEnabled).disabled(!model.canToggleCapture)
                Toggle("TUN 模式", isOn: $model.prefersTUN).disabled(!model.canToggleTUN)
                    .help(model.tunHelp)
            } label: {
                HStack(spacing: 5) {
                    let active = model.local?.capture?.hasLease == true && model.local?.capture?.uncertain == false
                    Image(systemName: active ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(active ? theme.colors.success : theme.colors.muted)
                    Text(model.runtimeNotice == String(localized: "未接管系统网络") ? String(localized: "未接管 · ", table: "Overview") + model.capture.localizedTitle : model.runtimeNotice)
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                }
            }
            .help(model.runtimeNotice + " · " + model.tunHelp)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct GroupControls: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let openProxies: () -> Void
    let compact: Bool
    var body: some View {
        let data = model.proxies
        let favorites = data.shortcuts(primary: model.primaryID)
        VStack(alignment: .leading, spacing: 4) {
            WaylineCardHeader(String(localized: "常用策略组"), size: .compact) {
                Button(action: openProxies) {
                    HStack(spacing: 4) {
                        Text(favorites.isEmpty ? String(localized: "添加") : String(localized: "全部"))
                        Image(systemName: "chevron.right")
                    }
                }.buttonStyle(.waylineGhost).controlSize(.small)
            }
            if favorites.isEmpty {
                WaylineEmptyState(title: String(localized: "在代理页收藏策略组", table: "Overview"), size: .compact)
            }
            ForEach(Array(favorites.prefix(3).enumerated()), id: \.element.id) { index, group in
                let current = data.selectionLabel(group)
                HStack {
                    let emoji = group.name.first?.unicodeScalars.contains { $0.properties.isEmojiPresentation } == true
                    if !compact && !emoji {
                        let color = [theme.colors.accent, theme.colors.indigo, theme.colors.mint][index]
                        Image(systemName: ["globe","square.stack.3d.up.fill","square.grid.2x2.fill"][index])
                            .foregroundStyle(color).frame(width: 24, height: 24)
                            .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                    }
                    Text(group.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).help(group.name)
                    Menu {
                        ProxyChoices(model: model, snapshot: data, group: group)
                    } label: {
                        WaylinePickerLabel(style: .inline, fillsWidth: true, showsIndicator: group.mode == .select) {
                            data.memberLabel(group, personal: model.personal)
                        }.frame(minHeight: 30)
                    }
                    .menuStyle(.button).buttonStyle(WaylinePickerButtonStyle(style: .inline)).menuIndicator(.hidden)
                    .disabled(group.mode != .select)
                    .accessibilityLabel(group.name)
                    .accessibilityValue(current).help(current)
                    if let node = data.selected(group)?.node {
                        MemberDelay(node: node, nodes: model.nodes, speed: model.settings.settings.kernel.speedTest, compact: true)
                    }
                }.waylineListRow(.compact, interactive: false)
            }
        }
    }
}

struct ProxyChoices: View {
    let model: OverviewModel
    let snapshot: ProxySelection
    let group: ProxyGroup

    var body: some View {
        Picker(group.name, selection: Binding(get: { snapshot.selected(group)?.id ?? "" },
            set: { id in
                if let member = group.member(id: id) { model.select(member, in: group, using: snapshot) }
            })) {
            if snapshot.selected(group) == nil { Text(snapshot.selectionLabel(group)).tag("").disabled(true) }
            ForEach(group.displayMembers) { member in
                MemberIdentity(member, personal: model.personal).label(in: group).menuItem.tag(member.id)
            }
        }.pickerStyle(.inline).labelsHidden()
    }
}

private struct LocalPorts: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let open: () -> Void

    var body: some View {
        let current = model.local?.status?.listeners
        let ports = current ?? model.settings.settings.proxy
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("本地代理").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                Spacer()
                if model.power.supportsSystem {
                    Toggle("本地代理", isOn: Binding(get: { current != nil }, set: { enabled in
                        if enabled { model.settings.startLocal() } else { model.settings.stopPower() }
                    }))
                    .waylineSwitch(.compact).labelsHidden()
                    .disabled(model.power.capturing || model.power.stopping || model.settings.checkingPorts ||
                              (model.power.phase != .stopped && model.power.phase != .failed && model.power.phase != .localOnly))
                    .help(model.power.capturing ? String(localized: "请先关闭系统代理", table: "Overview") : String(localized: "启动或停止本地代理", table: "Overview"))
                } else if current == nil { Text("已保存").font(theme.fonts.caption).foregroundStyle(theme.colors.muted) }
            }.frame(height: 19)
            HStack(spacing: 3) {
                Menu {
                    if let http = ports.httpAddress { Button("HTTP  " + http, systemImage: "doc.on.doc") { WaylineClipboard.write(http) } }
                    if let socks = ports.socksAddress { Button("SOCKS5  " + socks, systemImage: "doc.on.doc") { WaylineClipboard.write(socks) } }
                    Button(String(localized: "本地代理设置…", table: "Overview"), action: open)
                } label: {
                    Text(ports.httpAddress ?? ports.socksAddress ?? String(localized: "设置端口…", table: "Overview")).lineLimit(1).minimumScaleFactor(0.8)
                }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                if let address = ports.httpAddress ?? ports.socksAddress {
                    WaylineCopyButton(title: String(localized: "复制地址", table: "Overview")) { address }.buttonStyle(.waylineIcon).controlSize(.small)
                }
                if let command = ports.terminalCommand {
                    WaylineCopyButton(title: String(localized: "复制终端命令", table: "Overview"), symbol: "terminal") { command }.buttonStyle(.waylineIcon).controlSize(.small)
                }
                Button(String(localized: "本地代理设置", table: "Overview"), systemImage: "gearshape", action: open)
                    .buttonStyle(.waylineIcon).controlSize(.small).help(String(localized: "本地代理设置", table: "Overview"))
            }.frame(height: 28)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
