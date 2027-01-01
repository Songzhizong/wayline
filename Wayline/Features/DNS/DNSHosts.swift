import SwiftUI
import WaylineDomain

struct DNSHostGroups {
    let custom, system: [DNSHost]
    let systemAddresses: [String: String]

    init(custom: [DNSHost], system: [DNSHost], source: String, search: String, conflictsOnly: Bool) {
        // Compare both sources before filtering, including when only one IP matches the search.
        let names = Set(custom.map { DNSSettings.clean($0.name) })
        let addresses = Dictionary(uniqueKeysWithValues: system.filter { names.contains($0.name) }.map { ($0.name, $0.addresses) })
        systemAddresses = addresses
        func matches(_ row: DNSHost) -> Bool {
            (!conflictsOnly || addresses[DNSSettings.clean(row.name)] != nil) &&
            (search.isEmpty || row.name.localizedCaseInsensitiveContains(search) || row.addresses.localizedCaseInsensitiveContains(search))
        }
        self.custom = source == "系统 Hosts" ? [] : custom.filter(matches)
        self.system = source == "Wayline" ? [] : system.filter(matches)
    }
}

extension DNSPage {
    var hosts: some View {
        let rows = DNSHostGroups(custom: settings.hosts, system: model.systemHosts, source: filter,
                                 search: query, conflictsOnly: extra)
        let toolbar = compact ? AnyLayout(VStackLayout(spacing: m.small)) : AnyLayout(HStackLayout(spacing: m.medium))
        return VStack(spacing: 0) {
            VStack(spacing: m.cardGap) {
                dnsNotices
                toolbar {
                    searchField(String(localized: "搜索域名或 IP", table: "DNS"))
                        .frame(maxWidth: compact ? .infinity : 340)
                    HStack(spacing: m.small) {
                        filterPicker(String(localized: "全部来源"), ["系统 Hosts", "Wayline"])
                        Toggle(String(localized: "仅冲突", table: "DNS"), isOn: $extra).waylineCheckbox(.compact)
                        Spacer(minLength: 0)
                        Button("重新读取", systemImage: "arrow.clockwise") { model.reloadHosts() }
                            .buttonStyle(.waylineIcon).help("重新读取")
                        add(String(localized: "添加映射", table: "DNS"), .host(DNSHost()))
                    }
                }
            }.padding([.horizontal, .top], m.large)
            GeometryReader { proxy in
                let nameWidth = max(0, (proxy.size.width - 2 * m.large) * 0.36)
                WaylineScrollView {
                    VStack(spacing: m.cardGap) {
                        if !rows.custom.isEmpty {
                            hostGroup(rows.custom, system: false, standalone: true, nameWidth: nameWidth, addresses: rows.systemAddresses)
                        }
                        if !rows.system.isEmpty {
                            hostGroup(rows.system, system: true, standalone: rows.custom.isEmpty, nameWidth: nameWidth, addresses: [:])
                        }
                        if rows.system.isEmpty && rows.custom.isEmpty {
                            emptyTable(hasData: !settings.hosts.isEmpty || !model.systemHosts.isEmpty)
                                .frame(maxWidth: .infinity, minHeight: 140).waylineListContainer()
                        }
                    }.padding(m.large)
                }
            }
        }
        // Keep notices measured at zero width from setting the split view's minimum height.
        .frame(minHeight: 0)
    }

