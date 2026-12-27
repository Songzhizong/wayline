import Charts
import SwiftUI
import WaylineBridgeMihomo
import WaylineDomain

extension DNSModel {
    var cacheHitRate: String {
        !hasStatistics || total == 0 ? "—" : (Double(hits) / Double(total)).formatted(.percent.precision(.fractionLength(1)))
    }
}

extension DNSPage {
    @ViewBuilder func overview(width: CGFloat) -> some View {
        protection
        if width >= 900 {
            HStack(alignment: .top, spacing: m.cardGap) {
                VStack(spacing: m.cardGap) {
                    statistics
                    recentQueries
                }
                VStack(spacing: m.cardGap) {
                    policy
                    serverSummary
                }
                .frame(width: floor((width - m.cardGap) * 0.4))
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            statistics
            recentQueries
            if compact {
                policy
                serverSummary
            } else {
                HStack(spacing: m.cardGap) { policy; serverSummary }
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var protection: some View {
        let state = model.protection
        let status = Self.protectionStatus(state)
        let color = status.tone.color(c)
        let scope = state.tunMode ? dnsStrategies[settings.strategy] : dnsScopes[settings.scope]
        let details = [scope ?? "", model.network.service, String(localized: "真实 IP", table: "DNS"),
                       state.tunMode ? (model.tunIPv6Resolution ? "A / AAAA" : "A") : ""]
            .filter { !$0.isEmpty }.joined(separator: "  ·  ")
        let title = switch state {
        case .enabled: String(localized: "DNS 保护已开启", table: "DNS")
        case .off: String(localized: "DNS 保护未开启", table: "DNS")
        default: String(localized: "DNS 保护 · \(status.title)", table: "DNS")
        }
        let summary = HStack(spacing: m.medium) {
            Image(systemName: status.tone == .success ? "checkmark.shield" : "shield")
                .font(f.featureSymbol).foregroundStyle(color)
                .frame(width: m.detailIcon, height: m.detailIcon)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: m.groupRadius))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: m.titleGap) {
                Text(title).font(f.cardTitle).accessibilityAddTraits(.isHeader)
                Text(details).font(f.compactBody).foregroundStyle(c.muted).lineLimit(2).help(details)
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: m.large) {
                summary
                Spacer(minLength: 0)
                protectionActions
            }
            VStack(alignment: .leading, spacing: m.medium) {
                summary
                protectionActions.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, m.cardInset).padding(.vertical, m.cardVertical)
        .waylineCardSurface(tint: status.tone == .success ? c.mint.opacity(0.42) : nil)
    }

    private var protectionActions: some View {
        let count = protectedSuffixCount
        let hint = count > 0 ? String(localized: "内网域名保护 · \(count) 个后缀", table: "DNS")
                             : String(localized: "VPN 分域 · 暂未识别内网后缀", table: "DNS")
        let toggle = model.switchedOn ? String(localized: "关闭 DNS 保护", table: "DNS")
                                      : String(localized: "开启 DNS 保护", table: "DNS")
        return HStack(spacing: m.large) {
            Button { panel = .advanced("VPN 与局域网") } label: {
                HStack(spacing: 4) {
                    Text("VPN 分域", tableName: "DNS")
                    Image(systemName: "chevron.right").font(f.caption).accessibilityHidden(true)
                }
            }.buttonStyle(.waylineGhost).help(hint).accessibilityHint(hint)
            Button { panel = .advanced("保护与解析") } label: {
                HStack(spacing: 4) {
                    Text("保护范围", tableName: "DNS")
                    Image(systemName: "chevron.right").font(f.caption).accessibilityHidden(true)
                }
            }.buttonStyle(.waylineSecondary)
            if !model.tunMode {
                Button(action: model.toggle) {
                    Image(systemName: "power").font(f.dialogTitle).foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(model.switchedOn ? c.accent : c.muted, in: Circle())
                }
                .buttonStyle(.plain).disabled(!model.canToggle)
                .accessibilityLabel(toggle).help(toggle)
            }
        }.controlSize(.regular).fixedSize()
    }

    private var statistics: some View {
        WaylineCard {
            WaylineCardHeader(String(localized: "查询趋势", table: "DNS")) {
                Text("本次运行", tableName: "DNS").foregroundStyle(c.muted)
            }
            HStack(spacing: m.large) {
                statistic(String(localized: "查询次数", table: "DNS"), model.hasStatistics ? model.total.formatted() : "—")
                Divider()
                statistic(String(localized: "缓存命中率", table: "DNS"), model.cacheHitRate)
                Divider()
                statistic(String(localized: "缓存条目", table: "DNS"), model.hasStatistics ? model.size.formatted() : "—")
            }.fixedSize(horizontal: false, vertical: true)
            if model.unavailableStatistics {
                Text("TUN 会话统计暂不可用", tableName: "DNS")
                    .foregroundStyle(c.muted).frame(maxWidth: .infinity, minHeight: 126)
            } else {
                queryTrend.frame(height: 126)
            }
        }
    }

    private func statistic(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(f.compactBody.weight(.medium)).foregroundStyle(c.muted)
            Text(value).font(f.metric).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var queryTrend: some View {
        let points = model.hasStatistics ? model.trend : []
        let time = String(localized: "时间")
        let count = String(localized: "查询次数", table: "DNS")
        return Chart {
            ForEach(points, id: \.time) { point in
                AreaMark(x: .value(time, point.time), y: .value(count, point.count))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(.linearGradient(colors: [theme.materials.chartFill, c.accent.opacity(0.03)],
                                                     startPoint: .top, endPoint: .bottom))
                LineMark(x: .value(time, point.time), y: .value(count, point.count))
                    .interpolationMethod(.monotone).foregroundStyle(c.accent)
            }
            if let last = points.last {
                PointMark(x: .value(time, last.time), y: .value(count, last.count))
                    .symbolSize(32).foregroundStyle(c.accent)
            }
        }
        .chartYScale(domain: 0...max(3, points.map(\.count).max() ?? 0))
        .chartXScale(range: .plotDimension(padding: 4))
        .chartYScale(range: .plotDimension(padding: 4))
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine(stroke: StrokeStyle(dash: [3, 3])).foregroundStyle(theme.materials.divider)
                if let count = value.as(Int.self) {
                    AxisValueLabel { Text(count.formatted()).font(f.caption).monospacedDigit().foregroundStyle(c.muted) }
                }
            }
        }
        .chartXAxis {
            if points.count > 1 {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    if let date = value.as(Date.self) {
                        AxisValueLabel(centered: false) {
                            Text(date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
                                .font(f.caption).monospacedDigit().foregroundStyle(c.muted)
                        }
                    }
                }
            }
        }
        .overlay {
            if points.isEmpty { Text("暂无数据", tableName: "DNS").foregroundStyle(c.muted) }
        }
        .accessibilityLabel(String(localized: "近期查询量", table: "DNS"))
    }

    private var policy: some View {
        WaylineCard(height: .fill) {
            WaylineCardHeader(String(localized: "解析策略", table: "DNS")) {
                Button { panel = .policy } label: {
                    HStack(spacing: 4) {
                        Text(dnsStrategies[settings.strategy] ?? "")
                        Image(systemName: "chevron.down").accessibilityHidden(true)
                    }
                }.buttonStyle(.waylineGhost).disabled(model.readOnly)
            }
            VStack(spacing: 0) {
                policyRow(String(localized: "默认 DNS", table: "DNS"), "slider.horizontal.3", settings.primary)
                policyRow(String(localized: "国内域名", table: "DNS"), "shippingbox",
                          settings.strategy == "smart" ? settings.domestic : settings.primary)
                if settings.strategy == "smart" && !settings.foreign.isEmpty {
                    let linked = !settings.foreignWhenConnected || model.routes["main"] != nil
                    policyRow(String(localized: "其他域名", table: "DNS"), "network", linked ? [settings.foreign] : settings.primary)
                }
                policyRow(String(localized: "节点 DNS", table: "DNS"), "point.3.connected.trianglepath.dotted", [settings.node])
                Button { tab = "分域规则" } label: {
                    HStack(spacing: m.medium) {
                        policyLabel(String(localized: "分域规则"), "list.bullet")
                        Spacer(minLength: 0)
                        Text("\(settings.rules.filter(\.enabled).count) 条已启用", tableName: "DNS")
                        Image(systemName: "chevron.right").font(f.caption).foregroundStyle(c.muted)
                    }.frame(minHeight: m.list.regular, maxHeight: .infinity).contentShape(Rectangle())
                }.buttonStyle(.waylineRow)
            }
        }
    }

    private func policyLabel(_ name: String, _ icon: String) -> some View {
        HStack(spacing: m.medium) {
            Image(systemName: icon).font(f.fieldIcon).foregroundStyle(c.accent)
                .frame(width: 22).accessibilityHidden(true)
            Text(name).fontWeight(.medium)
        }.fixedSize()
    }

    private func policyRow(_ name: String, _ icon: String, _ ids: [String]) -> some View {
        let value = ids.compactMap { settings.server($0)?.name }.joined(separator: "、")
        return HStack(spacing: m.small) {
            policyLabel(name, icon)
            Text(value).lineLimit(1).truncationMode(.middle).help(value)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }.frame(minHeight: m.list.regular, maxHeight: .infinity)
            .overlay(alignment: .bottom) { theme.listDivider.padding(.leading, 22 + m.medium) }
    }

    private var serverSummary: some View {
        let servers = settings.servers.prefix(4)
        return WaylineCard(height: .fill) {
            WaylineCardHeader(String(localized: "DNS 服务器")) {
                Button(testing ? String(localized: "测速中…") : String(localized: "全部测速", table: "DNS")) {
                    test(settings.servers.filter(\.enabled))
                }.buttonStyle(.waylineGhost).disabled(model.readOnly || testing || !settings.servers.contains(where: \.enabled))
                Divider().frame(height: 16)
                Button { panel = .server(DNSServer()) } label: {
                    Image(systemName: "plus")
                }.buttonStyle(.waylineIcon).accessibilityLabel("添加服务器").help("添加服务器").disabled(model.readOnly)
            }
            VStack(spacing: 0) {
                ForEach(servers) { server in
                    Button { tab = "服务器" } label: {
                        HStack(spacing: m.medium) {
                            DNSServerIcon(server: server)
                            Text(server.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading).help(server.name)
                            Text(server.transport).foregroundStyle(c.muted).frame(width: 46, alignment: .leading)
                            latency(server).frame(width: 82, alignment: .trailing)
                        }.frame(minHeight: m.list.comfortable, maxHeight: .infinity).contentShape(Rectangle())
                    }.buttonStyle(.waylineRow)
                        .overlay(alignment: .bottom) {
                            if server.id != servers.last?.id { theme.listDivider.padding(.leading, 26 + m.medium) }
                        }
                }
                if servers.isEmpty {
                    WaylineEmptyState(title: String(localized: "暂无 DNS 服务器", table: "DNS"), size: .compact)
                }
            }
        }
    }

    private var recentQueries: some View {
        let all = model.currentRecords
        let records = DNSQueryFilter.recent(in: all, errorsOnly: extra)
        return WaylineCard(height: .fill) {
            WaylineCardHeader(String(localized: "最近查询", table: "DNS")) {
                Toggle(String(localized: "仅异常", table: "DNS"), isOn: $extra)
                    .waylineCheckbox(.compact).disabled(all.isEmpty && !extra)
                Button { tab = "查询记录" } label: {
                    HStack(spacing: 4) {
                        Text("查看全部")
                        Image(systemName: "chevron.right").accessibilityHidden(true)
                    }
                }.buttonStyle(.waylineGhost)
            }
            if all.isEmpty {
                emptyQueries(size: .compact).frame(maxHeight: .infinity)
            } else if records.isEmpty {
                WaylineEmptyState(title: String(localized: "没有异常查询", table: "DNS"), size: .compact)
                    .frame(maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    WaylineTableHeader(density: .compact, embedded: true) { queryColumns(nil) }
                    ForEach(records) { row in
                        Button {
                            requestedQuery = row.id
                            showsQueryDetails = true
                            tab = "查询记录"
                        } label: {
                            queryColumns(row).frame(minHeight: 33).contentShape(Rectangle())
                        }.buttonStyle(.waylineRow)
                            .overlay(alignment: .bottom) {
                                if row.id != records.last?.id { theme.listDivider }
                            }
                    }
                }.frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }

    private func queryColumns(_ row: DNSRecord?) -> some View {
        let domain = row?.name ?? String(localized: "查询域名", table: "DNS")
        let source = row?.sourceTitle ?? String(localized: "解析来源", table: "DNS")
        return HStack(spacing: m.small) {
            Text(row?.queryTime ?? String(localized: "时间")).monospacedDigit().waylineColumn(.init(60))
            Text(domain).truncationMode(.middle).help(domain).waylineColumn(.init())
            Text(row?.kind ?? String(localized: "类型")).waylineColumn(.init(40))
            Text(source).truncationMode(.middle).help(source).waylineColumn(.init(80))
            Text(row.map { "\($0.ms) ms" } ?? String(localized: "耗时")).monospacedDigit().waylineColumn(.init(62))
            Group {
                if let row {
                    let status = row.queryStatus
                    WaylineStatusBadge(status, style: .inline,
                                       marker: status.tone == .success ? .dot : status.tone == .info ? .icon("bolt.fill") : .symbol)
                        .help(status.title)
                } else {
                    Text("状态")
                }
            }.waylineColumn(.init(86))
        }.font(f.compactBody).lineLimit(1)
    }
}

struct DNSServerIcon: View {
    let server: DNSServer
    @Environment(\.wayline) private var theme

    var body: some View {
        Group {
            if let preset = DNSServer.presets.first(where: { $0.address == server.address && $0.transport == server.transport }),
               let image = NSImage(named: "Service-" + preset.id) {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: preset.id == "google" ? 21 : 26, height: 21)
            } else {
                Image(systemName: "server.rack").font(theme.fonts.fieldIcon).foregroundStyle(theme.colors.accent)
            }
        }.frame(width: 26).accessibilityHidden(true)
    }
}
