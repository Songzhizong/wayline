import SwiftUI
import WaylineDomain
import WaylineBridgeMihomo

extension DNSPage {
    private var detailLayout: AnyLayout {
        compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: m.medium))
            : AnyLayout(HStackLayout(alignment: .top, spacing: m.large))
    }

    private func info(_ label: String, _ value: String, copy: Bool = false) -> some View {
        WaylineInfoRow(label, column: 96) {
            Text(verbatim: value.isEmpty ? "—" : value).textSelection(.enabled)
            if copy && !value.isEmpty {
                WaylineCopyButton(title: String(localized: "复制") + " " + label) { value }
                    .buttonStyle(.waylineIcon).controlSize(.small)
            }
        }
    }

    func serverDetails(_ server: DNSServer) -> some View {
        let linked = settings.rules.filter { $0.server == server.id || $0.backup == server.id }
        let values = (samples[server.id] ?? []).filter { $0 >= 0 }
        return WaylineCard {
            HStack(spacing: m.small) {
                DNSServerIcon(server: server)
                WaylineCardHeader(server.name) {
                    WaylineStatusBadge(serverStatus(server), marker: .dot)
                } actions: {
                    Button("测速", systemImage: "speedometer") { test([server]) }
                        .buttonStyle(.waylineSecondary).disabled(testing)
                    Button("编辑", systemImage: "pencil") { panel = .server(server) }.buttonStyle(.waylineSecondary)
                    menu(server.id, .server(server))
                }
            }
            theme.listDivider
            detailLayout {
                VStack(alignment: .leading, spacing: m.medium) {
                    info(String(localized: "服务地址", table: "DNS"), server.address, copy: true)
                    WaylineInfoRow(String(localized: "查询出口", table: "DNS"), column: 96) { routeLabel(server.route) }
                    info(String(localized: "引导地址", table: "DNS"), server.bootstrap.isEmpty ? String(localized: "跟随策略", table: "DNS") : server.bootstrap)
                    info(String(localized: "关联规则", table: "DNS"), linked.isEmpty ? String(localized: "无") : linked.map(\.name).joined(separator: "、"))
                }.frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                VStack(alignment: .leading, spacing: m.small) {
                    HStack {
                        Text("最近 10 次测速 · ms", tableName: "DNS").foregroundStyle(c.muted)
                        Spacer()
                        latency(server)
                    }
                    DNSGraph(values: values)
                    if let low = values.min(), let high = values.max() {
                        HStack {
                            Text("最低 \(low) ms", tableName: "DNS")
                            Spacer()
                            Text("平均 \(values.reduce(0, +) / values.count) ms", tableName: "DNS")
                            Spacer()
                            Text("最高 \(high) ms", tableName: "DNS")
                        }.font(f.compactBody).monospacedDigit()
                    }
                }.frame(maxWidth: .infinity)
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    static func hostStatus(_ host: DNSHost, conflict: Bool) -> WaylineStatus {
        if host.id.hasPrefix("readonly:") {
            return conflict ? .init(String(localized: "固定映射", table: "DNS"), .warning) : .init(String(localized: "只读"), .neutral)
        }
        if host.expired { return .init(String(localized: "已过期"), .warning) }
        if !host.enabled { return .init(String(localized: "已停用"), .neutral) }
        if conflict { return .init(String(localized: "与系统冲突", table: "DNS"), .warning) }
        if host.expiry != 0 { return .init(String(localized: "临时"), .info) }
        return .init(String(localized: "已启用"), .success)
    }

    func hostDetails(_ host: DNSHost, conflict: Bool) -> some View {
        let system = host.id.hasPrefix("readonly:")
        let types = Set(host.addresses.dnsWords.map { $0.contains(":") ? "AAAA · IPv6" : "A · IPv4" })
        let linked = settings.rules.filter { $0.matches(host.name) }
        return WaylineCard {
            WaylineCardHeader(host.name, symbol: "globe", divided: true) {
                WaylineStatusBadge(Self.hostStatus(host, conflict: conflict), marker: .symbol)
            } actions: {
                Button(String(localized: "诊断此域名", table: "DNS"), systemImage: "waveform.path.ecg") { diagnose(host.name) }
                    .buttonStyle(.waylineSecondary)
                if !system {
                    Button("编辑", systemImage: "pencil") { panel = .host(host) }.buttonStyle(.waylineSecondary)
                }
            }
            detailLayout {
                VStack(alignment: .leading, spacing: m.small) {
                    info(String(localized: "IP 地址"), host.addresses, copy: true)
                    info(String(localized: "来源"), system ? "/etc/hosts" : "Wayline")
                    if !system && host.expiry > 0 {
                        info(String(localized: "到期时间"), Date(timeIntervalSince1970: host.expiry).formatted())
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: m.small) {
                    info(String(localized: "关联规则", table: "DNS"), linked.isEmpty ? String(localized: "无") : linked.map(\.name).joined(separator: "、"))
                    info(String(localized: "记录类型", table: "DNS"), types.sorted().joined(separator: " / "))
                    if !host.note.isEmpty { info(String(localized: "备注"), host.note) }
                }
            }.fixedSize(horizontal: false, vertical: true)
            if system {
                WaylineNotice(String(localized: "系统 /etc/hosts 已固定此域名，应用可能跳过 DNS 查询。此处只读。", table: "DNS"))
            } else if conflict {
                WaylineNotice(String(localized: "该域名已有系统 Hosts 映射，应用可能优先读取系统记录。", table: "DNS"))
            }
        }
    }

    func queryDetails(_ record: DNSRecord) -> some View {
        WaylineCard {
            WaylineCardHeader(record.name, symbol: "globe", divided: true) {
                WaylineCopyButton(title: String(localized: "复制域名", table: "DNS")) { record.name }
                    .buttonStyle(.waylineIcon).controlSize(.small)
                WaylineStatusBadge(record.queryStatus, marker: .symbol)
                if !compact && record.status == "NOERROR" { Text(verbatim: record.status).font(f.compactBody).foregroundStyle(c.muted) }
            } actions: {
                Button(String(localized: "诊断此域名", table: "DNS"), systemImage: "waveform.path.ecg") { diagnose(record.name) }
                Button(String(localized: "创建分域规则", table: "DNS"), systemImage: "plus") { panel = .rule(newRule(record.name)) }
            }.buttonStyle(.waylineSecondary)
            detailLayout {
                VStack(alignment: .leading, spacing: m.small) {
                    if compact { info(String(localized: "状态"), DNSRecord.statusTitle(record.status)) }
                    info(String(localized: "时间"), record.queryTime)
                    info(String(localized: "类型"), record.kind)
                    info(String(localized: "命中策略", table: "DNS"), record.ruleTitle)
                }
                Divider()
                VStack(alignment: .leading, spacing: m.small) {
                    info(String(localized: "解析来源", table: "DNS"), record.sourceTitle)
                    info(String(localized: "解析协议", table: "DNS"), record.transport)
                    info(String(localized: "查询出口", table: "DNS"), record.routeTitle)
                }
                Divider()
                VStack(alignment: .leading, spacing: m.small) {
                    info(String(localized: "返回地址", table: "DNS"), record.address.isEmpty ? String(localized: "无地址记录", table: "DNS") : record.address, copy: !record.address.isEmpty)
                    info("TTL", String(localized: "\(record.ttl) 秒", table: "DNS"))
                    info(String(localized: "耗时"), "\(record.ms) ms")
                }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }
}
