import Charts
import SwiftUI
import WaylineBridgeMihomo
import WaylineDomain

extension DNSModel {
    var cacheHitRate: String {
        total == 0 ? "—" : (Double(hits) / Double(total)).formatted(.percent.precision(.fractionLength(1)))
    }
}

extension DNSPage {
    @ViewBuilder var overview: some View {
        if compact {
            protection
            statistics
            policy
            serverSummary
        } else {
            HStack(spacing: m.cardGap) { protection; statistics }
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: m.cardGap) { policy; serverSummary }
                .fixedSize(horizontal: false, vertical: true)
        }
        recentQueries
    }

    private var protection: some View {
        let mode = settings.scope == "core" && model.outlets.isEmpty
            ? String(localized: "等待代理启动", table: "DNS") : String(localized: "真实 IP", table: "DNS")
        let details = [model.network.service, mode, String(localized: "无需 TUN", table: "DNS")]
            .filter { !$0.isEmpty }.joined(separator: "  ·  ")
        return WaylineCard(height: .fill) {
            WaylineCardHeader(String(localized: "DNS 保护", table: "DNS")) {
                WaylineStatusBadge(Self.protectionStatus(busy: model.busy, running: model.running), marker: .dot)
            } actions: {}
            .frame(minHeight: m.button(.small, fonts: f).height)
            HStack(spacing: m.medium) {
                VStack(alignment: .leading, spacing: m.small) {
                    Text(dnsScopes[settings.scope] ?? "").font(f.pageTitle)
                    Text(details).foregroundStyle(c.muted).lineLimit(2).help(details)
                }
                Spacer(minLength: 0)
                Button(action: model.toggle) {
                    Image(systemName: "power").font(f.pageTitle).foregroundStyle(.white)
                        .frame(width: 64, height: 64)
                        .background(model.running ? c.accent : c.muted, in: Circle())
                }
                .buttonStyle(.plain).disabled(model.preview || model.busy || settings.scope == "off")
                .accessibilityLabel(model.running ? String(localized: "关闭 DNS 保护", table: "DNS")
                                                  : String(localized: "开启 DNS 保护", table: "DNS"))
            }.frame(minHeight: 80, maxHeight: .infinity)
            theme.listDivider
            vpnLink(inset: 0).frame(minHeight: 22)
        }
    }

    private var statistics: some View {
        WaylineCard(height: .fill) {
            heading(String(localized: "查询统计", table: "DNS"), String(localized: "本次运行", table: "DNS")) {
                tab = "查询记录"
            }
            HStack(spacing: m.section) {
                statistic(String(localized: "查询次数", table: "DNS"), model.total.formatted())
                Divider()
                statistic(String(localized: "缓存命中率", table: "DNS"), model.cacheHitRate)
            }.fixedSize(horizontal: false, vertical: true)
            queryTrend.frame(height: 76)
        }
    }

    private func statistic(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(f.compactBody.weight(.medium)).foregroundStyle(c.muted)
            Text(value).font(f.sheetTitle).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var queryTrend: some View {
        let points = model.trend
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
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine(stroke: StrokeStyle(dash: [3, 3])).foregroundStyle(theme.materials.divider)
            }
        }
        .chartXAxis {
            if points.count > 1 {
                AxisMarks(values: .automatic(desiredCount: 5)) { value in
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
                }.buttonStyle(.waylineGhost)
            }
            VStack(spacing: 0) {
                policyRow(String(localized: "默认 DNS", table: "DNS"), "square.3.layers.3d", settings.primary)
                policyRow(String(localized: "国内域名", table: "DNS"), "globe",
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
                    }.frame(minHeight: 32, maxHeight: .infinity).contentShape(Rectangle())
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
        return HStack(spacing: m.medium) {
            policyLabel(name, icon)
            Spacer(minLength: 0)
            Text(value).lineLimit(1).truncationMode(.middle).help(value)
        }.frame(minHeight: 32, maxHeight: .infinity)
            .overlay(alignment: .bottom) { theme.listDivider.padding(.leading, 22 + m.medium) }
    }

    private var serverSummary: some View {
        let servers = settings.servers.prefix(4)
        return WaylineCard(height: .fill) {
            WaylineCardHeader(String(localized: "DNS 服务器")) {
                Button(testing ? String(localized: "测速中…") : String(localized: "全部测速", table: "DNS")) {
                    test(settings.servers.filter(\.enabled))
                }.buttonStyle(.waylineGhost).disabled(testing || !settings.servers.contains(where: \.enabled))
                Divider().frame(height: 16)
                Button { panel = .server(DNSServer()) } label: {
                    Image(systemName: "plus").font(f.fieldIcon).frame(width: 24)
                }.buttonStyle(.waylineGhost).accessibilityLabel("添加服务器").help("添加服务器")
            }
            VStack(spacing: 0) {
                ForEach(servers) { server in
                    Button { tab = "服务器" } label: {
                        HStack(spacing: m.medium) {
                            DNSServerIcon(server: server)
                            Text(server.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading).help(server.name)
                            Text(server.transport).foregroundStyle(c.muted).frame(width: 56, alignment: .leading)
                            latency(server).frame(width: 96, alignment: .trailing)
                        }.frame(minHeight: 34, maxHeight: .infinity).contentShape(Rectangle())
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
        let records = model.records.prefix(4)
        return WaylineCard {
            WaylineCardHeader(String(localized: "最近查询", table: "DNS")) {
                Button { tab = "查询记录" } label: {
                    HStack(spacing: 4) {
                        Text("查看全部")
                        Image(systemName: "chevron.right").accessibilityHidden(true)
                    }
                }.buttonStyle(.waylineGhost)
            }
            if records.isEmpty {
                emptyQueries(size: .compact)
            } else {
                VStack(spacing: 0) {
                    WaylineTableHeader(density: .compact, embedded: true) { queryColumns(nil) }
                    ForEach(records) { row in
                        Button { tab = "查询记录" } label: {
                            queryColumns(row).frame(minHeight: 33).contentShape(Rectangle())
                        }.buttonStyle(.waylineRow)
                            .overlay(alignment: .bottom) {
                                if row.id != records.last?.id { theme.listDivider }
                            }
                    }
                }
            }
        }
    }

    private func queryColumns(_ row: DNSRecord?) -> some View {
        let time = row?.queryTime
        let domain = row?.name ?? String(localized: "查询域名", table: "DNS")
        let policy = row?.ruleTitle ?? String(localized: "命中策略", table: "DNS")
        let source = row?.sourceTitle ?? String(localized: "解析来源", table: "DNS")
        return HStack(spacing: compact ? m.small : m.medium) {
            Text(time ?? String(localized: "时间")).monospacedDigit().waylineColumn(.init(compact ? 66 : 98))
            HStack(spacing: m.small) {
                Text(domain).truncationMode(.middle).help(domain)
                if let row { Text(row.kind).font(f.caption).foregroundStyle(c.muted).fixedSize() }
            }.waylineColumn(.init())
            Text(policy).waylineColumn(.init(compact ? 98 : 152)).help(policy)
            Text(source).waylineColumn(.init(compact ? 92 : 142)).help(source)
            Group {
                if let row {
                    let status = row.queryStatus
                    HStack(spacing: 6) {
                        if status.tone != .success {
                            Text(status.title).font(f.caption).help(status.title)
                        }
                        Text(verbatim: "\(row.ms) ms").fixedSize()
                    }.foregroundStyle(status.tone.color(c))
                        .accessibilityLabel(Text(verbatim: "\(status.title) \(row.ms) ms"))
                } else {
                    Text("耗时")
                }
            }.waylineNumberColumn(compact ? 132 : 144)
        }.lineLimit(1)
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
