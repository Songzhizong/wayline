import SwiftUI
import WaylineDomain
import WaylineApplication

extension PersonalLibrary.Chain.Mode {
    var title: String {
        switch self {
        case .fixed: String(localized: "指定出口", table: "Proxies")
        case .fallback: String(localized: "故障转移")
        case .automatic: String(localized: "自动选择")
        }
    }
}

struct ChainEditor: View {
    @Environment(OverviewModel.self) private var overview
    private typealias Mode = PersonalLibrary.Chain.Mode
    private typealias Hop = PersonalLibrary.Hop
    private enum Scope: Hashable { case all, favorites, personal, source(UUID) }
    private struct Input: Equatable {
        let items: [Subscription]
        let revisions: [UUID: Int]
        let failed: Bool
        let snapshots: [UUID]
        let personal: UUID?
    }
    private struct Choice: Identifiable {
        let id: Hop
        let node: ProxyNode
        var group: ProxyGroup?
        var scope: Scope {
            if let id = id.sourceID { return .source(id) }
            return .personal
        }
    }

    @Environment(\.wayline) private var theme
    let model: PersonalModel
    let chain: PersonalLibrary.Chain?
    let error: String?
    let cancel: () -> Void
    let save: (PersonalLibrary.Chain) -> Void
    @ViewState private var name = ""
    @ViewState private var target = ChainTarget(choice: .global)
    @ViewState private var mode = Mode.fixed
    @ViewState private var relays = [Hop]()
    private var multi: Bool { editingRelay && mode != .fixed }
    private var selected: [Hop] { mode == .fixed ? Array(relays.prefix(1)) : relays }
    private var relay: Hop? { relays.first }
    @ViewState private var exit: Hop?
    @ViewState private var editingRelay = true
    @ViewState private var scopes = Set<Scope>()
    @ViewState private var sourceSelection = SourceSelection<Scope>()
    @ViewState private var favorites = false
    @ViewState private var region = ""
    @ViewState private var showGroups = false
    @ViewState private var ascending: Bool?
    @ViewState private var tests: NodesViewModel?
    @ViewState private var testingSelection = false
    @ViewState private var samples = [Hop: UUID]()
    @Environment(\.dialogHeight) private var dialogHeight
    private var groupsVisible: Bool { editingRelay && mode == .fixed && showGroups }
    private var speed: KernelSettings.SpeedTest {
        var result = overview.settings.settings.kernel.speedTest
        if let address = target.address { result.url = address }
        return result
    }
    @ViewState private var query = ""
    @ViewState private var external = [UUID: [Choice]]()
    @ViewState private var failed = Set<UUID>()
    @ViewState private var loading = true
    @FocusState private var searchFocused: Bool

    private var input: Input {
        Input(items: model.sources?.items ?? [], revisions: model.sources?.revisions ?? [:],
              failed: model.sources?.loadFailed ?? false, snapshots: overview.configurations.map(\.snapshotID),
              personal: model.catalog?.snapshotID)
    }
    private var personal: [Choice] {
        let nodes: [Choice] = model.value.endpoints.compactMap { id in
            guard let catalog = model.catalog, !catalog.missing.contains(id), let node = catalog.byID[id] else { return nil }
            let source = node.source == "我的代理" ? String(localized: "我的代理") : node.source
            return Choice(id: .personal(id), node: ProxyNode(id: node.id, name: node.name, region: node.region,
                                                              source: source, transport: node.transport))
        }
        return nodes + groupChoices(model.groups, source: String(localized: "我的代理"))
    }

    private func groupChoices(_ groups: [ProxyGroup], source: String) -> [Choice] {
        groups.map { group in
            let node = ProxyNode(id: "group:" + group.id, name: group.name, region: "", source: source,
                                 transport: group.mode.localizedTitle)
            return Choice(id: .group(group.id), node: node, group: group)
        }
    }

