import SwiftUI
import WaylineDomain
import WaylineBridgeMihomo

extension DNSPage {
    func matches(_ strings: String...) -> Bool {
        query.isEmpty || strings.contains { $0.localizedCaseInsensitiveContains(query) }
    }
    @ViewBuilder func search(_ title: String, _ all: String, _ values: [String]) -> some View {
        searchField(title).waylineFilterSearch()
        filterPicker(all, values)
    }

    func searchField(_ title: String) -> some View {
        WaylineSearchField(title: title, query: $query, focus: $focused)
            .background { Button("查找") { focused = true }.keyboardShortcut("f").hidden() }
    }

    @ViewBuilder func filterPicker(_ all: String, _ values: [String]) -> some View {
        WaylinePicker(title: all, selection: $filter, choices: [("",all)] + values.map { ($0, NSLocalizedString($0, comment: "")) }, style: .compact)
            .frame(width: 152)
        if !filter.isEmpty || !querySource.isEmpty || extra {
            WaylineClearFilters { query = ""; filter = ""; querySource = ""; extra = false }
        }
    }
    func add(_ title: String, _ item: DNSPanel) -> some View {
        Button(title, systemImage: "plus") { panel = item }.buttonStyle(.waylinePrimary).keyboardShortcut("n").disabled(model.readOnly)
    }
    func enabled<T:Identifiable>(_ item: T, name: String, _ list: WritableKeyPath<DNSSettings,[T]>, _ flag: WritableKeyPath<T,Bool>) -> some View {
        Toggle(String(localized: "启用 ") + name, isOn: Binding(get: { item[keyPath: flag] }, set: { on in
            model.change { data in
                if let i = data[keyPath:list].firstIndex(where: { $0.id == item.id }) {
                    data[keyPath:list][i][keyPath:flag] = on
                }
            }
        })).waylineSwitch(.compact).labelsHidden().disabled(model.readOnly)
    }
    func menu(_ id: String, _ item: DNSPanel) -> some View {
        let canCopyAddress = if case .server = item { true } else { false }
        return Menu {
            menuActions(id, item)
        } label: { Image(systemName: "ellipsis").frame(width: 24,height: 24) }
        .menuStyle(.button).buttonStyle(.waylineIcon).menuIndicator(.hidden).accessibilityLabel("更多操作")
        .disabled(model.readOnly && !canCopyAddress)
    }
    @ViewBuilder func menuActions(_ id: String, _ item: DNSPanel) -> some View {
        if case .server(let server) = item {
            Button(String(localized: "复制地址", table: "DNS"), systemImage: "doc.on.doc") {
                notify.copy(server.address)
            }
        }
        if !model.readOnly { editingActions(id, item) }
    }
    @ViewBuilder private func editingActions(_ id: String, _ item: DNSPanel) -> some View {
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
    }
    func move(_ id: String, _ offset: Int) {
        let rows = settings.rules
        guard let i = rows.firstIndex(where: { $0.id == id }), rows.indices.contains(i + offset) else { return }
        _ = moveRule(id, to: rows[i + offset].id)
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
        case "Hosts": return String(localized: "暂无 Hosts 映射", table: "DNS")
        default: return String(localized: "暂无查询记录", table: "DNS")
        }
    }

    @ViewBuilder func emptyQueries(size: WaylineFeedbackSize) -> some View {
        if model.unavailableStatistics {
            WaylineEmptyState(title: String(localized: "TUN 会话查询记录暂不可用", table: "DNS"), size: size)
        } else if !model.recording {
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
                              detail: model.running || model.hasStatistics ? String(localized: "经过 Wayline 的新查询会显示在这里。", table: "DNS") : String(localized: "开启 DNS 保护后，这里会显示经过 Wayline 的查询。", table: "DNS"),
                              size: size)
        }
    }

    @ViewBuilder func emptyTable(hasData: Bool) -> some View {
        if tab == "查询记录" && !hasData {
            emptyQueries(size: .standard)
        } else {
            let filtered = hasData && (!query.isEmpty || !filter.isEmpty || !querySource.isEmpty || extra)
            WaylineEmptyState(title: Self.emptyTitle(tab: tab, search: query, filter: filter.isEmpty ? querySource : filter, extra: extra, hasData: hasData),
                              symbol: filtered ? "magnifyingglass" : "tray",
                              artwork: !filtered && tab == "服务器" ? RoutingGlyph.dnsServer.image : nil, size: .standard,
                              reset: filtered ? .init(searchOnly: filter.isEmpty && querySource.isEmpty && !extra) {
                                  query = ""
                                  filter = ""
                                  querySource = ""
                                  extra = false
                              } : nil)
        }
    }

    var gap: CGFloat { compact ? m.small : m.large }
    var toggleWidth: CGFloat { 52 }
    var actionsWidth: CGFloat { 30 }
    private var latencyWidth: CGFloat { compact ? 88 : 108 }
    private var serverRouteWidth: CGFloat { compact ? 92 : 154 }
    private var testWidth: CGFloat { compact ? 30 : 82 }

    func enableHeader() -> some View {
        Text("启用").frame(width: toggleWidth)
    }

    var menuSpace: some View { Color.clear.frame(width: actionsWidth, height: 1) }

    @ViewBuilder var servers: some View {
        let rows = settings.servers.filter { (filter.isEmpty || $0.transport == filter) && matches($0.name, $0.address) }
        let enabledRows = rows.filter(\.enabled)
        WaylineFilterBar {
            let prompt = compact ? String(localized: "名称或地址", table: "DNS") : String(localized: "搜索服务器或地址", table: "DNS")
            search(prompt, String(localized: "全部协议"), ["DoH","DoT","DoQ","UDP","TCP"])
            Button(testing ? String(localized: "测速中…") : String(localized: "全部测速", table: "DNS"), systemImage: "speedometer") {
                test(enabledRows)
            }.buttonStyle(.waylineSecondary).disabled(model.readOnly || testing || enabledRows.isEmpty)
            add(String(localized: "添加服务器"), .server(DNSServer()))
        }
        VStack(spacing: 0) {
            WaylineTableHeader {
                HStack(spacing: gap) {
                    serverColumns(nil)
                    enableHeader()
                    Color.clear.frame(width: testWidth, height: 1)
                    menuSpace
                }.padding(.horizontal, m.medium)
            }
            if rows.isEmpty {
                emptyTable(hasData: !settings.servers.isEmpty).frame(maxWidth: .infinity, minHeight: 104)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { server in
                        serverRow(server, last: server.id == rows.last?.id)
                    }
                }
            }
            theme.listDivider
            Text("共 \(rows.count) 台 · 已启用 \(enabledRows.count) 台", tableName: "DNS")
                .font(f.compactBody).foregroundStyle(c.muted).monospacedDigit()
                .padding(.horizontal, m.large)
                .frame(maxWidth: .infinity, minHeight: m.list.regular, alignment: .leading)
        }.waylineListContainer()
    }

    private func serverRow(_ server: DNSServer, last: Bool) -> some View {
        let expanded = selected == server.id
        return VStack(spacing: 0) {
            HStack(spacing: gap) {
                Button { selected = expanded ? "" : server.id } label: {
                    serverColumns(server).frame(minHeight: m.list.server).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? Text("已展开") : Text("已折叠"))
                enabled(server, name: server.name, \.servers, \.enabled).frame(width: toggleWidth)
                Button(String(localized: "测速", table: "DNS"), systemImage: "speedometer") { test([server]) }
                    .buttonStyle(compact ? .waylineIcon : .waylineSecondary).controlSize(.small)
                    .frame(width: testWidth)
                    .accessibilityLabel(String(localized: "测速") + " " + server.name)
                    .help("测速").disabled(model.readOnly || testing)
                menu(server.id, .server(server)).frame(width: actionsWidth)
            }
            .lineLimit(1).padding(.horizontal, m.medium)
            .waylineListRow(.detailed, selected: expanded)
            .contentShape(Rectangle())
            .contextMenu { menuActions(server.id, .server(server)) }
            if expanded { serverDetails(server) }
            if !last { theme.listDivider }
        }
    }

    private func serverColumns(_ server: DNSServer?) -> some View {
        HStack(spacing: gap) {
            if let server {
                HStack(spacing: m.small) {
                    Image(systemName: selected == server.id ? "chevron.down" : "chevron.right")
                        .font(f.caption.bold()).frame(width: 16).accessibilityHidden(true)
                    DNSServerIcon(server: server)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: m.small) {
                            Text(verbatim: server.name).font(f.label).truncationMode(.middle).help(server.name)
                            WaylineTag(server.transport).fixedSize()
                        }
                        Text(verbatim: server.address).font(f.compactBody).foregroundStyle(c.muted)
                            .truncationMode(.middle).help(server.address)
                    }
                }.waylineColumn(.init())
                routeLabel(server.route).waylineColumn(.init(serverRouteWidth))
                let status = Self.latencyStatus(enabled: server.enabled, value: samples[server.id]?.last)
                HStack(spacing: m.small) {
                    if status.tone == .success {
                        WaylineStatusDot(.success).accessibilityHidden(true)
                        Text(verbatim: status.title).fontWeight(.medium)
                            .frame(width: compact ? 68 : 76, alignment: .trailing)
                    } else {
                        WaylineStatusBadge(status, style: .inline, marker: status.tone == .error ? .symbol : .none)
                    }
                }.waylineNumberColumn(latencyWidth)
            } else {
                Text("服务器").padding(.leading, 16 + 26 + m.small * 2).waylineColumn(.init())
                Text("默认查询出口", tableName: "DNS").waylineColumn(.init(serverRouteWidth))
                Text("响应时间", tableName: "DNS").waylineNumberColumn(latencyWidth)
            }
        }.padding(.trailing, compact ? 0 : m.section)
    }

    func serverName(_ server: DNSServer) -> some View {
        HStack(spacing: m.small) {
            DNSServerIcon(server: server)
            Text(server.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
        }.help(server.name)
    }

    func newRule(_ name: String) -> DNSRule {
        var rule = DNSRule()
        rule.name = name; rule.domains = name
        rule.server = settings.primary.first ?? ""
        return rule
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

    var sourceLabel: String {
        if hit { return String(localized: "缓存原始来源", table: "DNS") }
        if failure != nil || status == "已保护" || status == "出口或服务器不可用" {
            return String(localized: "最后尝试", table: "DNS")
        }
        return String(localized: "解析来源", table: "DNS")
    }

    var queryStatus: WaylineStatus {
        if status == "NOERROR" { return hit ? .init(String(localized: "缓存", table: "DNS"), .info) : .init(String(localized: "成功"), .success) }
        return .init(Self.statusTitle(status), status == "已保护" || status == "NXDOMAIN" ? .warning : .error)
    }
}
