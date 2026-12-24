import SwiftUI
import WaylineDomain
import WaylineBridgeMihomo

extension DNSPage {
    private func matches(_ strings: String...) -> Bool {
        query.isEmpty || strings.contains { $0.localizedCaseInsensitiveContains(query) }
    }
    @ViewBuilder private func search(_ title: String, _ all: String, _ values: [String]) -> some View {
        WaylineSearchField(title: title, query: $query, focus: $focused)
            .background { Button("查找") { focused = true }.keyboardShortcut("f").hidden() }
            .waylineFilterSearch()
        WaylinePicker(title: all, selection: $filter, choices: [("",all)] + values.map { ($0, NSLocalizedString($0, comment: "")) }, style: .compact)
            .frame(width: 152)
        if !filter.isEmpty || !querySource.isEmpty || extra {
            WaylineClearFilters { query = ""; filter = ""; querySource = ""; extra = false }
        }
    }
    private func add(_ title: String, _ item: DNSPanel) -> some View {
        Button(title, systemImage: "plus") { panel = item }.buttonStyle(.waylinePrimary).keyboardShortcut("n")
    }
    private func enabled<T:Identifiable>(_ item: T, name: String, _ list: WritableKeyPath<DNSSettings,[T]>, _ flag: WritableKeyPath<T,Bool>) -> some View {
        Toggle(String(localized: "启用 ") + name, isOn: Binding(get: { item[keyPath: flag] }, set: { on in
            model.change { data in
                if let i = data[keyPath:list].firstIndex(where: { $0.id == item.id }) {
                    data[keyPath:list][i][keyPath:flag] = on
                }
            }
        })).waylineSwitch(.compact).labelsHidden()
    }
    func menu(_ id: String, _ item: DNSPanel) -> some View {
        Menu {
            Button("编辑") { panel = item }
            if case .rule(var r) = item {
                Button("复制规则") {
                    r.id = UUID().uuidString
                    r.name = String(localized: "\(r.name) 副本")
                    panel = .rule(r)
                }
                Button("上移") { move(id,-1) }.disabled(settings.rules.first?.id == id)
                Button("下移") { move(id,1) }.disabled(settings.rules.last?.id == id)
            }
            if case .server(let s) = item { Button("测速") { test([s]) }.disabled(testing) }
            Button("删除",role: .destructive) { removal = id }
        } label: { Image(systemName: "ellipsis").frame(width: 24,height: 24) }
        .menuStyle(.button).buttonStyle(.waylineIcon).menuIndicator(.hidden).accessibilityLabel("更多操作")
    }
    private func move(_ id: String, _ offset: Int) {
        model.change { cfg in
            guard let i = cfg.rules.firstIndex(where: { $0.id == id }), cfg.rules.indices.contains(i + offset) else { return }
            cfg.rules.swapAt(i,i+offset)
        }
    }
    func routeLabel(_ id: String) -> some View {
        let title = route(id)
        let name = compact && id == "main" ? String(localized: "主要出口", table: "DNS") : title
        return MemberLabel.loadedOutlet(id, name: name, local: model.local).help(title)
    }

    static func emptyTitle(tab: String, search: String, filter: String, extra: Bool, hasData: Bool) -> String {
        if hasData {
            if !search.isEmpty || !filter.isEmpty { return String(localized: "没有匹配项") }
            if extra && tab == "查询记录" { return String(localized: "没有异常查询", table: "DNS") }
            if extra && tab == "Hosts" { return String(localized: "没有冲突的映射", table: "DNS") }
        }
        switch tab {
        case "服务器": return String(localized: "暂无 DNS 服务器", table: "DNS")
        case "分域规则": return String(localized: "暂无分域规则", table: "DNS")
        case "Hosts": return String(localized: "暂无 Hosts 映射", table: "DNS")
        default: return String(localized: "暂无查询记录", table: "DNS")
        }
    }

    @ViewBuilder func emptyQueries(size: WaylineFeedbackSize) -> some View {
        if !settings.record {
            WaylineEmptyState(title: String(localized: "查询记录已关闭", table: "DNS"), detail: String(localized: "开启后，记录仅保存在内存中。", table: "DNS"), size: size) {
                Button("缓存与记录") { panel = .advanced("缓存与记录") }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            }
        } else if paused != nil && tab == "查询记录" {
            WaylineEmptyState(title: String(localized: "已暂停显示", table: "DNS"), size: size) {
                Button(String(localized: "继续显示", table: "DNS")) { paused = nil }.buttonStyle(.waylineGhost).controlSize(.small)
            }
        } else {
            WaylineEmptyState(title: String(localized: "暂无查询记录", table: "DNS"),
                              detail: model.running ? String(localized: "经过 Wayline 的新查询会显示在这里。", table: "DNS") : String(localized: "开启 DNS 保护后，这里会显示经过 Wayline 的查询。", table: "DNS"),
                              size: size)
        }
    }