    private var active: Hop? { editingRelay ? (multi ? nil : relay) : exit }
    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let items = input.items
        let mine = personal
        let choices = mine + items.flatMap { external[$0.id] ?? [] }
        let index = Dictionary(choices.map { ($0.id, $0.node) }, uniquingKeysWith: { first, _ in first })
        let candidates = choices.filter { $0.group == nil || (editingRelay && mode == .fixed) }
        let rows = filtered(candidates)
        let unavailable = excluded
        let valid = exit.flatMap { index[$0] } != nil && selected.count >= (mode == .fixed ? 1 : 2)
            && selected.allSatisfy { index[$0] != nil }
            && Set((selected + [exit].compactMap { $0 }).map(model.value.resolvedHop)).count == selected.count + 1
        FrostDialog(size: .editor, title: chain == nil ? String(localized: "新建代理链", table: "Proxies") : String(localized: "编辑代理链", table: "Proxies"),
                    subtitle: "", symbol: "point.3.connected.trianglepath.dotted", error: error, busy: model.busy,
                    enabled: valid && target.valid && GroupSettings.validName(cleanName) && !SourcePrivacy.sensitive(cleanName),
                    shortcut: .submitAndSave, cancel: cancel, primary: String(localized: "保存"), submit: {
            guard let relay, let exit else { return }
            var value = PersonalLibrary.Chain(id: chain?.id ?? UUID(), name: cleanName, relay: relay, exit: exit)
            value.configure(mode, additional: Array(selected.dropFirst()))
            value.testAddress = target.address
            save(value)
        }) {
            WaylineFormField(title: String(localized: "名称"), inline: true) {
                WaylineTextField(title: String(localized: "名称"), text: $name, prompt: String(localized: "为代理链命名", table: "Proxies"), autofocus: true)
                WaylinePicker(title: String(localized: "最终测速目标", table: "Proxies"), selection: $target.choice, choices: ChainTarget.choices(batch: false),
                              fillsWidth: false, showsTitle: true)
                    .help(String(localized: "通过完整代理链发送 HEAD 请求，计时至首个 HTTP 响应头。", table: "Proxies"))
            }
            if target.choice == .custom { ChainTargetField(target: $target) }
            HStack(spacing: theme.metrics.medium) {
                tile(true, index)
                if mode == .fixed && relay?.groupID == nil {
                    Button {
                        if let relay, let exit {
                            relays = [exit]
                            self.exit = relay
                        }
                    } label: {
                        Image(systemName: "arrow.left.arrow.right").font(theme.fonts.fieldIcon)
                            .foregroundStyle(theme.colors.accent).frame(width: 36, height: 36)
                            .background(theme.materials.dialogField, in: Circle())
                            .overlay(Circle().stroke(theme.materials.dialogBorder))
                    }.buttonStyle(.plain).disabled(relay == nil || exit == nil)
                        .accessibilityLabel(String(localized: "交换顺序", table: "Proxies")).help(String(localized: "交换顺序", table: "Proxies"))
                } else {
                    Image(systemName: "arrow.right").foregroundStyle(theme.colors.accent).frame(width: 36)
                }
                tile(false, index)
            }
            Divider()
            HStack {
                Text(editingRelay ? String(localized: "选择前置中转", table: "Proxies") : String(localized: "选择最终出口", table: "Proxies")).font(theme.fonts.cardTitle)
                Spacer(minLength: 0)
                if editingRelay {
                    WaylineSegments(title: String(localized: "前置中转"), values: Mode.allCases, selection: $mode,
                                    label: { $0.title }) { item in
                        Text(item.title).foregroundStyle(item == mode ? .white : theme.colors.ink)
                            .frame(maxWidth: .infinity, minHeight: 27)
                            .background(item == mode ? theme.colors.accent : .clear,
                                        in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
                    }.frame(width: 300)
                    Spacer(minLength: 0)
                }
                if editingRelay { batchButton(rows.filter { !unavailable.contains(model.value.resolvedHop($0.id)) }) }
            }.lineLimit(1).minimumScaleFactor(0.8)
            WaylineSearchField(title: editingRelay && mode == .fixed
                ? String(localized: "搜索节点、策略组或来源", table: "Proxies")
                : String(localized: "搜索节点名称、地区或来源", table: "Proxies"), query: $query, focus: $searchFocused)
            HStack(spacing: 0) {
                sidebar(candidates, items)
                Divider()
                table(rows, candidates)
                if multi {
                    Divider()
                    selectionPanel(index).frame(width: 240)
                }
            }.frame(height: max(208, theme.metrics.dialogLimit(dialogHeight) - 414 - (target.choice == .custom ? 68 : 0)))
                .background(theme.materials.dialogField)
                .clipShape(RoundedRectangle(cornerRadius: theme.metrics.groupRadius))
                .overlay(RoundedRectangle(cornerRadius: theme.metrics.groupRadius).stroke(theme.materials.dialogBorder))
            if input.failed || !failed.isEmpty { WaylineNotice(String(localized: "部分配置无法读取，请检查配置来源。", table: "Proxies")) }
        }
        .onAppear {
            name = chain?.name ?? ""
            target = ChainTarget(saved: chain?.testAddress)
            mode = chain?.mode ?? .fixed
            relays = chain?.relays ?? []
            exit = chain?.exit
            showGroups = relay?.groupID != nil
        }
        .task(id: input) { resetSamples(); await load(input) }
        .onChange(of: mode) {
            if mode == .fixed && testingSelection { tests?.cancelBatch() }
            if mode != .fixed { relays.removeAll { $0.groupID != nil } }
            else { showGroups = relay?.groupID != nil }
        }
        .onChange(of: exit) { resetSamples() }
        .onChange(of: speed.effectiveURL) { resetSamples() }
        .onDisappear { tests?.cancelBatch() }
    }