    private func hostGroup(_ rows: [DNSHost], system: Bool, standalone: Bool,
                           nameWidth: CGFloat, addresses: [String: String]) -> some View {
        DNSHostSection(system: system, count: rows.count) {
            if standalone {
                WaylineTableHeader(embedded: true) {
                    HStack(spacing: gap) {
                        Text("域名").padding(.leading, m.section).waylineColumn(.init(nameWidth))
                        Text("IP 地址").waylineColumn(.init())
                        if !system {
                            Text("有效期").waylineColumn(.init(expiryWidth))
                            enableHeader()
                            menuSpace
                        }
                    }.padding(.horizontal, m.large)
                }
            } else { theme.listDivider }
            LazyVStack(spacing: 0) {
                ForEach(rows) { host in
                    let comparison = addresses[DNSSettings.clean(host.name)]
                    let expanded = selected == host.id
                    VStack(spacing: 0) {
                        VStack(spacing: 0) {
                            HStack(spacing: gap) {
                                Button { selected = expanded ? "" : host.id } label: {
                                    hostColumns(host, nameWidth: nameWidth, system: system, conflict: comparison != nil)
                                }.buttonStyle(.plain)
                                    .accessibilityValue(expanded ? Text("已展开") : Text("已折叠"))
                                if system {
                                    if standalone { hostDiagnosis(host, iconOnly: true) }
                                    copyAddress(host.addresses)
                                } else {
                                    enabled(host, name: host.name, \.hosts, \.enabled).frame(width: toggleWidth)
                                    menu(host.id, .host(host)).frame(width: actionsWidth)
                                }
                            }
                            .lineLimit(1)
                            .contentShape(Rectangle())
                            .contextMenu {
                                if !system && !model.readOnly { menuActions(host.id, .host(host)) }
                            }
                            if expanded { hostDetails(host, system: system, comparison: comparison, standalone: standalone) }
                        }
                        .padding(.horizontal, m.small)
                        .waylineListRow(.comfortable, selected: expanded, radius: m.buttonRadius)
                        if host.id != rows.last?.id { theme.listDivider.padding(.horizontal, m.small) }
                    }
                }
            }.padding(.horizontal, m.small)
        }
    }

    private var expiryWidth: CGFloat { compact ? 110 : 148 }

