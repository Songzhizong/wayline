import SwiftUI
import WaylineApplication
import WaylineDomain
import UniformTypeIdentifiers

struct LogsView: View {
    @Environment(\.waylineNotify) private var notify
    @Environment(\.wayline) var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let session: AppSession
    let compact: Bool
    @ViewState var filter = LogFilter()
    @ViewState private var page = LogPage()
    private var rows: [LogGroup] { page.rows }
    @ViewState private var applied: LogFilter?
    @ViewState private var reload = 0
    @ViewState private var hasRecords = false
    @ViewState var snapshot = [LogEvent]()
    @ViewState var selection = Set<Int>()
    @ViewState var paused = false
    @ViewState var following = true
    @ViewState var pending = 0
    @ViewState var wrap = false
    @ViewState var height: CGFloat = 220
    @ViewState var dragStart: CGFloat?
    @ViewState var showRange = false
    @ViewState var archived = false
    @ViewState private var earlier: LogCursor?
    @ViewState private var pages = [LogCursor]()
    @ViewState private var archiveVersion = 0
    @ViewState private var loading = false
    @ViewState private var report: DiagnosticReport?
    @ViewState private var generatingReport = false
    @ViewState private var archiveNotice: String?
    @ViewState private var archiveFailure: String?
    @ViewState private var loadedArchive: ArchiveRequest?
    @ViewState var revision = -1
    @ViewState var frozenTime = Date.now
    @ViewState var scrollRequest = 0
    @FocusState var searching: Bool
    @ViewState var focusRequest = 0
    @ViewState private var version = 0
    @ViewState private var replacement = 0