    private var summary: String {
        let sources = Set(relays.compactMap { hop -> UUID? in
            if case .node(let id, _) = model.value.resolvedHop(hop) { return id }
            return nil
        })
        let subscriptions = input.items.filter { !$0.isLocal && sources.contains($0.id) }.count
        if subscriptions == 0 { return String(localized: "\(relays.count) 个节点", table: "Proxies") }
        return String(localized: "\(relays.count) 个节点 · \(subscriptions) 个订阅", table: "Proxies")
    }

    private var excluded: Set<Hop> {
        Set((editingRelay ? [exit].compactMap { $0 } : selected).map(model.value.resolvedHop))
    }

    private func resetSamples() {
        tests?.cancelBatch()
        tests = nil
        samples = [:]
    }

    private func sampleID(_ hop: Hop) -> String? {
        samples[model.value.resolvedHop(hop)].map(PersonalLibrary.key)
    }

    private func measure(_ hops: [Hop], selected: Bool = false) {
        guard let exit, target.valid, tests?.measuring != true, !hops.isEmpty else { return }
        let session = tests ?? overview.nodes.groupMeasurements()
        var drafts = [PersonalLibrary.Chain]()
        var seen = Set<Hop>()
        for hop in hops {
            let key = model.value.resolvedHop(hop)
            guard key != model.value.resolvedHop(exit), seen.insert(key).inserted else { continue }
            let id = samples[key] ?? UUID()
            samples[key] = id
            drafts.append(.init(id: id, name: id.uuidString, relay: hop, exit: exit))
        }
        let nodes = drafts.map { ProxyNode(id: PersonalLibrary.key($0.id), name: $0.name, region: "", source: "", transport: "") }
        if let prepare = overview.nodes.prepareChains {
            session.prepare = { [drafts] nodes, speed in try await prepare(nodes, speed, drafts) }
        }
        tests = session
        testingSelection = selected
        let test = speed
        Task {
            guard tests === session else { return }
            _ = try? await session.measure(nodes, concurrency: test.concurrencyLimit, test: test)
        }
    }

    private var canMeasure: Bool { exit != nil && target.valid && tests?.measuring != true }

    private func stop(_ session: NodesViewModel) -> some View {
        Button { session.cancelBatch() } label: {
            Label(String(localized: "停止") + " \(session.total - session.pending.count)/\(session.total)", systemImage: "stop.fill")
        }.buttonStyle(.waylineGhost)
    }

