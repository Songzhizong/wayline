import SwiftUI
import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI

struct ConnectionsView: View {
    @Environment(\.waylineNotify) private var notify
    @Environment(\.wayline) private var theme
    let session: AppSession
    let navigate: (Destination) -> Void
    private var model: OverviewModel { session.overview }
    private var store: ConnectionStore { model.connections }
    @AppStorage("Wayline.connections.group") private var grouped = false
    @AppStorage("Wayline.connections.detailed") private var detailed = true
    private enum Tab: CaseIterable { case active, recent, dial }
    @ViewState private var tab = Tab.active
    private var history: Bool { tab == .recent }
    @ViewState private var dialFilter = DialFilter()
    @ViewState private var issueID: UInt64?
    @ViewState private var filter = ConnectionFilter()
    @ViewState private var hoveringFilter = false
    @ViewState private var paused = false
    @ViewState private var selection = Set<String>()
    @ViewState private var expanded = Set<String>()
    @ViewState private var order = [KeyPathComparator<ConnectionRow>]()
    @ViewState private var inspector = false
    @ViewState private var tableLayout = ConnectionTableLayout()
    @ViewState private var editor: ConnectionRuleRequest?
    private struct RuleChange {
        let verification: VerificationRequest
        var id: UUID { verification.id }
        let revision: UUID
        let previous: [PersonalRule]
        let message: String
        let warning: String?
    }
    @ViewState private var lastChange: RuleChange?
    @ViewState private var closing = Set<UUID>()
    @FocusState private var searching: Bool
    private func scoped(_ rows: [Connection]) -> [Connection] {
        guard let scope = session.analysis.connections else { return rows }
        return rows.filter(scope.matches)
    }

    private var source: [Connection] { scoped(history ? store.recent : store.active) }

    var body: some View {
        // The runtime keeps publishing while the window is closed. Keep the page's
        // selection, filters and pause state, but stop observing the live rows.
        ZStack {
            if !session.panel.activity.closed { content }
        }
        .onDisappear { model.local?.paused = false; session.analysis.connections = nil }
    }