    @ViewBuilder private func emptyTable(hasData: Bool) -> some View {
        if tab == "查询记录" && !hasData {
            emptyQueries(size: .standard)
        } else {
            let filtered = hasData && (!query.isEmpty || !filter.isEmpty || !querySource.isEmpty || extra)
            WaylineEmptyState(title: Self.emptyTitle(tab: tab, search: query, filter: filter.isEmpty ? querySource : filter, extra: extra, hasData: hasData),
                              symbol: filtered ? "magnifyingglass" : "tray", size: .standard,
                              reset: filtered ? .init(searchOnly: filter.isEmpty && querySource.isEmpty && !extra) {
                                  query = ""
                                  filter = ""
                                  querySource = ""
                                  extra = false
                              } : nil)
        }
    }

    private var gap: CGFloat { compact ? m.small : m.large }
    private var toggleWidth: CGFloat { 52 }
    private var actionsWidth: CGFloat { 30 }
    private var latencyWidth: CGFloat { compact ? 74 : 92 }

    private func table<Header: View, Rows: View>(_ count: Int, hasData: Bool, footer: String = "",
                                                  @ViewBuilder header: @escaping () -> Header,
                                                  @ViewBuilder rows: @escaping () -> Rows) -> some View {
        VStack(spacing: 0) {
            WaylineTableHeader { header().padding(.horizontal, m.medium) }
            if count == 0 {
                emptyTable(hasData: hasData).frame(maxWidth: .infinity, minHeight: 104)
            } else {
                WaylineScrollView { LazyVStack(spacing: 0) { rows() } }
                    .frame(height: CGFloat(min(count, 9)) * m.list.regular)
            }
            theme.listDivider
            HStack(spacing: m.medium) {
                Text("共 \(count) 条", tableName: "DNS").monospacedDigit().fixedSize()
                Spacer(minLength: 0)
                Text(footer).multilineTextAlignment(.trailing)
            }
            .font(f.compactBody).foregroundStyle(c.muted)
            .padding(.horizontal, m.large).frame(minHeight: m.list.regular)
        }.waylineListContainer()
    }