    private var journal: LogJournal { session.logs }
    private var selected: LogGroup? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return rows.first { $0.id == id }
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                controls
                if let failure = archiveFailure, !rows.isEmpty {
                    WaylineNotice(failure + String(localized: " 仍显示上次读取的记录。", table: "Logs"), kind: .warning) { retryButton }
                        .padding(.horizontal, theme.metrics.large).padding(.bottom, theme.metrics.small)
                } else if archiveFailure == nil, let issue = journal.disk?.issue ?? archiveNotice {
                    WaylineNotice(issue) {
                        Button(String(localized: "日志设置", table: "Logs")) { session.navigation.show(.disk) }
                            .buttonStyle(.waylineGhost).controlSize(.small)
                    }.padding(.horizontal, theme.metrics.large).padding(.bottom, theme.metrics.small)
                }
                if !session.panel.activity.suspended { list }
                if !session.panel.activity.suspended, let selected {
                    inspector(selected, maximum: max(156, geometry.size.height - 236))
                }
                footer
            }
        }
        .font(theme.fonts.compactBody)
        .toolbar {
            WaylinePageHeader(page: .logs, compact: compact) {
                if archived {
                    Label(String(localized: "应用 · 磁盘历史", table: "Logs"), systemImage: "externaldrive").labelStyle(.titleAndIcon).fixedSize()
                } else {
                    WaylineSegments(title: String(localized: "来源"), values: [nil] + LogSource.allCases.map(Optional.some),
                                    selection: $filter.source) { $0?.localizedTitle ?? String(localized: "全部") }
                        .frame(width: compact ? 238 : 300)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if archived {
                    Button(String(localized: "刷新磁盘历史", table: "Logs"), systemImage: "arrow.clockwise", action: reloadArchive)
                        .symbolEffect(.rotate, options: .repeating, isActive: loading && !reduceMotion)
                        .disabled(loading)
                        .accessibilityValue("处理中", isEnabled: loading)
                        .help(String(localized: "刷新磁盘历史", table: "Logs"))
                    Button(String(localized: "管理磁盘日志", table: "Logs"), systemImage: "externaldrive") { session.navigation.show(.logs) }
                        .help(String(localized: "在高级设置中清除磁盘日志", table: "Logs"))
                } else {
                    Button(paused ? String(localized: "继续刷新") : String(localized: "暂停刷新"), systemImage: paused ? "play" : "pause") {
                        if !paused {
                            snapshot = journal.events.filter { $0.id <= revision }
                            frozenTime = .now
                        } else { snapshot = [] }
                        paused.toggle()
                    }.help(paused ? String(localized: "继续刷新") : String(localized: "暂停刷新，后台继续接收", table: "Logs"))
                }
                Button(String(localized: "导出诊断报告", table: "Logs"), systemImage: "doc.text.magnifyingglass", action: previewReport)
                    .help(String(localized: "预览并导出本次会话的诊断报告", table: "Logs"))
                    .disabled(generatingReport)
                Button(String(localized: "导出脱敏日志", table: "Logs"), systemImage: "square.and.arrow.up", action: export)
                    .disabled(rows.isEmpty || loading).help(archived ? String(localized: "导出当前页筛选后的脱敏日志", table: "Logs") : String(localized: "导出筛选后的脱敏日志", table: "Logs"))
                Menu("更多操作", systemImage: "ellipsis.circle") {
                    Toggle(String(localized: "自动换行", table: "Logs"), isOn: $wrap)
                    Toggle(String(localized: "折叠连续重复消息", table: "Logs"), isOn: $filter.collapse)
                    Toggle(String(localized: "隐藏连接事件", table: "Logs"), isOn: $filter.hideConnections)
                    Button("清除筛选") { filter = LogFilter() }
                    if !archived {
                        Divider()
                        Button(String(localized: "清空会话日志", table: "Logs"), role: .destructive) {
                            journal.clear()
                            releasePage()
                            reload += 1
                            pending = 0
                        }.help(String(localized: "清空当前会话，不删除磁盘日志", table: "Logs"))
                    }
                    Divider()
                    if journal.disk != nil { switchScope }
                    Button(String(localized: "日志偏好…", table: "Logs")) { session.navigation.show(.appLevel) }
                    if let url = session.maintenance?.root.appending(path: "Logs") {
                        Button(String(localized: "打开日志目录", table: "Logs")) {
                            if !NSWorkspace.shared.open(url) { notify(String(localized: "无法打开日志目录。", table: "Logs"), .error) }
                        }.disabled(!FileManager.default.fileExists(atPath: url.path))
                    }
                }.menuIndicator(.hidden).help("更多操作")
            }
        }
        .sheet(item: $report) { snapshot in
            DiagnosticReportDialog(report: snapshot, session: session)
        }
        .onChange(of: session.panel.activity.suspended) { _, suspended in
            if suspended { releasePage() }
        }
        .task(id: request) {
            guard let request else { return }
            if request.filter.query != applied?.query && !request.filter.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            }
            if archived {
                await rebuild(snapshot, filter: request.filter, now: frozenTime)
            } else if paused {
                if revision < 0 {
                    snapshot = journal.events
                    revision = journal.revision
                    frozenTime = .now
                }
                if applied != request.filter { await rebuild(snapshot, filter: request.filter, now: frozenTime) }
            } else {
                for await _ in journal.changes() {
                    guard !Task.isCancelled else { return }
                    await refresh(request.filter)
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                }
            }
        }
        .task(id: needsClock) {
            guard needsClock else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if session.overview.running { session.overview.refreshConnections(at: .now) }
                if !paused, let first = rows.first, !filter.includes(first.first.date, now: .now) {
                    applied = nil
                    reload += 1
                }
            }
        }
        .task(id: archiveRequest) {
            guard let request = archiveRequest, let disk = journal.disk else { return }
            await readHistory(request, disk: disk)
        }
        .onChange(of: filter) { old, new in
            if old.period != new.period || (new.period == .custom && old.end != new.end) {
                pages = []
                earlier = nil
            }
            follow()
        }
        .onExitCommand {
            if searching { searching = false; focusRequest += 1 }
            else { selection.removeAll() }
        }
    }

    private func reloadArchive() {
        guard archived, !loading else { return }
        pages = []
        archiveVersion += 1
    }

    private var retryButton: some View {
        Button("重新读取", action: reloadArchive)
            .buttonStyle(.waylineSecondary).controlSize(.regular).disabled(loading)
    }

    private struct ArchiveRequest: Equatable {
        let version: Int
        let before: Date?
        let cursor: LogCursor?
    }

    private var archiveRequest: ArchiveRequest? {
        guard archived, !session.panel.activity.closed else { return nil }
        return ArchiveRequest(version: archiveVersion, before: filter.period == .custom ? filter.end : nil, cursor: pages.last)
    }

    private var switchScope: some View {
        Button(archived ? String(localized: "返回本次会话", table: "Logs") : String(localized: "磁盘历史", table: "Logs"), systemImage: archived ? "arrow.uturn.left" : "clock.arrow.circlepath") {
            archived.toggle()
            paused = false
            loading = archived
            archiveFailure = nil
            archiveNotice = nil
            earlier = nil
            pages = []
            filter = LogFilter()
            selection.removeAll()
            releasePage()
            follow()
        }
    }

    private func readHistory(_ request: ArchiveRequest, disk: LogDisk) async {
        loading = true
        let keepingRows = loadedArchive?.before == request.before && loadedArchive?.cursor == request.cursor
            && !rows.isEmpty
        if !keepingRows {
            releasePage()
            earlier = nil
        }
        archiveNotice = nil
        archiveFailure = nil
        do {
            let history = try await disk.history(before: request.before, cursor: request.cursor)
            guard !Task.isCancelled, archiveRequest == request else { return }
            snapshot = history.events
            loadedArchive = request
            earlier = history.cursor
            if history.skipped { archiveNotice = String(localized: "已跳过无法识别的记录。", table: "Logs") }
            frozenTime = .now
            if !keepingRows { follow() }
        } catch {
            guard !Task.isCancelled, archiveRequest == request else { return }
            archiveFailure = request.cursor == nil ? String(localized: "无法读取磁盘日志，请检查目录权限后刷新。", table: "Logs") : String(localized: "历史文件已更改或无法读取，请刷新磁盘历史。", table: "Logs")
        }
        reload += 1
        loading = false
    }

    private struct Request: Equatable {
        let filter: LogFilter
        let archived, paused: Bool
        let reload: Int
    }

    private var request: Request? {
        guard !session.panel.activity.closed, !loading else { return nil }
        return Request(filter: filter, archived: archived, paused: paused, reload: reload)
    }

    private var needsClock: Bool {
        !session.panel.activity.closed && !archived &&
            (session.overview.running || (!paused && filter.period != .session && filter.period != .custom))
    }

    private func releasePage() {
        loadedArchive = nil
        snapshot = []
        replacement += 1
        version += 1
        page = LogPage()
        applied = nil
        revision = -1
        selection.removeAll()
        hasRecords = false
        pending = 0
    }

    private func groups(_ events: [LogEvent], filter: LogFilter, now: Date) async -> [LogGroup] {
        let worker = Task.detached(priority: .userInitiated) { filter.rows(events, now: now) }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    private func rebuild(_ events: [LogEvent], filter: LogFilter, now: Date) async {
        let result = await groups(events, filter: filter, now: now)
        guard !Task.isCancelled else { return }
        var next = LogPage()
        next.append(result, collapse: false)
        replacement += 1
        version += 1
        page = next
        hasRecords = !events.isEmpty
        applied = filter
        if !selection.isEmpty { selection.formIntersection(result.map(\.id)) }
    }

    private func refresh(_ filter: LogFilter) async {
        let current = journal.revision
        let oldest = journal.oldestID
        let firstLoad = revision < 0
        if firstLoad || applied != filter || oldest == nil || (oldest ?? 0) > revision + 1 {
            await rebuild(journal.events, filter: filter, now: .now)
            guard !Task.isCancelled else { return }
            if firstLoad, let sample = rows.first(where: { $0.first.detail?.raw.isEmpty == false }) {
                selection = [sample.id]
            }
        } else if current != revision, let oldest {
            let delta = await groups(journal.events(after: revision), filter: filter, now: .now)
            guard !Task.isCancelled else { return }
            if !delta.isEmpty || (rows.first?.id ?? oldest) < oldest { version += 1 }
            page.trim(before: oldest)
            page.append(delta, collapse: filter.collapse)
            hasRecords = true
            if !selection.isEmpty { selection = selection.filter { $0 >= oldest } }
            if !following { pending += delta.reduce(0) { $0 + 1 + $1.repeats.count } }
        }
        revision = current
    }

    private func follow() {
        following = true
        pending = 0
        scrollRequest += 1
    }

    private var controls: some View {
        VStack(spacing: 8) {
            WaylineFilterBar {
                if compact {
                    WaylineFilterMenu(title: String(localized: "筛选")) {
                        levelMenu
                        categoryMenu
                        periodMenu
                        Button("清除筛选") { filter = LogFilter() }
                    }.fixedSize()
                } else {
                    levelMenu
                    categoryMenu
                    periodMenu
                }
                Toggle(String(localized: "仅看异常", table: "Logs"), isOn: $filter.exceptions).waylineCheckbox(.compact).fixedSize()
                WaylineSearchField(title: String(localized: "搜索日志", table: "Logs"), query: $filter.query, focus: $searching)
                    .frame(maxWidth: 300)
                    .background {
                        Button(String(localized: "搜索日志", table: "Logs")) { searching = true }.keyboardShortcut("f").opacity(0)
                    }.waylineFilterSearch()
            }
            .popover(isPresented: $showRange) {
                VStack(alignment: .leading) {
                    DatePicker("开始", selection: $filter.start, displayedComponents: [.date, .hourAndMinute])
                    DatePicker("结束", selection: $filter.end, displayedComponents: [.date, .hourAndMinute])
                    Button("应用") {
                        filter.start = Calendar.current.dateInterval(of: .minute, for: filter.start)?.start ?? filter.start
                        filter.end = Calendar.current.dateInterval(of: .minute, for: filter.end)?.end.addingTimeInterval(-0.001) ?? filter.end
                        filter.period = .custom
                        showRange = false
                    }.buttonStyle(.waylinePrimary).controlSize(.regular)
                        .disabled(filter.start > filter.end).keyboardShortcut(.defaultAction)
                }.padding()
            }
            if filter.operation != nil || filter.session != nil || filter.resource != nil || filter.hideConnections || (compact && (filter.category != nil || filter.level != nil || filter.period != .session)) {
                HStack {
                    if filter.operation != nil { Text("相关事件", tableName: "Logs") }
                    if filter.session != nil { Text("同一会话", tableName: "Logs") }
                    if filter.resource != nil { Text("同一资源", tableName: "Logs") }
                    if filter.hideConnections { Text("已隐藏连接", tableName: "Logs") }
                    if compact {
                        Text(filter.level?.title ?? "")
                        Text(filter.category?.localizedTitle ?? "")
                        Text(periodTitle(filter.period))
                    }
                    Spacer()
                    Button("清除筛选") { filter = LogFilter() }.buttonStyle(.waylineGhost).controlSize(.small)
                }
            }
        }.padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var levelMenu: some View {
        WaylineFilterMenu(title: filter.level?.title ?? String(localized: "级别")) {
            Picker("级别", selection: $filter.level) {
                Text("全部级别", tableName: "Logs").tag(nil as LogLevel?)
                ForEach(LogLevel.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
            }.pickerStyle(.inline).labelsHidden()
        }.fixedSize()
    }

    private var categoryMenu: some View {
        WaylineFilterMenu(title: filter.category?.localizedTitle ?? String(localized: "分类")) {
            Picker("分类", selection: $filter.category) {
                Text("全部分类", tableName: "Logs").tag(nil as LogCategory?)
                ForEach(LogCategory.allCases, id: \.self) { Text($0.localizedTitle).tag(Optional($0)) }
            }.pickerStyle(.inline).labelsHidden()
        }.fixedSize()
    }

    private func periodTitle(_ period: LogFilter.Period) -> String {
        archived && period == .session ? String(localized: "全部时间", table: "Logs") : period.localizedTitle
    }

    private var periodMenu: some View {
        WaylineFilterMenu(title: periodTitle(filter.period)) {
            ForEach(LogFilter.Period.allCases, id: \.self) { period in
                Button {
                    if period == .custom { showRange = true } else { filter.period = period }
                } label: {
                    if filter.period == period {
                        Label(periodTitle(period), systemImage: "checkmark")
                    } else {
                        Text(periodTitle(period))
                    }
                }
            }
        }.fixedSize()
    }

    private var list: some View {
        VStack(spacing: 0) {
            WaylineTableHeader(density: .compact) {
                columns(nil).padding(.horizontal, theme.metrics.large)
            }
            LogTable(rows: rows, version: version, replacement: replacement, wrap: wrap, scrollRequest: scrollRequest,
                     focusRequest: focusRequest, selection: $selection, following: $following) { row in
                AnyView(columns(row).font(theme.fonts.compactBody).padding(.horizontal, theme.metrics.large))
            } menu: { ids in
                WaylineRowMenu.hosting(rowMenu(ids))
            } copy: { ids in
                copy(ids, mode: .message)
            }
                .background {
                    LogScrollObserver { bottom in
                        following = bottom
                        if bottom { pending = 0 }
                    }
                }
                .overlay {
                    if rows.isEmpty {
                        if loading || (applied == nil && archiveFailure == nil) {
                            WaylineLoadingState(archived ? String(localized: "正在读取磁盘日志…", table: "Logs") : String(localized: "正在读取会话日志…", table: "Logs"), delayed: true)
                        } else if let failure = archiveFailure {
                            WaylineErrorState(String(localized: "无法读取磁盘日志", table: "Logs"), detail: failure) {
                                HStack {
                                    retryButton
                                    Button(String(localized: "日志设置", table: "Logs")) { session.navigation.show(.disk) }
                                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                                }
                            }
                        } else {
                            emptyLogs
                        }
                    }
                }
        }
    }

    @ViewBuilder private var emptyLogs: some View {
        if hasRecords {
            let paged = archived && (earlier != nil || !pages.isEmpty)
            WaylineEmptyState(title: String(localized: "没有匹配的日志", table: "Logs"),
                              detail: paged ? String(localized: "本页没有匹配项，请翻页或修改筛选条件。", table: "Logs") : String(localized: "尝试其他关键词或筛选条件。", table: "Logs"),
                              reset: .init { filter = LogFilter() })
        } else if archived {
            WaylineEmptyState(title: String(localized: "暂无磁盘日志", table: "Logs"), artwork: RoutingGlyph.logs.image,
                              detail: String(localized: "可在高级设置中开启磁盘保存，并选择是否保存内核日志。", table: "Logs"),
                              reset: filter.period != .session ? .init { filter = LogFilter() } : nil) {
                Button(String(localized: "日志设置", table: "Logs")) { session.navigation.show(.disk) }
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
            }
        } else {
            WaylineEmptyState(title: String(localized: "暂无会话日志", table: "Logs"), artwork: RoutingGlyph.logs.image,
                              detail: paused ? String(localized: "已暂停刷新") : String(localized: "等待新事件，或检查日志采集级别。", table: "Logs")) {
                if paused {
                    Button("继续刷新") { paused = false }.buttonStyle(.waylineSecondary).controlSize(.regular)
                }
            }
        }
    }

    @ViewBuilder private func rowMenu(_ ids: Set<Int>) -> some View {
        Button(String(localized: "复制消息", table: "Logs")) { copy(ids, mode: .message) }
        Button(String(localized: "复制完整记录", table: "Logs")) { copy(ids, mode: .full) }
        Button(String(localized: "复制脱敏记录", table: "Logs")) { copy(ids, mode: .safe) }
        if ids.count == 1, let event = rows.first(where: { ids.contains($0.id) })?.first {
            Divider()
            Button(String(localized: "筛选此来源", table: "Logs")) { filter.source = event.source }
            Button(String(localized: "筛选此分类", table: "Logs")) { filter.category = event.category; filter.hideConnections = false }
            links(event)
            Button("查看详情") { selection = ids }
        }
    }

    private func columns(_ row: LogGroup?) -> some View {
        let event = row?.first
        return HStack(spacing: 10) {
            Text(event.map { (archived ? Self.archiveClock : Self.clock).string(from: $0.date) } ?? String(localized: "时间")).monospacedDigit()
                .waylineColumn(.init(archived ? 156 : 106))
            Group {
                if let event {
                    WaylineStatusBadge(.init(event.level.title, event.level.tone),
                                       style: .inline, marker: .icon(event.level.symbol))
                } else { Text("级别") }
            }.waylineColumn(.init(80))
            Text(event?.source.localizedTitle ?? String(localized: "来源")).waylineColumn(.init(76))
            Text(event?.summary ?? String(localized: "消息")).lineLimit(wrap ? nil : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let row, !row.repeats.isEmpty {
                WaylineCountBadge(row.repeats.count + 1, inline: true, prefix: "× ", tone: .primary)
            }
        }
        .frame(minHeight: theme.metrics.list.journal)
        .contentShape(Rectangle())

    }

    private var footer: some View {
        let counts = page
        let warning: WaylineStatusTone = counts.warnings == 0 ? .neutral : .warning
        let error: WaylineStatusTone = counts.errors == 0 ? .neutral : .error
        return HStack(spacing: 15) {
            if archived {
                Label(String(localized: "磁盘快照", table: "Logs"), systemImage: "externaldrive")
            } else {
                WaylineStatusBadge(paused ? .init(String(localized: "已暂停"), .warning) : .init(String(localized: "实时"), .success),
                                   style: .inline, marker: .dot)
            }
            Divider().frame(height: 14)
            Text(archived && (earlier != nil || !pages.isEmpty) ? String(localized: "本页 \(counts.total) 条", table: "Logs") : String(localized: "\(counts.total) 条记录", table: "Logs"))
            Label {
                WaylineCountBadge(counts.warnings, inline: true, tone: warning)
            } icon: { Image(systemName: LogLevel.warning.symbol) }
            .foregroundStyle(warning.color(theme.colors)).accessibilityLabel(String(localized: "警告 \(counts.warnings) 条", table: "Logs"))
            Label {
                WaylineCountBadge(counts.errors, inline: true, tone: error)
            } icon: { Image(systemName: LogLevel.error.symbol) }
            .foregroundStyle(error.color(theme.colors)).accessibilityLabel(String(localized: "错误 \(counts.errors) 条", table: "Logs"))
            Spacer()
            if archived && (earlier != nil || !pages.isEmpty) {
                WaylinePagination(historyPage: pages.count + 1,
                                  newer: pages.isEmpty ? nil : { _ = pages.popLast() },
                                  older: earlier.map { cursor in { pages.append(cursor) } })
                    .disabled(loading)
                    .help(String(localized: "每页最多 10,000 条，搜索和导出仅作用于当前页", table: "Logs"))
            }
            if journal.disk != nil { switchScope.buttonStyle(.waylineGhost).controlSize(.small) }
            if !archived {
                Button(pending > 0 ? String(localized: "\(pending) 条新日志", table: "Logs") : String(localized: "跟随最新", table: "Logs"), systemImage: "arrow.down") { follow() }
                    .buttonStyle(.waylineGhost).controlSize(.small).disabled(following)
            }
        }.padding(.horizontal, theme.metrics.large).frame(height: theme.metrics.list.regular).overlay(alignment: .top) { Divider() }
    }

    enum CopyMode: Sendable { case message, full, safe }
    func copy(_ ids: Set<Int>, mode: CopyMode) {
        let current = rows
        Task {
            let text = await Task.detached(priority: .userInitiated) {
                current.filter { ids.contains($0.id) }.flatMap(\.all).map {
                    mode == .message ? $0.summary : $0.line(redacted: mode == .safe)
                }.joined(separator: "\n")
            }.value
            notify.copy(text)
        }
    }

    private func previewReport() {
        generatingReport = true
        let model = session.overview
        let events = journal.events, source = model.current, groups = model.providerGroups
        let settings = model.settings.settings, selected = model.mode, running = model.local?.status?.mode
        let system = model.power.usingSystem, tun = model.power.usingTUN, dns = session.dns.running
        let version = model.local == nil ? nil : model.core.descriptor.version
        Task {
            report = await Task.detached(priority: .userInitiated) {
                DiagnosticReport(events: events, source: source, groups: groups, settings: settings, selected: selected,
                                 running: running, systemProxy: system, tun: tun, dns: dns, coreVersion: version)
            }.value
            generatingReport = false
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Wayline-Logs.txt"
        let current = rows
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    try await Task.detached(priority: .utility) { [files = session.maintenance] in
                        try files?.checkExport(url)
                        let text = current.flatMap(\.all).map { $0.line(redacted: true) }.joined(separator: "\n")
                        try text.write(to: url, atomically: true, encoding: .utf8)
                    }.value
                    session.log(.logExported)
                    notify(String(localized: "文件已导出。", table: "Settings"))
                } catch {
                    session.log(.logExportFailed)
                    notify(String(localized: "无法写入日志，请检查权限并选择应用数据目录以外的位置。", table: "Logs"), .error)
                }
            }
        }
    }

    private static let archiveClock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
}