    private var content: some View {
        let date = store.sampledAt
        let activeCount = filter.tabCount(scoped(store.active))
        let recentCount = filter.tabCount(scoped(store.recent))
        let scope = session.analysis.connections
        let matching = tab == .dial ? [] : source.filter { filter.matches($0, ignoringResult: true) }
        let rows: [ConnectionRow] = matching.filter { filter.result == nil || $0.exit.result == filter.result }
            .map { ConnectionRow($0, date: date) }.sorted(using: order)
        let selected = rows.filter { selection.contains($0.id) || selection.contains($0.groupID) }
        let current = selected.count == 1 && selection.contains(selected[0].id) ? selected[0] : nil
        let issues = model.local?.dialIssues ?? []
        let matches = tab == .dial ? dialFilter.matching(issues) : []
        let visible = matches.filter { dialFilter.retried == nil || $0.retried == dialFilter.retried }
        let issue = visible.first { $0.id == issueID }
        let hasDetail = current != nil || issue != nil
        let split = GeometryReader { frame in
            let wide = frame.size.width >= (tab == .dial ? 890 : 970)
            let inspectorWidth = min(360, max(300, frame.size.width * 0.31))
            HStack(spacing: 0) {
                if tab == .dial {
                    DialIssues(rows: visible, empty: issues.isEmpty, filter: $dialFilter, selection: $issueID,
                               inspector: $inspector, detailed: detailed, paused: paused, navigate: navigate)
                } else {
                    VStack(spacing: 0) {
                        if let scope {
                            Button(scope.label, systemImage: "xmark.circle.fill") { session.analysis.connections = nil }
                                .buttonStyle(.waylineGhost).padding(.top, 6)
                        }
                        if let lastChange, lastChange.revision == model.personal.value.ruleSet.revision {
                            feedbackBanner(lastChange).padding(.horizontal, theme.metrics.large)
                        }
                        let tableWidth = frame.size.width - (wide && inspector && current != nil ? inspectorWidth : 0)
                        controls(matching, width: tableWidth).padding(.horizontal, 16).padding(.vertical, 10)
                            .zIndex(1)
                        Divider()
                        if rows.isEmpty { empty(activeCount: activeCount, recentCount: recentCount).frame(maxWidth: .infinity, maxHeight: .infinity) }
                        else {
                            ConnectionTable(rows: rows, grouped: grouped, detailed: detailed, history: history, layout: tableLayout,
                                            split: wide && inspector && current != nil, selection: $selection, order: $order, expanded: $expanded,
                                            rowMenu: { ids in WaylineRowMenu.hosting(connectionMenu(ids, rows: rows)) })
                                .contextMenu(forSelectionType: String.self) { ids in
                                    connectionMenu(ids, rows: rows)
                                } primaryAction: { ids in
                                    guard ids.count == 1, let id = ids.first else { return }
                                    selection = ids
                                    if id.hasPrefix("source:") {
                                        expanded.formSymmetricDifference(ids)
                                    } else {
                                        inspector = true
                                    }
                                }
                                .onDeleteCommand { if !history { requestClose(selected.map(\.item)) } }
                                .onCopyCommand { selected.map { NSItemProvider(object: $0.item.target as NSString) } }
                        }
                        Divider()
                        footer(rows, recentCount: recentCount).padding(.horizontal, 16).frame(height: 40)
                    }.frame(maxWidth: .infinity)
                }
                if wide, inspector, hasDetail {
                    Divider()
                    detail(current, issue).frame(width: inspectorWidth)
                }
            }
            .popover(isPresented: Binding(get: { !wide && inspector && hasDetail },
                                          set: { if !$0 { inspector = false } }), arrowEdge: .trailing) {
                if hasDetail { detail(current, issue).frame(width: 330, height: min(690, frame.size.height)).background(theme.colors.page) }
            }
        }
        let layout = VStack(spacing: 0) {
            if tab == .dial {
                DialControls(matches: matches, filter: $dialFilter, focus: $searching)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
            }
            split
        }
        .background {
            Button(String(localized: "搜索连接", table: "Connections")) { searching = true }
                .keyboardShortcut("f").hidden().accessibilityHidden(true)
        }
        .toolbar {
            WaylinePageHeader(page: .connections) {
                WaylineSegments(title: String(localized: "连接状态", table: "Connections"), values: Tab.allCases, selection: $tab) {
                    switch $0 {
                    case .active: String(localized: "活跃连接 \(activeCount)", table: "Connections")
                    case .recent: String(localized: "最近结束 \(recentCount)", table: "Connections")
                    case .dial: String(localized: "拨号异常 \(issues.count)", table: "Connections")
                    }
                }.monospacedDigit().frame(width: 350)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button(paused ? String(localized: "继续刷新") : String(localized: "暂停刷新"), systemImage: paused ? "play.circle" : "pause.circle") {
                    paused.toggle()
                }.help(paused ? String(localized: "继续刷新") : String(localized: "暂停视图刷新，不影响网络", table: "Connections"))
                Button(String(localized: "连接详情", table: "Connections"), systemImage: "sidebar.right") { inspector.toggle() }.disabled(!hasDetail)
                    .help(String(localized: "连接详情", table: "Connections"))
                Menu(String(localized: "连接操作", table: "Connections"), systemImage: "ellipsis.circle") {
                    Picker(String(localized: "列表显示", table: "Connections"), selection: $detailed) {
                        Text("详细模式", tableName: "Connections").tag(true)
                        Text("紧凑模式", tableName: "Connections").tag(false)
                    }.pickerStyle(.inline)
                    if tab != .dial && grouped {
                        Divider()
                        Button(String(localized: "全部展开", table: "Connections")) {
                            tableLayout.setAllGroupsExpanded(true)
                        }.disabled(rows.isEmpty)
                        Button(String(localized: "全部收起", table: "Connections")) {
                            tableLayout.setAllGroupsExpanded(false)
                        }.disabled(rows.isEmpty)
                    }
                    Divider()
                    Button(String(localized: "搜索连接", table: "Connections")) { searching = true }
                    if tab == .dial {
                        if let issue { copy(String(localized: "复制地址", table: "DNS"), issue.target) }
                    } else {
                        Button(String(localized: "清空最近结束", table: "Connections")) { store.clear() }.disabled(recentCount == 0)
                        Divider()
                        Button(String(localized: "断开选中连接…", table: "Connections"), role: .destructive) { requestClose(selected.map(\.item)) }
                            .disabled(history || selected.isEmpty)
                        Button(String(localized: "断开全部活跃连接…", table: "Connections"), role: .destructive) { requestClose(store.active) }
                            .disabled(store.active.isEmpty)
                    }
                }.menuIndicator(.hidden).help(String(localized: "连接操作", table: "Connections"))
            }
        }
        let refreshing = layout.task(id: !paused && model.running) {
            // Live samples already publish the timestamp and rows together.
            guard model.local == nil, !paused else { return }
            repeat {
                model.refreshConnections()
                if !model.running && store.recent.isEmpty { break }
                try? await Task.sleep(for: .seconds(model.running ? 1 : 30))
            } while !Task.isCancelled
        }
        .onChange(of: paused) { model.local?.paused = paused }
        .onChange(of: selection) { _, ids in
            if ids.count != 1 || ids.first?.hasPrefix("source:") == true { inspector = false }
        }
        .onChange(of: rows.map(\.id), initial: true) { _, ids in
            guard !selection.isEmpty else { return }
            let groups = grouped ? rows.map(\.groupID) : []
            selection.formIntersection(ids + groups)
            if selection.isEmpty { inspector = false }
        }
        .onChange(of: tab, initial: true) { previous, current in
            if previous != current {
                issueID = nil
                selection = []
                inspector = false
                if !history { filter.failedOnly = false }
            }
            if let id = model.connectionJump {
                let recent = store.recent.first { $0.id == id }
                guard let row = recent ?? store.active.first(where: { $0.id == id }) else {
                    model.connectionJump = nil
                    return
                }
                if let since = filter.startedSince, row.started < since { filter.startedSince = nil }
                if row.isInternal { filter.hideInternal = false }
                let target: Tab = recent == nil ? .active : .recent
                if tab != target { tab = target; return }
                model.connectionJump = nil
                if grouped { expanded.insert("source:" + row.sourceKey) }
                selection = [id.uuidString]
                inspector = true
            }
        }
        .onChange(of: grouped) { selection = [] }
        return refreshing.sheet(item: $editor) { request in
            if request.action == .create {
                PersonalRuleEditor(model: model, request: request.editor) { saved($0, request: request) }
            } else {
                ConnectionRuleDialog(model: model, request: request, verify: verify) { saved($0, request: request) }
            }
        }
        .alert(String(localized: "断开 \(closing.count) 条连接？", table: "Connections"), isPresented: Binding(get: { !closing.isEmpty },
            set: { if !$0 { closing = [] } }), presenting: closing) { ids in
            Button("取消", role: .cancel) {}
            Button("断开", role: .destructive) { store.close(ids) }.keyboardShortcut(nil)
        } message: { _ in Text("只断开选定的连接，应用可能重新连接。", tableName: "Connections") }
    }