    @ViewBuilder private func batchButton(_ rows: [Choice]) -> some View {
        if let tests, tests.measuring, !testingSelection {
            stop(tests)
        } else {
            let fresh = rows.filter { !tested($0.id) }
            let retry = rows.filter { row in
                guard let id = sampleID(row.id) else { return false }
                return tests?.needsRetry(id) == true
            }
            HStack(spacing: 2) {
                Button(String(localized: "测速当前列表", table: "Proxies"), systemImage: "speedometer") {
                    measure(rows.map(\.id))
                }.buttonStyle(.waylinePrimary)
                Menu {
                    Button(String(localized: "仅测未测速节点", table: "Proxies")) { measure(fresh.map(\.id)) }.disabled(fresh.isEmpty)
                    Button(String(localized: "重测失败节点")) { measure(retry.map(\.id)) }.disabled(retry.isEmpty)
                } label: { Image(systemName: "chevron.down") }
                    .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.waylinePrimary)
                    .accessibilityLabel("更多操作")
            }.disabled(!canMeasure || rows.isEmpty)
            .help(String(localized: "通过最终出口测试完整链路，请先选择最终出口。", table: "Proxies"))
        }
    }

    private func tested(_ hop: Hop) -> Bool {
        guard let id = sampleID(hop) else { return previous(hop) != nil }
        return tests?.tested.contains(id) == true
    }

    private func previous(_ hop: Hop) -> Int? {
        guard let chain, chain.exit == exit, chain.mode != .fixed,
              let sample = overview.nodes.chainResults[PersonalLibrary.key(chain.id)],
              sample.address == speed.effectiveURL else { return nil }
        switch hop {
        case .personal(let id): return sample.result.responses[PersonalLibrary.key(id)]
        case .node(let source, let name):
            guard let id = overview.configurations.first(where: { $0.id == source })?.node(named: name)?.id else { return nil }
            return sample.result.responses[id]
        case .group: return nil
        }
    }

    private func milliseconds(_ hop: Hop) -> Int? {
        if let id = sampleID(hop), let tests, tests.tested.contains(id) { return tests.sortingDelays[id] }
        return previous(hop)
    }

    @ViewBuilder private func delay(_ hop: Hop) -> some View {
        Button { measure([hop]) } label: {
            if let id = sampleID(hop), let tests, tests.tested.contains(id) || tests.pending.contains(id) {
                MemberDelay(text: tests.delayText(id), level: tests.latencyLevel(id, speed: speed), compact: true, inline: true)
            } else if let ms = previous(hop) {
                MemberDelay(text: "\(ms) ms", level: speed.latencyLevel(milliseconds: ms), compact: true, inline: true)
            } else {
                Text("测速", tableName: "DNS").foregroundStyle(theme.colors.accent)
            }
        }.buttonStyle(.plain).disabled(!canMeasure)
    }

    private func selectionPanel(_ index: [Hop: ProxyNode]) -> some View {
        let ordered = mode == .fallback
        let names = relays.compactMap { index[$0]?.name }
        let duplicateNames = Set(Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }.keys)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(ordered ? String(localized: "中转优先级", table: "Proxies") : String(localized: "已选中转", table: "Proxies"))
                    .font(theme.fonts.label)
                WaylineCountBadge(relays.count)
                Spacer(minLength: 0)
                if let tests, tests.measuring, testingSelection {
                    stop(tests)
                } else {
                    let available = relays.filter { index[$0] != nil }
                    Button(String(localized: "测速已选", table: "Proxies"), systemImage: "bolt.fill") {
                        measure(available, selected: true)
                    }.buttonStyle(.waylineGhost).controlSize(.small).disabled(!canMeasure || available.isEmpty)
                }
            }.lineLimit(1).minimumScaleFactor(0.75).padding(.horizontal, 8).padding(.top, 9)
            Text(ordered ? String(localized: "拖动排序，优先使用靠前的可用链路", table: "Proxies")
                         : String(localized: "按完整链路延迟自动选择，显示上次手动测速结果", table: "Proxies"))
                .font(theme.fonts.caption).foregroundStyle(theme.colors.muted).padding(.horizontal, 12)
                .fixedSize(horizontal: false, vertical: true)
            if relays.isEmpty {
                WaylineEmptyState(title: String(localized: "请勾选至少两个中转节点", table: "Proxies"), size: .compact)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(Array(relays.enumerated()), id: \.element) { i, hop in
                        selectedRow(i, hop, index[hop], duplicateNames)
                            .waylineScrollContent()
                            .listRowInsets(EdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 2))
                            .listRowSeparator(.hidden)
                            .moveDisabled(!ordered)
                            .contextMenu {
                                if ordered {
                                    Button("上移") { relays.swapAt(i, i - 1) }.disabled(i == 0)
                                    Button("下移") { relays.swapAt(i, i + 1) }.disabled(i + 1 == relays.count)
                                }
                                Button("移除") { relays.removeAll { $0 == hop } }
                            }
                    }.onMove { offsets, destination in
                        if ordered { relays.move(fromOffsets: offsets, toOffset: destination) }
                    }
                }.waylineNativeList()
                if relays.count == 1 {
                    Text("请勾选至少两个中转节点", tableName: "Proxies").font(theme.fonts.caption)
                        .foregroundStyle(theme.colors.muted).padding(.horizontal, 12).padding(.bottom, 6)
                }
            }
        }.frame(maxHeight: .infinity, alignment: .top)
    }

    private func selectedRow(_ i: Int, _ hop: Hop, _ choice: ProxyNode?, _ duplicateNames: Set<String>) -> some View {
        let node = choice ?? model.catalog?.endpoint(hop)
        let name = node?.name ?? String(localized: "引用失效")
        return HStack(spacing: 6) {
            if mode == .fallback {
                VStack(spacing: 2) {
                    ForEach(0..<3) { _ in
                        HStack(spacing: 2) {
                            Circle().frame(width: 3, height: 3)
                            Circle().frame(width: 3, height: 3)
                        }
                    }
                }.foregroundStyle(theme.colors.muted).accessibilityHidden(true)
                Text(verbatim: String(i + 1)).monospacedDigit()
            }
            ServerRegionIcon(region: node.map(model.region) ?? .unknown, size: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: MemberIdentity.displayName(name)).font(theme.fonts.label)
                if let choice {
                    if duplicateNames.contains(name) {
                        Text(verbatim: choice.source).foregroundStyle(theme.colors.muted)
                    }
                } else {
                    Text(loading ? String(localized: "正在检查…", table: "Proxies") : String(localized: "引用失效"))
                        .foregroundStyle(theme.colors.warning)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if choice != nil { delay(hop) }
            Button { relays.removeAll { $0 == hop } } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.waylineIcon).controlSize(.small).accessibilityLabel(String(localized: "移除\(name)"))
        }.lineLimit(1).font(theme.fonts.caption).padding(.vertical, 4).padding(.horizontal, 6)
            .contentShape(Rectangle()).help(name + " · " + (node?.source ?? ""))
    }

    private func load(_ snapshot: Input) async {
        external = [:]
        failed = []
        loading = true
        scopes.formIntersection([.personal] + snapshot.items.map { .source($0.id) })
        guard let store = model.sources, !snapshot.failed else { loading = false; return }
        for item in snapshot.items {
            let catalog = try? await store.catalog(for: item)
            guard !Task.isCancelled else { return }
            guard let catalog, !catalog.blocked else { failed.insert(item.id); continue }
            let all = overview.configurations
            let personal = model.catalog
            let groups = await Task.detached { catalog.preview(in: all, personal: personal).groups }.value
            guard !Task.isCancelled else { return }
            external[item.id] = catalog.nodes.map { Choice(id: .node(item.id, $0.name), node: $0) }
                + groupChoices(groups, source: store.displayLabel(for: item))
        }
        loading = false
    }

    private func activate(_ first: Bool) {
        if !first { tests?.cancelBatch() }
        editingRelay = first
        scopes.removeAll()
        favorites = false
        region = ""
        query = ""
        searchFocused = true
    }

    private func tile(_ first: Bool, _ index: [Hop: ProxyNode]) -> some View {
        let selected = first == editingRelay
        let hop = first ? relay : exit
        let choice = hop.flatMap { index[$0] }
        let node = choice ?? hop.flatMap { model.catalog?.endpoint($0) }
        let shape = RoundedRectangle(cornerRadius: theme.metrics.groupRadius)
        return Button { activate(first) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(first ? String(localized: "前置中转") : String(localized: "最终出口")).font(theme.fonts.label)
                    .foregroundStyle(selected ? theme.colors.accent : theme.colors.muted)
                HStack(spacing: theme.metrics.medium) {
                    if first && mode != .fixed {
                        ChainRelayIcon(regions: relays.prefix(2).map { hop in
                            (index[hop] ?? model.catalog?.endpoint(hop)).map(model.region) ?? .unknown
                        }, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.title).font(theme.fonts.cardTitle)
                            Text(summary).foregroundStyle(theme.colors.muted)
                        }
                    } else {
                        if hop?.groupID != nil {
                            RoutingGlyph.group.icon(30)
                        } else {
                            ServerRegionIcon(region: node.map(model.region) ?? .unknown, size: 36)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: node.map { hop?.groupID != nil ? $0.name : MemberIdentity.displayName($0.name) } ?? String(localized: "选择节点", table: "Proxies")).font(theme.fonts.cardTitle)
                            if choice == nil && hop != nil {
                                Text(loading ? String(localized: "正在检查…", table: "Proxies") : String(localized: "引用失效，请重新选择", table: "Proxies")).foregroundStyle(theme.colors.warning)
                            } else {
                                Text(node.map { hop?.groupID == nil ? $0.source : $0.source + " · " + $0.transport } ?? String(localized: "从下方列表选择", table: "Proxies")).foregroundStyle(theme.colors.muted)
                            }
                        }
                    }
                }
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                .background(theme.materials.dialogField, in: shape)
                .background(theme.colors.accent.opacity(selected ? 0.18 : 0), in: shape)
                .overlay(shape.stroke(selected ? theme.colors.accent : theme.materials.dialogBorder, lineWidth: selected ? 1.5 : 1))
                .contentShape(shape)
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sidebar(_ choices: [Choice], _ items: [Subscription]) -> some View {
        let counts = Dictionary(grouping: choices, by: \.scope).mapValues(\.count)
        let saved = overview.nodes.favorites
        return WaylineScrollView {
            VStack(alignment: .leading, spacing: 3) {
                sourceButton(.favorites, String(localized: "我的收藏", table: "DNS"), .system("star"), choices.filter { saved.contains($0.node.id) }.count)
                Divider().padding(.vertical, 4)
                Text("来源").font(theme.fonts.caption).foregroundStyle(theme.colors.muted).padding(.leading, 8)
                sourceButton(.all, String(localized: "全部来源"), .globe, choices.count)
                sourceButton(.personal, String(localized: "我的代理"), .system("person"), counts[.personal] ?? 0)
                ForEach(items) { item in
                    sourceButton(.source(item.id), model.sources?.displayLabel(for: item) ?? item.name,
                                 .system(item.isLocal ? "laptopcomputer" : "folder"), counts[.source(item.id)] ?? 0)
                }
            }.padding(7)
        }.frame(width: multi ? 152 : 176).background(theme.colors.group)
    }

    private func sourceButton(_ key: Scope, _ label: String, _ icon: RoutingGlyph, _ count: Int) -> some View {
        let selected = key == .favorites ? favorites : key == .all ? scopes.isEmpty : scopes.contains(key)
        return Button {
            switch key {
            case .favorites: favorites.toggle()
            default:
                let order = [Scope.personal] + input.items.map { Scope.source($0.id) }
                sourceSelection.select(key == .all ? nil : key, in: order, selection: &scopes)
            }
        } label: {
            HStack(spacing: 6) {
                icon.icon(18).frame(width: 18)
                Text(label).lineLimit(1)
                Spacer(minLength: 0)
                Text(verbatim: String(count)).font(theme.fonts.caption)
            }.padding(.horizontal, 8).frame(height: 30).contentShape(Rectangle())
                .foregroundStyle(selected ? Color.white : theme.colors.ink)
                .background(selected ? theme.colors.accent : .clear, in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
        }.buttonStyle(.waylineRow).help(label).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func filtered(_ candidates: [Choice]) -> [Choice] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = overview.nodes.favorites
        let rows = candidates.filter { item in
            guard groupsVisible == (item.group != nil), scopes.isEmpty || scopes.contains(item.scope),
                  !favorites || saved.contains(item.node.id) else { return false }
            if region.isEmpty && term.isEmpty { return true }
            let place = item.group == nil ? model.region(item.node).regionLabel : ""
            return (groupsVisible || region.isEmpty || place == region) &&
                (term.isEmpty || [item.node.name, item.node.source, place].contains { $0.localizedCaseInsensitiveContains(term) })
        }
        guard editingRelay, let ascending else { return rows }
        return rows.sorted {
            let left = milliseconds($0.id), right = milliseconds($1.id)
            guard let left, let right else { return left != nil }
            return ascending ? left < right : left > right
        }
    }

    private func typeLabel(_ group: Bool) -> String {
        group ? String(localized: "策略组") : String(localized: "代理节点", table: "DNS")
    }

    private func filters(_ candidates: [Choice], count: Int) -> some View {
        HStack {
            if editingRelay && mode == .fixed {
                WaylineSegments(title: String(localized: "出口类型", table: "DNS"), values: [false, true],
                                selection: $showGroups, label: typeLabel) { Text(typeLabel($0)) }
                    .frame(width: 190)
            } else { Text("候选节点", tableName: "Proxies").font(theme.fonts.label) }
            Spacer(minLength: 0)
            if !groupsVisible {
                let regions = Set(candidates.filter { $0.group == nil }.map { model.region($0.node).regionLabel }).sorted()
                let all = String(localized: "全部地区", table: "DNS")
                WaylinePicker(title: all, selection: $region, choices: [("", all)] + regions.map { ($0, $0) },
                              fillsWidth: false).controlSize(.small)
            }
            Text(verbatim: String(count)).monospacedDigit().foregroundStyle(theme.colors.muted)
        }.lineLimit(1).padding(6)
    }

    private func selectVisible(_ rows: [Choice], excluding unavailable: Set<Hop>, selected: Set<Hop>) -> some View {
        let available = rows.map(\.id).filter { !unavailable.contains(model.value.resolvedHop($0)) }
        let keys = Set(available.map(model.value.resolvedHop))
        let all = !keys.isEmpty && keys.isSubset(of: selected)
        let symbol = all ? "checkmark.square.fill" : keys.isDisjoint(with: selected) ? "square" : "minus.square.fill"
        return Button {
            if all {
                relays.removeAll { keys.contains(model.value.resolvedHop($0)) }
            } else {
                var seen = selected
                relays += available.filter { seen.insert(model.value.resolvedHop($0)).inserted }
            }
        } label: {
            Image(systemName: symbol).font(.system(size: 15)).frame(width: 16)
                .foregroundStyle(keys.isDisjoint(with: selected) ? theme.colors.muted : theme.colors.accent)
        }.buttonStyle(.plain).disabled(keys.isEmpty)
            .accessibilityLabel(String(localized: "全选当前结果", table: "Proxies"))
            .help(String(localized: "全选当前结果", table: "Proxies"))
            .accessibilityAddTraits(all ? .isSelected : [])
    }

    private func table(_ rows: [Choice], _ candidates: [Choice]) -> some View {
        let unavailable = excluded
        let picked = Set(selected)
        let resolved = Set(selected.map(model.value.resolvedHop))
        return VStack(spacing: 0) {
            filters(candidates, count: rows.count)
            WaylineTableHeader(density: .compact) {
                HStack(spacing: 5) {
                    if multi { selectVisible(rows, excluding: unavailable, selected: resolved) }
                    Text(groupsVisible ? String(localized: "策略组名称", table: "Subscriptions") : String(localized: "节点名称"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    metadata(nil)
                    if editingRelay {
                        Button {
                            ascending = ascending.map { !$0 } ?? true
                        } label: {
                            HStack(spacing: 2) {
                                Text("链路延迟", tableName: "Proxies").lineLimit(1).minimumScaleFactor(0.8)
                                Image(systemName: ascending.map { $0 ? "arrow.up" : "arrow.down" } ?? "arrow.up.arrow.down")
                            }.font(theme.fonts.caption).minimumScaleFactor(0.78)
                        }.buttonStyle(.plain).frame(width: 94, alignment: .trailing)
                    }
                }.padding(.horizontal, 6)
            }
            if rows.isEmpty && loading {
                WaylineLoadingState(String(localized: "正在加载节点…", table: "Proxies"), delayed: true)
            } else if rows.isEmpty {
                WaylineEmptyState(title: String(localized: "没有匹配的出口"), size: .compact,
                                  reset: .init(searchOnly: false) {
                    query = ""; scopes.removeAll(); favorites = false; region = ""
                }).frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    WaylineScrollView(parentInset: 5) {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in
                                let id = model.value.resolvedHop(row.id)
                                let alias = multi && resolved.contains(id) && !picked.contains(row.id)
                                let checked = multi ? picked.contains(row.id) : row.id == active
                                candidate(row, checked: checked || alias, disabled: unavailable.contains(id) || alias)
                                    .waylineListRow(.compact, selected: checked, separator: row.id != rows.last?.id, radius: theme.metrics.iconRadius)
                                    .id(row.id)
                            }
                        }
                    }
                    .onChange(of: active, initial: true) { _, id in
                        if let id { reader.scrollTo(id, anchor: .center) }
                    }
                    .onChange(of: loading) {
                        if !loading, let focus = multi ? relay : active { reader.scrollTo(focus, anchor: .center) }
                    }
                    .id(scopes)
                }
            }
        }.padding(.horizontal, 5)
    }

    @ViewBuilder private func metadata(_ row: Choice?) -> some View {
        if groupsVisible {
            Text(row?.group?.mode.localizedTitle ?? String(localized: "策略类型", table: "Subscriptions")).frame(width: 124, alignment: .leading)
            Text(row?.group.map { String($0.members.count) } ?? String(localized: "成员数", table: "DNS")).frame(width: 66)
        } else {
            Text(row?.node.source ?? String(localized: "来源")).frame(width: multi ? 78 : 115, alignment: .leading)
            if !multi { Text(row?.node.transport.uppercased() ?? String(localized: "协议")).frame(width: 72, alignment: .leading) }
        }
    }

    private func choose(_ id: Hop) {
        if multi {
            if relays.contains(id) { relays.removeAll { $0 == id } }
            else { relays.append(id) }
        } else if editingRelay {
            relays = [id]
            if exit == nil { activate(false) }
        } else { exit = id }
    }

    private func candidate(_ row: Choice, checked: Bool, disabled: Bool) -> some View {
        HStack(spacing: 5) {
            Button { choose(row.id) } label: {
                HStack(spacing: 5) {
                    Image(systemName: multi ? (checked ? "checkmark.square.fill" : "square") : "checkmark")
                        .font(.system(size: 15)).foregroundStyle(checked ? theme.colors.accent : theme.colors.muted)
                        .opacity(checked || multi ? 1 : 0).frame(width: 16)
                    if let group = row.group {
                        RoutingGlyph.group.icon(18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: group.name).font(theme.fonts.label)
                            Text(groupDetail(group, source: row.node.source)).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ServerRegionIcon(region: model.region(row.node), size: 21)
                        Text(verbatim: MemberIdentity.displayName(row.node.name)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    metadata(row)
                }.frame(height: groupsVisible ? 46 : 30).contentShape(Rectangle())
            }.buttonStyle(.waylineRow).accessibilityAddTraits(checked ? .isSelected : [])
            if editingRelay {
                Group {
                    if disabled { Text("—") } else { delay(row.id) }
                }.frame(width: 94, alignment: .trailing)
            }
        }.padding(.horizontal, 6).lineLimit(1).disabled(disabled)
            .help(row.node.name + " · " + row.node.source)
    }

    private func groupDetail(_ group: ProxyGroup, source: String) -> String {
        guard group.mode == .select, let member = overview.proxies.selected(group) else { return source }
        return source + " · " + String(localized: "当前：\(group.displayName(member))", table: "DNS")
    }
}