    private func tableRow<Content: View>(selected: Bool = false, last: Bool,
                                          @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: gap) { content() }
            .lineLimit(1).padding(.horizontal, m.medium)
            .frame(height: m.list.regular)
            .waylineListRow(selected: selected, separator: !last)
            .overlay(alignment: .leading) {
                if selected { c.accent.frame(width: 3).allowsHitTesting(false) }
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func titleCell(_ value: String) -> some View {
        Text(verbatim: value).truncationMode(.middle).waylineColumn(.init()).help(value)
    }

    private func enableHeader() -> some View {
        Text("启用").frame(width: toggleWidth)
    }

    private var menuSpace: some View { Color.clear.frame(width: actionsWidth, height: 1) }

    @ViewBuilder var servers: some View {
        let rows = settings.servers.filter { (filter.isEmpty || $0.transport == filter) && matches($0.name, $0.address) }
        let active = rows.first { $0.id == selected } ?? rows.first
        WaylineFilterBar {
            search(String(localized: "搜索服务器或地址", table: "DNS"), String(localized: "全部协议"), ["DoH","DoT","DoQ","UDP","TCP"])
            Button(testing ? String(localized: "测速中…") : String(localized: "全部测速", table: "DNS"), systemImage: "speedometer") {
                test(rows.filter(\.enabled))
            }.buttonStyle(.waylineSecondary).disabled(testing || !rows.contains(where: \.enabled))
            add(String(localized: "添加服务器"), .server(DNSServer()))
        }
        table(rows.count, hasData: !settings.servers.isEmpty,
              footer: String(localized: "\(rows.filter(\.enabled).count) 条已启用", table: "DNS")) {
            HStack(spacing: gap) { enableHeader(); serverColumns(nil); menuSpace }
        } rows: {
            ForEach(rows) { s in
                tableRow(selected: active?.id == s.id, last: rows.last?.id == s.id) {
                    enabled(s, name: s.name, \.servers, \.enabled).frame(width: toggleWidth)
                    Button { selected = s.id } label: { serverColumns(s) }.buttonStyle(.waylineRow)
                    menu(s.id, .server(s)).frame(width: actionsWidth)
                }
            }
        }
        if let active { serverDetails(active) }
    }

    private func serverColumns(_ server: DNSServer?) -> some View {
        HStack(spacing: gap) {
            if let s = server {
                serverName(s).waylineColumn(.init())
                Text(s.transport).waylineColumn(.init(66))
                routeLabel(s.route).waylineColumn(.init())
                let status = serverStatus(s)
                if s.enabled, let latest = samples[s.id]?.last, latest >= 0 {
                    Text(verbatim: "\(latest) ms").foregroundStyle(c.success).waylineNumberColumn(latencyWidth)
                } else {
                    Text(verbatim: "—").foregroundStyle(c.muted).waylineNumberColumn(latencyWidth)
                }
                WaylineStatusBadge(status, style: .inline, marker: .dot).waylineColumn(.init(100))
            } else {
                Text("服务器名称", tableName: "DNS").waylineColumn(.init())
                Text("协议").waylineColumn(.init(66))
                Text("默认查询出口", tableName: "DNS").waylineColumn(.init())
                Text("响应时间", tableName: "DNS").waylineNumberColumn(latencyWidth)
                Text("状态").waylineColumn(.init(100))
            }
        }.frame(minHeight: m.list.regular).contentShape(Rectangle())
    }

    func serverName(_ server: DNSServer) -> some View {
        HStack(spacing: m.small) {
            DNSServerIcon(server: server)
            Text(server.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
        }.help(server.name)
    }

    func serverStatus(_ server: DNSServer) -> WaylineStatus {
        let status = Self.latencyStatus(enabled: server.enabled, value: samples[server.id]?.last)
        return status.tone == .success ? .init(String(localized: "正常"), .success) : status
    }

    @ViewBuilder var rules: some View {
        let rows = settings.rules.enumerated().filter { _, r in
            matches(r.name, r.domains) && (filter.isEmpty || r.enabled == (filter == "已启用"))
        }
        vpnBanner
        WaylineFilterBar {
            search(String(localized: "搜索规则或域名", table: "DNS"), String(localized: "全部状态"), ["已启用","已停用"])
            add(String(localized: "添加规则"), .rule(newRule("")))
        }
        table(rows.count, hasData: !settings.rules.isEmpty, footer: String(localized: "从上到下匹配，首条命中生效", table: "DNS")) {
            HStack(spacing: gap) {
                Text(verbatim: "#").frame(width: 28)
                enableHeader()
                ruleColumns(nil)
                menuSpace
            }
        } rows: {
            ForEach(rows, id: \.element.id) { index, r in
                tableRow(last: rows.last?.element.id == r.id) {
                    Text("\(index + 1)").monospacedDigit().frame(width: 28)
                    enabled(r, name: r.name, \.rules, \.enabled).frame(width: toggleWidth)
                    Button { panel = .rule(r) } label: { ruleColumns(r) }.buttonStyle(.waylineRow)
                    menu(r.id, .rule(r)).frame(width: actionsWidth)
                }
            }
        }
        matchPreview
    }

    private func ruleColumns(_ rule: DNSRule?) -> some View {
        HStack(spacing: gap) {
            if let r = rule {
                titleCell(r.name).fontWeight(.medium)
                let domains = r.domains.dnsWords
                HStack(spacing: 4) {
                    Text(domains.first ?? "").truncationMode(.middle)
                    if domains.count > 1 { WaylineCountBadge(domains.count - 1, size: .compact, prefix: "+") }
                }.waylineColumn(.init()).help(r.domains)
                if let s = settings.server(r.server) { serverName(s).waylineColumn(.init()) }
                else { titleCell("—") }
                routeLabel(r.route).waylineColumn(.init())
            } else {
                Text("规则名称", tableName: "DNS").waylineColumn(.init())
                Text("匹配域名", tableName: "DNS").waylineColumn(.init())
                Text("DNS 服务器", tableName: "DNS").waylineColumn(.init())
                Text("查询出口", tableName: "DNS").waylineColumn(.init())
            }
        }.frame(minHeight: m.list.regular).contentShape(Rectangle())
    }

    private var matchPreview: some View {
        WaylineCard {
            WaylineCardHeader(String(localized: "匹配预览"), symbol: "point.3.connected.trianglepath.dotted") {
                Text("仅检查规则，不发送 DNS 查询", tableName: "DNS").font(f.compactBody).foregroundStyle(c.muted)
            }
            WaylineTextField(title: String(localized: "测试域名", table: "DNS"), text: $match,
                             prompt: String(localized: "输入域名，仅本地匹配", table: "DNS"))
            if !match.isEmpty {
                if settings.isProtected(match, network: model.network) {
                    Label(String(localized: "内网保护优先，不使用公共 DNS", table: "DNS"), systemImage: "lock")
                } else if let h = settings.hosts.first(where: { $0.active && $0.name == DNSSettings.clean(match) }) {
                    Label("Wayline Hosts  →  " + h.addresses, systemImage: "globe")
                } else if let index = settings.rules.firstIndex(where: { $0.matches(match) }) {
                    let r = settings.rules[index]
                    let server = settings.server(r.server)
                    HStack(spacing: m.medium) {
                        Image(systemName: "checkmark.circle").foregroundStyle(c.success)
                        Text(verbatim: "#\(index + 1)  " + r.name).fontWeight(.medium)
                        Image(systemName: "arrow.right").foregroundStyle(c.muted)
                        if let server { serverName(server) } else { Text(verbatim: "—") }
                        Image(systemName: "arrow.right").foregroundStyle(c.muted)
                        routeLabel(r.route.isEmpty ? server?.route ?? "" : r.route)
                    }
                } else { Text("未命中分域规则，使用解析策略", tableName: "DNS") }
            }
        }
    }

    func newRule(_ name: String) -> DNSRule {
        var rule = DNSRule()
        rule.name = name; rule.domains = name
        rule.server = settings.primary.first ?? ""
        return rule
    }

    @ViewBuilder var hosts: some View {
        let system = Set(model.systemHosts.map(\.name))
        let conflicts = Set(settings.hosts.map(\.name)).intersection(system)
        let rows = (model.systemHosts + settings.hosts).filter {
            matches($0.name, $0.addresses) && (!extra || conflicts.contains($0.name)) &&
                (filter.isEmpty || ($0.id.hasPrefix("readonly:") == (filter == "系统 Hosts")))
        }
        let active = rows.first { $0.id == selected } ?? rows.first
        WaylineFilterBar {
            search(String(localized: "搜索域名或 IP", table: "DNS"), String(localized: "全部来源"), ["系统 Hosts","Wayline"])
            Toggle(String(localized: "仅冲突", table: "DNS"), isOn: $extra).waylineCheckbox(.compact)
            Button("重新读取", systemImage: "arrow.clockwise") { model.reloadHosts() }.buttonStyle(.waylineSecondary)
            add(String(localized: "添加映射", table: "DNS"), .host(DNSHost()))
        }
        table(rows.count, hasData: !model.systemHosts.isEmpty || !settings.hosts.isEmpty,
              footer: String(localized: "系统 Hosts 仅供查看", table: "DNS")) {
            HStack(spacing: gap) { enableHeader(); hostColumns(nil); menuSpace }
        } rows: {
            ForEach(rows) { h in
                let readOnly = h.id.hasPrefix("readonly:")
                tableRow(selected: active?.id == h.id, last: rows.last?.id == h.id) {
                    if readOnly {
                        Image(systemName: "lock").foregroundStyle(c.muted).frame(width: toggleWidth).accessibilityLabel("只读")
                    } else {
                        enabled(h, name: h.name, \.hosts, \.enabled).frame(width: toggleWidth)
                    }
                    Button { selected = h.id } label: {
                        hostColumns(h, conflict: conflicts.contains(h.name))
                    }.buttonStyle(.waylineRow)
                    if readOnly { menuSpace } else { menu(h.id, .host(h)).frame(width: actionsWidth) }
                }
            }
        }
        if let active { hostDetails(active, conflict: conflicts.contains(active.name)) }
    }

    private func hostColumns(_ host: DNSHost?, conflict: Bool = false) -> some View {
        HStack(spacing: gap) {
            if let h = host {
                let system = h.id.hasPrefix("readonly:")
                titleCell(h.name).fontWeight(.medium)
                titleCell(h.addresses)
                Text(system ? String(localized: "系统 Hosts") : "Wayline").waylineColumn(.init(96))
                let expiry = system ? "—" : h.expiry == 0 ? String(localized: "长期")
                    : Date(timeIntervalSince1970: h.expiry).formatted(date: .numeric, time: .shortened)
                if !compact { Text(expiry).monospacedDigit().waylineColumn(.init(152)).help(expiry) }
                WaylineStatusBadge(Self.hostStatus(h, conflict: conflict), style: .inline, marker: .symbol)
                    .waylineColumn(.init(108)).help(expiry)
            } else {
                Text("域名").waylineColumn(.init())
                Text("IP 地址").waylineColumn(.init())
                Text("来源").waylineColumn(.init(96))
                if !compact { Text("有效期").waylineColumn(.init(152)) }
                Text("状态").waylineColumn(.init(108))
            }
        }.frame(minHeight: m.list.regular).contentShape(Rectangle())
    }

    @ViewBuilder var queries: some View {
        let records = paused ?? model.records
        let sources = Set(records.map(\.sourceTitle)).union([querySource]).subtracting([""]).sorted()
        let rows = records.filter {
            matches($0.name, $0.address, $0.sourceTitle, $0.ruleTitle) && (filter.isEmpty || $0.kind == filter) &&
            (querySource.isEmpty || $0.sourceTitle == querySource) && (!extra || !$0.status.hasPrefix("NOERROR"))
        }
        let active = rows.first { $0.id.uuidString == selected } ?? rows.first
        WaylineFilterBar {
            search(String(localized: "搜索域名、IP 或来源", table: "DNS"), String(localized: "全部类型"), ["A","AAAA","HTTPS","CNAME","TXT","MX","PTR"])
            let all = String(localized: "全部来源")
            WaylinePicker(title: all, selection: $querySource, choices: [("", all)] + sources.map { ($0, $0) }, style: .compact)
                .frame(width: 152)
            Toggle(String(localized: "仅异常", table: "DNS"), isOn: $extra).waylineCheckbox(.compact)
            Button { panel = .advanced("缓存与记录") } label: {
                HStack(spacing: 5) {
                    WaylineStatusDot(settings.record ? .success : .neutral, size: .compact)
                    Text(settings.record ? String(localized: "记录中", table: "DNS") : String(localized: "开启记录", table: "DNS"))
                }
            }.buttonStyle(.waylineGhost)
            let pause = paused == nil ? String(localized: "暂停显示", table: "DNS") : String(localized: "继续显示", table: "DNS")
            Button(pause, systemImage: paused == nil ? "pause.circle" : "play.circle") {
                paused = paused == nil ? model.records : nil
            }.buttonStyle(.waylineIcon).help(pause)
            Button(String(localized: "清空查询记录", table: "DNS"), systemImage: "trash") {
                paused = nil; model.erase()
            }.buttonStyle(.waylineIcon).help(String(localized: "清空查询记录", table: "DNS"))
        }
        table(rows.count, hasData: !records.isEmpty, footer: String(localized: "仅保存在内存中", table: "DNS")) {
            queryListColumns(nil)
        } rows: {
            ForEach(rows) { row in
                tableRow(selected: row.id == active?.id, last: row.id == rows.last?.id) {
                    Button { selected = row.id.uuidString } label: { queryListColumns(row) }.buttonStyle(.waylineRow)
                }
            }
        }
        if let active { queryDetails(active) }
    }

    private func queryListColumns(_ row: DNSRecord?) -> some View {
        HStack(spacing: gap) {
            Text(row?.queryTime ?? String(localized: "时间")).monospacedDigit().waylineColumn(.init(68))
            titleCell(row?.name ?? String(localized: "查询域名", table: "DNS"))
            Text(row?.kind ?? String(localized: "类型")).waylineColumn(.init(56))
            if !compact { titleCell(row?.ruleTitle ?? String(localized: "命中策略", table: "DNS")) }
            titleCell(row?.sourceTitle ?? String(localized: "解析来源", table: "DNS"))
            if let row {
                Text(verbatim: "\(row.ms) ms").foregroundStyle(row.queryStatus.tone.color(c)).waylineNumberColumn(78)
                WaylineStatusBadge(row.queryStatus, style: .inline, marker: row.hit ? .icon("bolt.fill") : .symbol)
                    .waylineColumn(.init(108)).help(row.queryStatus.title)
            } else {
                Text("耗时").waylineNumberColumn(78)
                Text("状态").waylineColumn(.init(108))
            }
        }.frame(minHeight: m.list.regular).contentShape(Rectangle())
    }
}

extension DNSRecord {
    var queryTime: String {
        Date(timeIntervalSince1970: Double(time) / 1000)
            .formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
    }
    var routeTitle: String {
        switch route {
        case "": "—"
        case "direct": String(localized: "直连")
        case "系统网络": String(localized: "系统网络")
        default: String(localized: "指定出口", table: "DNS")
        }
    }

    var queryStatus: WaylineStatus {
        if status == "NOERROR" { return hit ? .init(String(localized: "缓存", table: "DNS"), .info) : .init(String(localized: "成功"), .success) }
        return .init(Self.statusTitle(status), status == "已保护" || status == "NXDOMAIN" ? .warning : .error)
    }
}