    private func hostColumns(_ host: DNSHost, nameWidth: CGFloat, system: Bool, conflict: Bool) -> some View {
        HStack(spacing: gap) {
            HStack(spacing: m.small) {
                WaylineDisclosureArrow(expanded: selected == host.id)
                Text(verbatim: host.name).font(f.label).truncationMode(.middle).help(host.name)
                if conflict {
                    let title = String(localized: "同名", table: "DNS")
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle")
                        if !compact { Text(title) }
                    }.font(f.caption).foregroundStyle(c.warning).fixedSize()
                        .accessibilityElement(children: .ignore).accessibilityLabel(title).help(title)
                }
            }.waylineColumn(.init(nameWidth))
            Text(verbatim: host.addresses.dnsWords.joined(separator: ", "))
                .monospacedDigit().truncationMode(.middle).help(host.addresses).waylineColumn(.init())
            if !system { hostExpiry(host).waylineColumn(.init(expiryWidth)) }
        }
        .foregroundStyle(host.enabled ? c.ink : c.muted)
        .frame(minHeight: m.list.comfortable).contentShape(Rectangle())
    }

    @ViewBuilder private func hostExpiry(_ host: DNSHost) -> some View {
        if host.expiry == 0 {
            Text("长期")
        } else {
            let end = Date(timeIntervalSince1970: host.expiry)
            // Align minute changes to this mapping's expiry, even if the page opened mid-minute.
            let start = end.addingTimeInterval(-ceil(end.timeIntervalSinceNow / 60) * 60)
            TimelineView(.periodic(from: start, by: 60)) { context in
                let remaining = end.timeIntervalSince(context.date)
                if remaining <= 0 {
                    Text("已过期").foregroundStyle(c.warning)
                } else if remaining <= 3600 {
                    Label {
                        Text("剩余 \(Int(ceil(remaining / 60))) 分钟", tableName: "DNS")
                    } icon: { Image(systemName: "clock") }.foregroundStyle(c.warning)
                } else {
                    Text(end, format: .dateTime.month(.defaultDigits).day().hour().minute())
                }
            }.monospacedDigit().font(f.compactBody).help(end.formatted())
        }
    }

    private func copyAddress(_ value: String) -> some View {
        WaylineCopyButton(title: String(localized: "复制地址", table: "DNS")) { value }
            .buttonStyle(.waylineIcon).controlSize(.small)
    }

    private func hostDiagnosis(_ host: DNSHost, iconOnly: Bool) -> some View {
        let title = String(localized: "诊断此域名", table: "DNS")
        return Button(title, systemImage: "waveform.path.ecg") { diagnose(host.name) }
            .buttonStyle(iconOnly ? .waylineIcon : .waylineSecondary).controlSize(.small)
            .help(title).accessibilityLabel(title + " " + host.name).disabled(model.readOnly)
    }

    private func hostDetails(_ host: DNSHost, system: Bool, comparison: String?, standalone: Bool) -> some View {
        let linked = settings.rules.filter { $0.matches(host.name) }.map(\.name)
        let types = Set(host.addresses.dnsWords.map { $0.contains(":") ? "AAAA · IPv6" : "A · IPv4" })
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: m.small))
                             : AnyLayout(HStackLayout(spacing: m.medium))
        return layout {
            VStack(alignment: .leading, spacing: m.small) {
                if let comparison {
                    HStack {
                        Text("系统 Hosts")
                        Text(verbatim: comparison).monospacedDigit().textSelection(.enabled)
                        copyAddress(comparison)
                    }
                    Text("部分应用可能优先使用系统地址。", tableName: "DNS").foregroundStyle(c.muted)
                }
                HStack {
                    Text(verbatim: types.sorted().joined(separator: " / ")).foregroundStyle(c.muted)
                    Text(verbatim: host.addresses).monospacedDigit().textSelection(.enabled)
                    if !system { copyAddress(host.addresses) }
                }
                if host.expiry > 0 {
                    WaylineInfoRow(String(localized: "到期时间"), column: 96) {
                        Text(Date(timeIntervalSince1970: host.expiry).formatted())
                    }
                }
                if !linked.isEmpty {
                    WaylineInfoRow(String(localized: "关联规则", table: "DNS"), column: 96) {
                        Text(verbatim: linked.joined(separator: "、")).textSelection(.enabled)
                    }
                }
                if !host.note.isEmpty {
                    WaylineInfoRow(String(localized: "备注"), column: 96) { Text(verbatim: host.note).textSelection(.enabled) }
                }
                if system {
                    Text("使用系统解析的应用可能跳过 DNS 查询。", tableName: "DNS").foregroundStyle(c.muted)
                }
            }.font(f.compactBody).frame(maxWidth: .infinity, alignment: .leading)
            if !system || !standalone {
                HStack(spacing: m.small) {
                    hostDiagnosis(host, iconOnly: false)
                    if !system {
                        Button("编辑", systemImage: "pencil") { panel = .host(host) }
                            .buttonStyle(.waylineSecondary).controlSize(.small).disabled(model.readOnly)
                    }
                }.fixedSize()
            }
        }.padding(.leading, m.section).padding(.bottom, m.medium)
    }
}

private struct DNSHostSection<Content: View>: View {
    @Environment(\.wayline) private var theme
    @ViewState private var expanded = true
    let system: Bool
    let count: Int
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            WaylineDisclosureHeader(expanded: expanded, toggle: { expanded.toggle() }) {
                HStack(spacing: theme.metrics.small) {
                    system ? WaylineSectionIcon.readOnly : WaylineSectionIcon.options
                    Text(system ? String(localized: "系统 Hosts") : String(localized: "Wayline 映射", table: "DNS"))
                        .font(theme.fonts.cardTitle)
                    Text(verbatim: String(count)).foregroundStyle(theme.colors.muted).monospacedDigit()
                    if system {
                        Spacer()
                        Text("/etc/hosts  ·  只读", tableName: "DNS")
                            .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    }
                }.layoutPriority(1)
            }
            .padding(.horizontal, theme.metrics.large).padding(.vertical, theme.metrics.medium)
            if expanded { content() }
        }.padding(.bottom, expanded ? theme.metrics.small : 0).waylineListContainer()
    }
}
