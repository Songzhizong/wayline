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
            .frame(width: 126)
        if !filter.isEmpty || extra {
            WaylineClearFilters { query = ""; filter = ""; extra = false }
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
    private func menu(_ id: String, _ item: DNSPanel) -> some View {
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
            if case .server(let s) = item { Button("测速") { test([s]) } }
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
    private func routeLabel(_ id: String) -> some View {
        MemberLabel.loadedOutlet(id, name: route(id), local: model.local).help(route(id))
    }

    private func cells(_ names: String..., routeID: String? = nil, status: WaylineStatus? = nil) -> some View {
        HStack {
            ForEach(names.indices, id: \.self) { i in
                Text(names[i]).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1).help(names[i])
            }
            if let routeID { routeLabel(routeID).frame(maxWidth: .infinity, alignment: .leading) }
            if let status {
                WaylineStatusBadge(status, style: .text).frame(maxWidth: .infinity, alignment: .leading)
                    .help(status.title)
            }
        }.frame(minHeight: 32).contentShape(Rectangle())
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
            let filtered = hasData && (!query.isEmpty || !filter.isEmpty || extra)
            WaylineEmptyState(title: Self.emptyTitle(tab: tab, search: query, filter: filter, extra: extra, hasData: hasData),
                              symbol: filtered ? "magnifyingglass" : "tray", size: .standard,
                              reset: filtered ? .init(searchOnly: filter.isEmpty && !extra) {
                                  query = ""
                                  filter = ""
                                  extra = false
                              } : nil)
        }
    }

    private func table<Rows: View>(_ count: Int, hasData: Bool, @ViewBuilder rows: @escaping () -> Rows) -> some View {
        WaylineCard {
            if count == 0 {
                emptyTable(hasData: hasData).frame(maxWidth: .infinity, minHeight: 104)
            } else {
                WaylineScrollView { LazyVStack(alignment: .leading, spacing: 4) { rows() } }
                    .frame(height: min(332,CGFloat(count+1)*41))
            }
            Divider()
            Text(String(localized: "共 \(count) 条", table: "DNS") + (tab == "分域规则" ? "   ·   从上到下匹配，首条命中生效" : ""))
                .font(f.compactBody).foregroundStyle(c.muted)
        }
    }

    @ViewBuilder var servers: some View {
        let rows = settings.servers.filter { (filter.isEmpty || $0.transport == filter) && matches($0.name,$0.address) }
        let active = rows.first { $0.id == selected } ?? rows.first
        WaylineFilterBar {
            search(String(localized: "搜索服务器或地址", table: "DNS"),String(localized: "全部协议"),["DoH","DoT","DoQ","UDP","TCP"])
            Button(testing ? String(localized: "测速中…") : String(localized: "全部测速", table: "DNS")) { test(rows.filter(\.enabled)) }.buttonStyle(.waylineSecondary).disabled(testing)
            add(String(localized: "添加服务器"),.server(DNSServer()))
        }
        table(rows.count, hasData: !settings.servers.isEmpty) {
            cells(String(localized: "服务器名称", table: "DNS"),String(localized: "协议"),String(localized: "默认查询出口", table: "DNS"),String(localized: "响应时间")).padding(.leading,48).padding(.trailing,44).foregroundStyle(c.muted)
            ForEach(rows) { s in
                HStack {
                    enabled(s, name: s.name, \.servers,\.enabled).frame(width: 36)
                    Button { selected = s.id } label: {
                        HStack {
                            Text(s.name).frame(maxWidth: .infinity,alignment: .leading)
                            WaylineTag(s.transport, inline: true).frame(maxWidth: .infinity,alignment: .leading)
                            routeLabel(s.route).frame(maxWidth: .infinity,alignment: .leading)
                            latency(s).frame(maxWidth: .infinity,alignment: .leading)
                        }.lineLimit(1).frame(minHeight: 32).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    menu(s.id,.server(s)).frame(width: 32)
                }.padding(4).background(active?.id == s.id ? c.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        if let active {
            WaylineCard {
                WaylineCardHeader(active.name, symbol: "cloud") {
                    Button("测速") { test([active]) }.disabled(testing)
                    Button("编辑") { panel = .server(active) }
                }.buttonStyle(.waylineSecondary)
                let layout = compact ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: m.section))
                layout {
                    VStack(alignment: .leading,spacing: m.small) {
                        Text(active.address).textSelection(.enabled)
                        Text(String(localized: "引导地址　", table: "DNS") + (active.bootstrap.isEmpty ? String(localized: "跟随策略", table: "DNS") : active.bootstrap))
                        let linked = settings.rules.filter { $0.server == active.id || $0.backup == active.id }
                        Text(String(localized: "关联规则　", table: "DNS") + (linked.isEmpty ? String(localized: "无") : linked.map(\.name).joined(separator: "、")))
                    }.frame(maxWidth: .infinity,alignment: .leading)
                    VStack(alignment: .leading) {
                        Text("最近 10 次测速 · ms", tableName: "DNS").foregroundStyle(c.muted)
                        DNSGraph(values: (samples[active.id] ?? []).filter { $0 >= 0 })
                    }
                }
            }
        }
    }

    @ViewBuilder var rules: some View {
        let rows = settings.rules.filter { matches($0.name,$0.domains) && (filter.isEmpty || ($0.enabled == (filter == "已启用"))) }
        vpnBanner
        WaylineFilterBar {
            search(String(localized: "搜索规则或域名", table: "DNS"),String(localized: "全部状态"),["已启用","已停用"])
            add(String(localized: "添加规则"),.rule(newRule("")))
        }
        table(rows.count, hasData: !settings.rules.isEmpty) {
            cells(String(localized: "规则名称", table: "DNS"),String(localized: "匹配域名", table: "DNS"),String(localized: "DNS 服务器"),String(localized: "查询出口", table: "DNS")).padding(.leading,78).padding(.trailing,40).foregroundStyle(c.muted)
            ForEach(rows) { r in
                HStack {
                    Text("\((settings.rules.firstIndex(of: r) ?? 0)+1)").monospacedDigit().frame(width: 24)
                    enabled(r, name: r.name, \.rules,\.enabled)
                    Button { panel = .rule(r) } label: {
                        cells(r.name, r.domains.dnsWords.first.map { $0 + (r.domains.dnsWords.count > 1 ? " +\(r.domains.dnsWords.count-1)" : "") } ?? "",
                              settings.server(r.server)?.name ?? "—", routeID: r.route)
                    }.buttonStyle(.plain)
                    menu(r.id,.rule(r))
                }
            }
        }
        WaylineCard {
            WaylineCardHeader(String(localized: "匹配预览"))
            WaylineTextField(title: String(localized: "测试域名", table: "DNS"),text: $match,prompt: String(localized: "输入域名，仅本地匹配", table: "DNS"))
            if !match.isEmpty {
                if settings.isProtected(match,network: model.network) {
                    Label(String(localized: "内网保护优先，不使用公共 DNS", table: "DNS"),systemImage: "lock")
                } else if let h = settings.hosts.first(where: { $0.active && $0.name == DNSSettings.clean(match) }) {
                    Text("Wayline Hosts  →  " + h.addresses)
                } else if let r = settings.rules.first(where: { $0.matches(match) }) {
                    let server = settings.server(r.server)
                    HStack {
                        Text(r.name + "   →   " + (server?.name ?? "—") + "   →")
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
            matches($0.name,$0.addresses) && (!extra || conflicts.contains($0.name)) &&
                (filter.isEmpty || ($0.id.hasPrefix("readonly:") == (filter == "系统 Hosts")))
        }
        let active = rows.first { $0.id == selected } ?? rows.first
        WaylineFilterBar {
            search(String(localized: "搜索域名或 IP", table: "DNS"),String(localized: "全部来源"),["系统 Hosts","Wayline"])
            Toggle(String(localized: "仅冲突", table: "DNS"),isOn: $extra).waylineCheckbox(.compact)
            Button("重新读取", systemImage: "arrow.clockwise") { model.reloadHosts() }.labelStyle(.iconOnly).buttonStyle(.waylineIcon)
            add(String(localized: "添加映射", table: "DNS"),.host(DNSHost()))
        }
        table(rows.count, hasData: !model.systemHosts.isEmpty || !settings.hosts.isEmpty) {
            cells(String(localized: "域名"),String(localized: "IP 地址"),String(localized: "来源"),String(localized: "有效期")).padding(.leading,48).padding(.trailing,40).foregroundStyle(c.muted)
            ForEach(rows) { h in
                let system = h.id.hasPrefix("readonly:")
                HStack {
                    if system { Image(systemName:"lock").frame(width: 36) }
                    else { enabled(h, name: h.name, \.hosts,\.enabled) }
                    Button { selected = h.id } label: {
                        let expiry = system ? String(localized: "只读") : h.expired ? String(localized: "已过期") : h.expiry == 0 ? String(localized: "长期") : Date(timeIntervalSince1970: h.expiry).formatted()
                        cells(h.name, h.addresses, system ? String(localized: "系统 Hosts") : "Wayline",
                              status: .init(expiry, !system && h.expired ? .warning : .neutral))
                    }.buttonStyle(.plain)
                    if system { Color.clear.frame(width: 36,height: 4) } else { menu(h.id,.host(h)) }
                }.padding(4).background(active?.id == h.id ? c.accent.opacity(0.12) : .clear,in: RoundedRectangle(cornerRadius: 8))
            }
        }
        if let h = active {
            WaylineCard {
                heading(h.name,String(localized: "诊断此域名", table: "DNS")) { diagnose(h.name) }
                Text(h.addresses).textSelection(.enabled)
                if !h.note.isEmpty { Text(h.note) }
                if system.contains(h.name) { WaylineNotice(String(localized: "系统 /etc/hosts 已固定此域名，应用可能跳过 DNS 查询。此处只读。", table: "DNS")) }
            }
        }
    }

    @ViewBuilder var queries: some View {
        let rows = (paused ?? model.records).filter {
            matches($0.name,$0.address,$0.sourceTitle,$0.ruleTitle) && (filter.isEmpty || $0.kind == filter) && (!extra || !$0.status.hasPrefix("NOERROR"))
        }
        let active = rows.first { $0.id.uuidString == selected } ?? rows.first
        WaylineFilterBar {
            search(String(localized: "搜索域名、IP 或来源", table: "DNS"),String(localized: "全部类型"),["A","AAAA","HTTPS","CNAME","TXT","MX","PTR"])
            Toggle(String(localized: "仅异常", table: "DNS"),isOn:$extra).waylineCheckbox(.compact)
            Button(settings.record ? String(localized: "记录中", table: "DNS") : String(localized: "开启记录", table: "DNS")) { panel = .advanced("缓存与记录") }.buttonStyle(.waylineGhost)
            Button(paused == nil ? String(localized: "暂停显示", table: "DNS") : String(localized: "继续显示", table: "DNS"),systemImage: paused == nil ? "pause" : "play") { paused = paused == nil ? model.records : nil }
                .labelStyle(.iconOnly).buttonStyle(.waylineIcon)
            Button(String(localized: "清空查询记录", table: "DNS"),systemImage:"trash") { paused = nil; model.erase() }.labelStyle(.iconOnly).buttonStyle(.waylineIcon)
        }
        table(rows.count, hasData: !(paused ?? model.records).isEmpty) {
            cells(String(localized: "时间"),String(localized: "查询域名", table: "DNS"),String(localized: "类型"),String(localized: "命中策略", table: "DNS"),String(localized: "解析来源", table: "DNS"),String(localized: "耗时"),String(localized: "状态")).foregroundStyle(c.muted)
            ForEach(rows) { r in
                Button { selected = r.id.uuidString } label: { logRow(r) }
                    .buttonStyle(.plain).background(active?.id == r.id ? c.accent.opacity(0.12) : .clear)
            }
        }
        if let r = active {
            WaylineCard {
                WaylineCardHeader(r.name) {
                    Button(String(localized: "诊断此域名", table: "DNS")) { diagnose(r.name) }
                    Button(String(localized: "创建分域规则", table: "DNS")) { panel = .rule(newRule(r.name)) }
                }.buttonStyle(.waylineSecondary).textSelection(.enabled)
                Text([r.kind,r.ruleTitle,r.sourceTitle,r.transport,r.routeTitle,DNSRecord.statusTitle(r.status)].joined(separator: "   ·   "))
                Text((r.address.isEmpty ? String(localized: "无地址记录", table: "DNS") : r.address) + String(localized: "   ·   TTL \(r.ttl) 秒   ·   \(r.ms) ms", table: "DNS")).textSelection(.enabled)
            }
        }
    }
    func logRow(_ r: DNSRecord) -> some View {
        cells(Date(timeIntervalSince1970: Double(r.time)/1000).formatted(date:.omitted,time:.standard),
              r.name,r.kind,r.ruleTitle,r.sourceTitle,"\(r.ms) ms",status: r.queryStatus)
    }
}

extension DNSRecord {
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