    @ViewBuilder private func detail(_ row: ConnectionRow?, _ issue: DialIssue?) -> some View {
        if let issue {
            DialIssueInspector(issue: issue, dismiss: { inspector = false }, navigate: navigate)
        } else if let row {
            detail(row)
        }
    }

    private func detail(_ row: ConnectionRow) -> some View {
        let item = row.item
        return ConnectionInspector(row: row,
            outdated: item.revision != (model.local?.status?.revision ?? model.personal.snapshotRevision) || item.profile != model.profile,
            dismiss: { inspector = false }, perform: { openRule($0, item: item) }, disconnect: { requestClose([item]) },
            rule: locateRule(item), proxy: locateProxy(item))
    }

    private func controls(_ matching: [Connection], width: CGFloat) -> some View {
        let compact = width < 840
        let layout = width < 690
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: theme.metrics.small))
            : AnyLayout(HStackLayout(spacing: theme.metrics.small))
        return layout {
            resultFilter(matching, compact: compact)
            HStack(spacing: theme.metrics.small) {
                WaylineSearchField(title: String(localized: "搜索应用、来源 IP、目标、规则或出口", table: "Connections"), query: $filter.query, focus: $searching)
                    .frame(minWidth: theme.metrics.shortControlWidth, maxWidth: 340)
                ConnectionFilterMenu(filter: $filter, history: Binding(get: { history }, set: { tab = $0 ? .recent : .active }), source: source)
                    .frame(width: 28, height: 28)
                    .background(filter.hasMenuFilters ? theme.materials.accentWash : Color.clear,
                                in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
                    .onHover { hoveringFilter = $0 }
                    .overlay {
                        Image(systemName: filter.hasMenuFilters
                              ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            .font(theme.fonts.rowIcon)
                            .foregroundStyle(filter.hasMenuFilters ? theme.colors.accent : hoveringFilter ? theme.colors.ink : theme.colors.muted)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                if filter.hasMenuFilters {
                    WaylineClearFilters(help: "清除筛选") { filter = filter.withoutMenuFilters }
                }
                ConnectionQuickFilters(filter: $filter, grouped: $grouped, source: source, newConnectionsHint: newConnectionsHint)
            }.frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var newConnectionsHint: String? {
        guard let since = filter.startedSince else { return nil }
        let time = since.formatted(date: .omitted, time: .standard)
        return String(localized: "只显示从 \(time) 起建立的连接。", table: "Connections")
    }

    private func resultFilter(_ matching: [Connection], compact: Bool) -> some View {
        let counts = matching.reduce(into: [Connection.Result: Int]()) { counts, item in
            counts[item.exit.result, default: 0] += 1
        }
        let results = Connection.Result.allCases.filter {
            $0 != .unknown || counts[$0] != nil || filter.result == $0
        }
        let choices: [Connection.Result?] = [nil] + results.map(Optional.some)
        func title(_ result: Connection.Result?) -> String {
            guard let result else { return String(localized: "全部 \(matching.count)", table: "Connections") }
            return "\(result.localizedTitle) \(counts[result, default: 0])"
        }
        return WaylineSegments(title: String(localized: "连接结果", table: "Connections"), values: choices, selection: $filter.result, label: title) { result in
            HStack(spacing: 4) {
                if let result {
                    WaylineStatusDot(result.routeTone, outlined: true).accessibilityHidden(true)
                }
                Text(title(result)).monospacedDigit()
            }
        }
        .controlSize(.small)
        // Counts change on every snapshot. Keep the search field and buttons in place.
        .frame(width: compact ? 304 : 348)
    }

    private func footer(_ rows: [ConnectionRow], recentCount: Int) -> some View {
        HStack {
            let apps = Set(rows.compactMap { $0.item.process.app == nil ? nil : $0.item.process.key }).count
            let appCount = apps == 1 ? String(localized: "1 个应用", table: "Connections")
                : String(localized: "\(apps) 个应用", table: "Connections")
            Text(verbatim: ConnectionRow.countLabel(rows.count) + " · " + appCount)
            if paused {
                WaylineStatusBadge(.init(String(localized: "已暂停刷新"), .warning), style: .inline, marker: .icon("pause.circle"))
            }
            Spacer()
            if history {
                Text("仅保留最近 30 分钟，最多 500 条", tableName: "Connections")
                Button("清空") { store.clear() }.disabled(recentCount == 0)
                    .buttonStyle(.waylineGhost).controlSize(.small)
            } else {
                let up = rows.reduce(0) { $0 + $1.up }
                let down = rows.reduce(0) { $0 + $1.down }
                Text("↑ " + ConnectionRow.rate(up)).foregroundStyle(up == 0 ? theme.colors.muted : theme.colors.success)
                Text("↓ " + ConnectionRow.rate(down)).foregroundStyle(down == 0 ? theme.colors.muted : theme.colors.accent)
            }
        }.font(theme.fonts.compactBody.monospacedDigit())
    }

    @ViewBuilder private func empty(activeCount: Int, recentCount: Int) -> some View {
        if !history && model.runtimeStatus.tone == .progress {
            WaylineLoadingState(model.runtimeStatus.title, delayed: true)
        } else if !history && !model.running {
            let status = model.runtimeStatus
            if status.tone == .error {
                WaylineErrorState(status.title, detail: String(localized: "请前往概览检查运行状态后重试。", table: "Connections")) { overviewButton }
            } else {
                WaylineEmptyState(title: status.title, artwork: RoutingGlyph.connection.image,
                                  artworkSaturation: status.tone == .neutral ? 0.55 : 1, detail: String(localized: "启动后可查看活跃连接。", table: "Connections"), tone: status.tone) { overviewButton }
            }
        } else if (history ? recentCount : activeCount) > 0 && filter != ConnectionFilter() {
            WaylineEmptyState(title: String(localized: "没有匹配的连接", table: "Connections"), detail: String(localized: "请尝试其他关键词或筛选条件。"),
                              reset: .init { filter = ConnectionFilter() })
        } else if let hint = newConnectionsHint {
            WaylineEmptyState(title: String(localized: "暂无新增连接", table: "Connections"), artwork: RoutingGlyph.history.image, detail: hint) {
                Button(String(localized: "显示更早的连接", table: "Connections")) { filter.startedSince = nil }
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
            }
        } else if history {
            WaylineEmptyState(title: String(localized: "暂无最近结束的连接", table: "Connections"), artwork: RoutingGlyph.history.image,
                              detail: String(localized: "这里保留最近 30 分钟内结束的连接。", table: "Connections")) {
                Button(String(localized: "查看活跃连接", table: "Connections")) { tab = .active }.buttonStyle(.waylineSecondary).controlSize(.regular)
            }
        } else {
            WaylineEmptyState(title: String(localized: "暂无活跃连接", table: "Connections"), artwork: RoutingGlyph.connection.image,
                              detail: String(localized: "新的连接会显示在这里。", table: "Connections")) {
                if recentCount > 0 {
                    Button(String(localized: "查看最近结束的连接", table: "Connections")) { tab = .recent }.buttonStyle(.waylineSecondary).controlSize(.regular)
                } else {
                    Button(String(localized: "网络接管设置", table: "Connections")) { session.navigation.show(.bypass) }.buttonStyle(.waylineSecondary).controlSize(.regular)
                }
            }
        }
    }

    private var overviewButton: some View {
        Button(String(localized: "前往概览", table: "Connections")) { navigate(.overview) }.buttonStyle(.waylineSecondary).controlSize(.regular)
    }

    @ViewBuilder private func connectionMenu(_ ids: Set<String>, rows: [ConnectionRow]) -> some View {
        let targets = rows.filter { ids.contains($0.id) || ids.contains($0.groupID) }
        if ids.count == 1, let row = targets.first, ids.contains(row.groupID) {
            groupMenu(row, rows: targets)
        } else {
            menu(targets)
        }
    }

    @ViewBuilder private func profile(_ item: Connection) -> some View {
        if session.traffic.enabled, !item.isInternal, let key = item.trafficSourceKey {
            Button(analysisText("查看来源档案"), systemImage: "chart.bar.xaxis") {
                session.analysis.reset()
                session.analysis.open(.app, key: key)
                navigate(.analysis)
            }
        }
    }

    @ViewBuilder private func groupMenu(_ row: ConnectionRow, rows: [ConnectionRow]) -> some View {
        let process = row.item.process
        profile(row.item)
        Button(expanded.contains(row.groupID) ? String(localized: "收起分组", table: "Connections")
               : String(localized: "展开分组", table: "Connections")) {
            expanded.formSymmetricDifference([row.groupID])
        }
        Button(String(localized: "仅显示此来源", table: "Connections")) { filter.sourceKey = row.item.sourceKey }
        if let bundle = process.bundle, RuleApplications.available(bundle, id: process.bundleID) {
            Button(String(localized: "在访达中显示应用", table: "Connections")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bundle)])
            }
        }
        if !history {
            Divider()
            Button(String(localized: "断开组内 \(rows.count) 条连接…", table: "Connections"), role: .destructive) {
                requestClose(rows.map(\.item))
            }
        }
    }

    @ViewBuilder private func menu(_ rows: [ConnectionRow]) -> some View {
        if let row = rows.first, rows.count == 1 {
            let item = row.item
            Button(String(localized: "查看连接详情", table: "Connections")) { selection = [row.id]; inspector = true }
            if let bundle = item.process.bundle, RuleApplications.available(bundle, id: item.process.bundleID) {
                Button(String(localized: "在访达中显示应用", table: "Connections")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bundle)]) }
            }
            Divider()
            profile(item)
            if !item.isInternal {
                ConnectionRuleMenu { openRule($0, item: item) }
                if item.host != nil || item.ip != nil {
                    Button(String(localized: "拦截目标…", table: "Connections"), systemImage: "nosign") { openRule(.block, item: item) }
                }
            }
            if let id = item.ruleID, !item.isInternal, model.personal.value.rules.rule(id: id) != nil {
                Button(VerificationButton.title, systemImage: VerificationButton.symbol) { verify(VerificationRequest(id: id, seed: item)) }
            }
            if let locate = locateRule(item) {
                Button(item.origin == .preference ? String(localized: "查看代理绕过列表", table: "Connections") : String(localized: "定位分流规则"), action: locate)
            }
            if let locate = locateProxy(item) { Button(String(localized: "查看使用的代理", table: "Connections"), action: locate) }
            Divider()
            Button(String(localized: "仅显示此来源", table: "Connections")) { filter.sourceKey = item.sourceKey }
            Button(String(localized: "仅显示此目标", table: "Connections")) { filter.target = item.target }
            Button(String(localized: "仅显示此出口", table: "Connections")) { filter.exit = item.exit.name }
            if let id = item.ruleID, !item.isInternal {
                Button(String(localized: "仅显示此规则的连接", table: "Connections")) { filter.ruleID = id }
            }
            Menu(String(localized: "更多筛选", table: "Connections")) {
                if let ip = item.destinationIP {
                    Button(String(localized: "仅显示此目标 IP", table: "Connections")) { filter.destinationIP = ip }
                }
                if item.port > 0 {
                    Button(String(localized: "仅显示此目标端口", table: "Connections")) { filter.destinationPort = item.port }
                }
                if !item.transport.isEmpty {
                    Button(String(localized: "仅显示此协议", table: "Connections")) { filter.transport = item.transport }
                }
                if !item.inbound.isEmpty {
                    Button(String(localized: "仅显示此入站方式", table: "Connections")) { filter.inbound = item.inbound }
                }
            }
            Menu("复制") {
                copy(String(localized: "目标地址"), item.target)
                if let ip = item.destinationIP { copy(String(localized: "目标 IP"), ip) }
                if let path = item.process.path { copy(String(localized: "进程路径"), path) }
                copy(String(localized: "命中规则"), item.rule)
                copy(String(localized: "出口"), item.exit.name)
            }
            if !history, item.process.app != nil {
                Button(String(localized: "断开此应用的所有连接…", table: "Connections"), role: .destructive) {
                    requestClose(store.active.filter { $0.process.key == item.process.key })
                }
            }
        }
        if rows.count > 1 {
            let items = rows.map(\.item)
            Menu("复制") {
                copy(String(localized: "目标域名", table: "Connections"), Connection.destinationList(items, field: .domain))
                copy(String(localized: "目标 IP"), Connection.destinationList(items, field: .ip))
                copy(String(localized: "目标地址"), Connection.destinationList(items, field: .address))
            }
        }
        if !rows.isEmpty && !history {
            Button(String(localized: "断开选中连接…", table: "Connections"), role: .destructive) { requestClose(rows.map(\.item)) }
        }
    }

    private func copy(_ label: String, _ text: String) -> some View {
        Button(label) {
            notify.copy(text)
        }.disabled(text.isEmpty)
    }

    private func requestClose(_ rows: [Connection]) {
        let ids = Set(rows.map(\.id))
        if ids.count == 1 { store.close(ids) } else { closing = ids }
    }

    private func locateRule(_ item: Connection) -> (() -> Void)? {
        if item.origin == .preference { return { session.navigation.show(.bypass) } }
        guard let id = item.ruleID, model.personal.value.rules.rule(id: id) != nil else { return nil }
        return { model.ruleJump = id; navigate(.rules) }
    }

    private func locateProxy(_ item: Connection) -> (() -> Void)? {
        guard let group = item.exit.groupID, model.proxies.groups.contains(where: { $0.id == group }) else { return nil }
        return { model.proxyJump = group; navigate(.proxies) }
    }

    private func openRule(_ action: ConnectionRuleAction, item: Connection) {
        guard model.personal.document != nil, !model.personal.busy, model.personal.failure == nil else {
            lastChange = nil
            notify(model.personal.failure ?? String(localized: "请等待分流规则加载完成。", table: "Connections"), .warning)
            return
        }
        inspector = false
        editor = ConnectionRuleRequest(action, item: item, library: model.personal.value)
    }

    private func verify(_ request: VerificationRequest) {
        model.verificationJump = request
        navigate(.rules)
    }

    private func saved(_ id: UUID, request: ConnectionRuleRequest) {
        let personal = model.personal
        guard let rule = personal.value.rules.rule(id: id) else { return }
        let original = request.rules.rule(id: id)
        let message: String
        if let original, rule.addresses.count > original.addresses.count, rule.addresses.starts(with: original.addresses) {
            let added = rule.addresses.dropFirst(original.addresses.count).formatted(.list(type: .and))
            message = String(localized: "已将 \(added) 加入「\(rule.name)」。", table: "Connections")
        } else if let original, let app = request.application, !original.applications.contains(app),
                  rule.applications.contains(app), original.applications.allSatisfy(rule.applications.contains) {
            message = String(localized: "已将 \(request.item.process.label) 加入「\(rule.name)」。", table: "Connections")
        } else {
            message = String(localized: "已保存「\(rule.name)」。", table: "Connections")
        }
        lastChange = RuleChange(verification: request.verification(for: rule), revision: personal.value.ruleSet.revision,
                                previous: request.rules, message: message,
                                warning: request.warning(for: rule, in: personal.value.editableRules))
    }

    private func feedbackBanner(_ change: RuleChange) -> some View {
        let status = model.ruleApplyStatus
        let reason: String
        let problem: UUID?
        let failed: Bool
        if case .failed(let error) = status {
            failed = true
            // The main window already shows the active runtime error and its
            // retry action. Keep the saved change and its repair link here.
            reason = model.local?.message == error ? "" : error
            problem = model.ruleFailure?.id
        } else {
            failed = false
            reason = change.warning ?? status.detail(for: model.personal.value.rules.rule(id: change.id), group: nil)
            problem = nil
        }
        let warned = change.warning != nil || status == .unknown
        return WaylineNotice(reason.isEmpty ? change.message : change.message + " " + reason,
                             kind: failed ? .error : warned ? .warning : status == .applied ? .success : .info,
                             title: status == .saved ? nil : status.title) {
            HStack(spacing: theme.metrics.small) {
                Button(String(localized: "撤销", table: "Connections")) {
                    Task {
                        do {
                            try await model.personal.saveRules(change.previous, revision: change.revision)
                            lastChange = nil
                            notify(String(localized: "已撤销规则更改。", table: "Connections"))
                        } catch { notify(sourceMessage(error), .warning) }
                    }
                }.disabled(model.personal.busy)
                Button(VerificationButton.title) { verify(change.verification) }
                if let problem {
                    Button(String(localized: "定位问题规则", table: "Rules")) { model.ruleJump = problem; navigate(.rules) }
                } else {
                    Button("查看规则") { model.ruleJump = change.id; navigate(.rules) }
                }
            }
        }.dismissible { lastChange = nil }
    }
}

