import SwiftUI
import WaylineDomain
import WaylineApplication
import WaylineRuntimeAPI

/// Both layouts render the same group, filters and selection.
struct NodesView: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let route: GlobalRoute
    private var snapshot: ProxySelection { route.selection }
    let group: ProxyGroup
    let browse: (String) -> Void
    var personalCommands: AnyView?
    var offsets: ProxyScrollOffsets?
    @FocusState private var searchFocused: Bool
    @ViewState private var filter = MemberFilter()
    @ViewState private var status: NodesViewModel.MeasurementStatus?
    @ViewState private var serviceTest: MemberServiceTest?
    @ViewState private var detail: ProxyMember?
    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var retry = 0
    @ViewState private var providerError: String?
    @ViewState private var wideList = false
    @ViewState private var locateSelection = false
    @ViewState private var filteredRows: FilteredRows?
    @Environment(\.waylineNotify) private var notify

    private struct ProviderRequest: Equatable {
        let source: ObjectIdentifier
        let revision: UUID?
        let retry: Int
    }

    private var providerSource: ProxyGroup? {
        model.configuredGroups.first { $0.id == group.id && $0.pendingProviders }
    }

    private func loadProviders() async {
        providerError = nil
        guard isEnabled, let source = providerSource, let local = model.local else { return }
        repeat {
            do {
                let result = try await local.loadGroup(source)
                guard !Task.isCancelled, providerSource === source else { return }
                let old = model.providerGroups[source.id]
                if old?.members != result.members || old?.currentID != result.currentID ||
                    old?.shadowedIDs != result.shadowedIDs || old?.providerFailure != result.providerFailure || old?.liveSelection != result.liveSelection {
                    model.providerGroups[source.id] = result
                }
                providerError = result.providerFailure ? RuntimeFailure.providerFailed.localizedDescription : nil
                if !result.liveSelection { return }
            } catch {
                guard !Task.isCancelled else { return }
                model.providerGroups[source.id] = nil
                providerError = (error as? CompilationDiagnostic)?.message ?? (error as? RuntimeFailure)?.localizedDescription
                    ?? RuntimeFailure.providerFailed.localizedDescription
                if local.status == nil || error is CompilationDiagnostic { return }
            }
            try? await Task.sleep(for: .seconds(2))
        } while !Task.isCancelled
    }

    private var list: Bool { model.settings.state.proxyListLayout == true }
    private var speed: KernelSettings.SpeedTest { model.settings.settings.kernel.speedTest }

    private struct FilterRequest: Equatable, Sendable {
        let group: ProxyGroup
        let filter: MemberFilter
        let delays: [String: Int]
        let matchingIDs: Set<String>?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.group === rhs.group && lhs.filter == rhs.filter && lhs.delays == rhs.delays &&
                lhs.matchingIDs == rhs.matchingIDs
        }
    }

    private struct FilteredRows: Sendable {
        let request: FilterRequest
        let scope: [ProxyMember]
        let members: [ProxyMember]
        let ids: Set<String>
        let nodeCount: Int

        init(_ request: FilterRequest) throws {
            self.request = request
            let group = request.group
            let ordered = request.filter.order == .original ? group.displayMembers : group.members
            scope = try request.filter.apply(to: ordered, delays: request.delays, checkCancellation: Task.checkCancellation)
            if let matchingIDs = request.matchingIDs {
                members = scope.filter { matchingIDs.contains($0.id) }
            } else {
                members = scope
            }
            ids = Set(members.lazy.map(\.id))
            nodeCount = members.lazy.compactMap(\.node).count
        }
    }

    private var filterRequest: FilterRequest? {
        // Keep a filtered batch in place until the last result is published, just like latency sorting.
        let matchingIDs: Set<String>?
        let delays: [String: Int]
        if let test = serviceTest {
            matchingIDs = test.run.running ? filteredRows?.request.matchingIDs : test.matchingIDs
            delays = filter.order != .latency ? [:] : test.run.running ? filteredRows?.request.delays ?? [:] : test.responseTimes
        } else {
            matchingIDs = status.map { status in
                let nodes = model.nodes
                if nodes.measuring { return filteredRows?.request.matchingIDs ?? [] }
                let thresholds = speed
                return nodes.tested.filter { nodes.measurementStatus($0, speed: thresholds) == status }
            }
            delays = filter.order == .latency ? model.nodes.sortingDelays : [:]
        }
        return filter == MemberFilter() && matchingIDs == nil ? nil : FilterRequest(group: group, filter: filter,
            delays: delays, matchingIDs: matchingIDs)
    }

    var body: some View {
        let request = filterRequest
        // Keep the grid mounted while a new query is running. Only settled
        // results can be selected, measured, or used as a scroll target.
        let result = request != nil && filteredRows?.request.group === group ? filteredRows : nil
        let loading = request != nil && result?.request != request
        let members = result?.members ?? group.displayMembers
        let choice = snapshot.selected(group)
        let hidden = choice.map { result?.ids.contains($0.id) == false } ?? false
        let count = providerSource == nil ? (result?.nodeCount ?? group.nodeCount) : members.filter { $0.node != nil && model.globalID(for: $0) != nil }.count
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                header(choice, hidden: hidden, loading: loading).padding([.top, .horizontal], theme.metrics.large)
                tools(members, count: count, loading: loading).padding(theme.metrics.large)
                if let test = serviceTest {
                    MemberServiceSummary(test: test, scope: result?.scope ?? group.displayMembers, order: $filter.order,
                                         retry: { start(test.run.target, members: $0) }, close: exitService)
                        .padding(.horizontal, theme.metrics.large)
                        .observeSelection(test.run)
                        .onChange(of: test.run.message) { _, message in
                            if let message { notify(message, .error) }
                        }
                } else {
                    MemberMeasurements(nodes: model.nodes, members: result?.scope ?? group.displayMembers, speed: speed,
                                       measure: measure, controls: .init(status: $status, order: $filter.order))
                        .padding(.horizontal, theme.metrics.large)
                        .disabled(loading && !model.nodes.measuring)
                }
                if let providerError {
                    WaylineNotice(providerError, kind: .error) {
                        Button(group.liveSelection ? String(localized: "重新检查", table: "Nodes") : String(localized: "重试")) {
                            retry += 1
                        }.buttonStyle(.waylineSecondary).controlSize(.small)
                    }.padding(.horizontal, theme.metrics.large)
                } else if group.pendingProviders && model.local != nil {
                    WaylineLoadingState(String(localized: "正在加载代理集合", table: "Nodes"), style: .local, delayed: true)
                }
                if !group.shadowedIDs.isEmpty {
                    Text("同一集合中有重名成员，无法单独选择。", tableName: "Nodes").foregroundStyle(theme.colors.muted)
                        .padding(.horizontal, theme.metrics.large)
                }
                if providerSource != nil && snapshot.lostPin(group) && !group.pendingProviders {
                    Text("暂时无法确认已保存的成员，已保留原选择。", tableName: "Nodes").foregroundStyle(theme.colors.warning)
                        .padding(.horizontal, theme.metrics.large)
                } else if group.mode == .select && choice == nil && !group.members.isEmpty {
                    Text(snapshot.selectionLabel(group)).foregroundStyle(theme.colors.warning)
                        .padding(.horizontal, theme.metrics.large)
                }
                content(members, selected: choice?.id)
                    .disabled(loading)
                    .overlay {
                        if loading { WaylineLoadingState(String(localized: "正在整理成员", table: "Nodes"), style: .local, delayed: true) }
                    }
            }
            .onChange(of: locateSelection && !loading) { _, ready in
                guard ready else { return }
                if let choice { proxy.scrollTo(choice.id, anchor: .center) }
                locateSelection = false
            }
        }
        .background {
            Button(String(localized: "搜索成员", table: "Nodes")) { searchFocused = true }
                .keyboardShortcut("f").hidden().accessibilityHidden(true)
        }
        .task(id: isEnabled ? providerSource.map { ProviderRequest(source: ObjectIdentifier($0), revision: model.local?.status?.revision, retry: retry) } : nil) {
            await loadProviders()
        }
        .task(id: request) {
            guard let request else { filteredRows = nil; return }
            let worker = Task.detached(priority: .userInitiated) { try FilteredRows(request) }
            let rows = try? await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled { filteredRows = rows }
        }
        .onDisappear { exitService() }
        .sheet(item: $detail) { member in
            MemberDetails(model: model, member: member) { id in
                detail = nil
                browse(id)
            }
        }
    }

    @ViewBuilder private func content(_ members: [ProxyMember], selected: String?) -> some View {
        if members.isEmpty, group.members.isEmpty, providerSource != nil, model.local != nil {
            if !group.pendingProviders && providerError == nil {
                WaylineEmptyState(title: String(localized: "筛选后没有可用成员", table: "Nodes"),
                                  detail: String(localized: "请检查策略组的配置。", table: "Nodes"))
            } else { Spacer() }
        } else if members.isEmpty {
            let empty = group.members.isEmpty
            WaylineEmptyState(title: empty ? (group.pendingProviders ? String(localized: "代理集合尚未加载", table: "Nodes") : String(localized: "暂无成员")) : String(localized: "没有匹配的成员"),
                              detail: empty ? (group.pendingProviders ? String(localized: "当前未下载代理集合，请检查配置来源。", table: "Nodes") : String(localized: "请检查策略组的配置。", table: "Nodes")) : String(localized: "请尝试其他关键词或筛选条件。"),
                              reset: empty ? nil : .init { clearFilters() })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            if list {
                WaylineTableHeader { MemberColumns(identity: nil, test: serviceTest, speed: speed, wide: wideList) { Text("延迟", tableName: "Nodes") } }
                    .onGeometryChange(for: Bool.self) { $0.size.width >= 610 } action: { wideList = $0 }
                    .padding(.horizontal, theme.metrics.large)
            }
            WaylineScrollView {
                LazyVGrid(columns: [list ? GridItem(.flexible()) :
                    GridItem(.adaptive(minimum: 218), spacing: theme.metrics.small)], spacing: list ? 0 : theme.metrics.small) {
                    ForEach(Array(members.enumerated()), id: \.element.id) { index, member in
                        MemberCell(identity: MemberIdentity(member, personal: model.personal),
                                   added: group.addedIDs.contains(member.id), showSource: group.duplicateNames.contains(member.name),
                                   list: list, index: index, selected: member.id == selected,
                                   manual: group.mode == .select && !group.shadowedIDs.contains(member.id), nodes: model.nodes,
                                   speed: speed, test: serviceTest, wide: wideList,
                                   choose: { model.select(member, in: group, using: snapshot) },
                                   inspect: { detail = member }, browse: browse) {
                            memberActions(member)
                        }
                        .id(member.id)
                    }
                }.padding(.horizontal, theme.metrics.large).padding(.bottom, theme.metrics.large)
            }.modifier(ProxyScrollMemory(offsets: offsets, key: group.id))
        }
    }

    @ViewBuilder private func memberActions(_ member: ProxyMember) -> some View {
        if group.mode == .select && !group.shadowedIDs.contains(member.id) {
            Button(String(localized: "选用此成员", table: "Nodes")) { model.select(member, in: group, using: snapshot) }
        }
        if case .group(let child, _) = member {
            Button("查看策略组") { browse(child) }
        }
        if let node = member.node {
            if model.globalID(for: member) != nil {
                if let test = serviceTest {
                    Button(String(localized: "重测此服务", table: "Nodes")) {
                        start(test.run.target, members: [member])
                    }.disabled(test.run.running)
                } else {
                    Button("单独测速") { measure([node]) }.disabled(model.nodes.measuring)
                }
            }
            let favorite = model.nodes.favorites.contains(node.id)
            Button(favorite ? String(localized: "取消节点收藏", table: "Nodes") : String(localized: "收藏节点"),
                   systemImage: favorite ? "star.slash" : "star") {
                Task { await model.nodes.toggle(node) }
            }.disabled(!model.nodes.ready)
            Button(String(localized: "复制节点名称", table: "Nodes"), systemImage: "doc.on.doc") { notify.copy(node.name) }
        }
        if member != .direct && member != .reject, let id = model.globalID(for: member) {
            Button("设为全局出口") {
                model.chooseExit(id, for: snapshot.profile, from: snapshot.profile)
            }.disabled(!route.resolve(id).usable)
        }
        Button("查看详情") { detail = member }
    }

    private func header(_ choice: ProxyMember?, hidden: Bool, loading: Bool) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                HStack(spacing: theme.metrics.small) {
                    if group.id.hasPrefix("personal:") { PersonalGroupIcon(mode: group.mode) }
                    Text(verbatim: group.name).font(theme.fonts.contentTitle).help(group.name)
                }
                let info = Text("\(group.mode.localizedTitle) · \(group.members.count) 个成员", tableName: "Nodes")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                if let choice {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) {
                            info
                            Divider().frame(height: 16)
                            currentSelection(choice, hidden: hidden).disabled(loading)
                        }.fixedSize()
                        VStack(alignment: .leading, spacing: 5) {
                            info
                            currentSelection(choice, hidden: hidden).disabled(loading)
                        }
                    }
                } else { info }
            }.lineLimit(1)
            Spacer()
            if group.mode == .select {
                RecentMembersButton(model: model, group: group, snapshot: snapshot)
                    .id(group.id)
            }
            Menu {
                if let personalCommands {
                    personalCommands
                    Divider()
                }
                Button("清除筛选") { clearFilters(); filter.order = .original }
            } label: {
                Image(systemName: "ellipsis")
            }.menuStyle(.button)
                .buttonStyle(.waylineIcon).controlSize(.large).menuIndicator(.hidden).accessibilityLabel("更多操作").help("更多操作")
        }
    }

    private func currentSelection(_ choice: ProxyMember, hidden: Bool) -> some View {
        let identity = MemberIdentity(choice, personal: model.personal)
        return Button {
            if hidden { clearFilters() }
            locateSelection = true
        } label: {
            HStack(spacing: 8) {
                Text("当前选择", tableName: "Nodes").foregroundStyle(theme.colors.muted).fixedSize()
                identity.icon(19)
                Text(verbatim: identity.title(in: group)).fontWeight(.medium).truncationMode(.middle)
                if let node = choice.node {
                    if let serviceTest {
                        MemberResponse(test: serviceTest, id: choice.id, speed: speed)
                    } else {
                        MemberDelay(node: node, nodes: model.nodes, speed: speed, inline: true)
                    }
                }
                Image(systemName: hidden ? "line.3.horizontal.decrease.circle" : "scope")
                    .foregroundStyle(theme.colors.accent).fixedSize()
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).font(theme.fonts.compactBody)
        .help(hidden ? String(localized: "清除筛选并定位当前选择", table: "Nodes") : String(localized: "定位当前选择", table: "Nodes"))
        .accessibilityHint(hidden ? String(localized: "清除筛选并定位当前选择", table: "Nodes") : String(localized: "定位当前选择", table: "Nodes"))
    }

    private func clearFilters() {
        if let serviceTest { serviceTest.status = .all } else { status = nil }
        filter.query = ""
        filter.transport = nil
        filter.source = nil
    }

    private func tools(_ members: [ProxyMember], count: Int, loading: Bool) -> some View {
        WaylineFilterBar {
            WaylineSearchField(title: String(localized: "搜索成员", table: "Nodes"), query: $filter.query, focus: $searchFocused)
                .waylineFilterSearch()
            actions(members, count: count, loading: loading)
        }
    }

    @ViewBuilder private func actions(_ members: [ProxyMember], count: Int, loading: Bool) -> some View {
        let filtered = filter.source != nil || filter.transport != nil
        WaylineFilterMenu(title: filtered ? String(localized: "已筛选") : String(localized: "筛选"), style: .standard) {
            Picker("来源", selection: $filter.source) {
                Text("全部来源").tag(nil as String?)
                ForEach(group.sources, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Picker("协议", selection: $filter.transport) {
                Text("全部协议").tag(nil as String?)
                ForEach(group.transports, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Divider()
            Button(String(localized: "清除条件", table: "Nodes")) { clearFilters() }
        }.fixedSize()
        WaylinePicker(title: String(localized: "排序"), selection: $filter.order,
                      choices: MemberFilter.Order.allCases.map { ($0, $0 == .latency && serviceTest != nil
                        ? String(localized: "按响应时间排序", table: "Nodes") : $0.localizedTitle) }, fillsWidth: false)
            .fixedSize()
        WaylineSegments(title: String(localized: "成员布局", table: "Nodes"), values: [false, true], selection: Binding(
            get: { list }, set: { useList in model.settings.updateState { $0.proxyListLayout = useList } }
        ), label: { $0 ? String(localized: "列表") : String(localized: "网格") }) { list in
            Image(systemName: list ? "list.bullet" : "square.grid.2x2.fill").font(theme.fonts.input)
        }.controlSize(.large).frame(width: 94)
        let title = count == group.nodeCount ? String(localized: "延迟测速") : String(localized: "测速 (\(count))", table: "Nodes")
        MemberTestButton(saved: model.targets, current: serviceTest?.run.target, title: title, count: count) {
            start($0, members: members)
        }.disabled(count == 0 || loading || serviceTest?.run.running == true || model.nodes.measuring)
    }

    private func exitService() {
        guard let test = serviceTest else { return }
        test.run.stop(close: true)
        filter = test.original
        serviceTest = nil
    }

    private func start(_ target: ServiceTarget?, members: [ProxyMember]) {
        guard let target else {
            exitService()
            measure(members.compactMap { model.globalID(for: $0) == nil ? nil : $0.node })
            return
        }
        let test: MemberServiceTest
        if let active = serviceTest, active.run.target.id == target.id {
            test = active
        } else {
            test = MemberServiceTest(model: model, target: target, filter: serviceTest?.original ?? filter)
        }
        guard test.measure(members) else {
            notify(test.startFailure, .error)
            return
        }
        serviceTest = test
    }

    private func measure(_ nodes: [ProxyNode]) {
        guard !model.nodes.measuring else { return }
        Task {
            do {
                _ = try await model.nodes.measure(nodes, concurrency: speed.concurrency)
            } catch is CancellationError {} catch { notify(String(localized: "测速未完成，请检查运行状态和节点是否已加载。"), .error) }
        }
    }
}