private struct ConnectionQuickFilters: View {
    @Environment(\.wayline) private var theme
    @Binding var filter: ConnectionFilter
    @Binding var grouped: Bool
    let source: [Connection]
    let newConnectionsHint: String?
    @ViewState private var hovered: String?
    @ViewState private var showingHint = false
    private let buttonHeight: CGFloat = 28

    var body: some View {
        HStack(spacing: theme.metrics.small) {
            filterButton(String(localized: "只看新增连接", table: "Connections"), icon: "clock",
                         active: filter.startedSince != nil, detail: newConnectionsHint) {
                filter.toggleNewOnly()
            }
            filterButton(String(localized: "隐藏内部连接", table: "Connections"), icon: "eye.slash",
                         active: filter.hideInternal) {
                filter.setHideInternal(!filter.hideInternal, in: source)
            }
            filterButton(String(localized: "按来源分组", table: "Connections"), icon: "point.3.connected.trianglepath.dotted",
                         active: grouped) {
                grouped.toggle()
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if !inside {
                hovered = nil
                showingHint = false
            }
        }
        .task(id: hovered) {
            guard hovered != nil, !showingHint else { return }
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { showingHint = true }
        }
    }

    private func filterButton(_ title: String, icon: String, active: Bool, detail: String? = nil,
                              action: @escaping () -> Void) -> some View {
        Button {
            hovered = nil
            action()
        } label: {
            Image(systemName: icon)
                .frame(width: 32, height: buttonHeight)
                .foregroundStyle(active ? theme.colors.accent : theme.colors.muted)
                .background(active ? theme.materials.accentWash : theme.materials.control,
                            in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title).accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityHint(Text(verbatim: detail ?? ""))
        .onHover { inside in
            if inside { hovered = icon }
            else if hovered == icon { hovered = nil }
        }
        .overlay(alignment: .topTrailing) {
            if showingHint, hovered == icon {
                Text(verbatim: detail.map { "\(title)\n\($0)" } ?? title)
                    .font(theme.fonts.caption)
                    .foregroundStyle(theme.colors.ink)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(theme.colors.card, in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
                    .overlay { RoundedRectangle(cornerRadius: theme.metrics.iconRadius).strokeBorder(theme.colors.line) }
                    .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                    .fixedSize()
                    .offset(y: buttonHeight + 6)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
