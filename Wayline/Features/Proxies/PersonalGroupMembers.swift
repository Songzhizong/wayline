import SwiftUI
import WaylineDomain
import WaylineApplication

struct PersonalGroupMembers: View {
    private typealias Reference = PersonalLibrary.GroupNode
    private enum Origin: Hashable { case all, mine, builtin, source(UUID) }
    private enum Sort { case original, fastest, slowest, name }
    private enum Kind: Hashable { case all, node, chain, group, builtin }
    @Environment(OverviewModel.self) private var overview
    @ViewState private var tests: NodesViewModel?
    @ViewState private var testingSelection = false
    @ViewState private var sort = Sort.original
    @ViewState private var onlyAvailable = false
    @ViewState private var kind = Kind.all
    @ViewState private var region = ""
    @ViewState private var limit = ""
    @ViewState private var byTime = false
    @ViewState private var choosingLimit = false

    private struct Input: Equatable {
        let items: [Subscription]
        let revisions: [UUID: Int]
        let failed: Bool
    }

    private struct Choice: Identifiable {
        let id: String
        let name: String
        let detail: String
        var node: ProxyNode?
        var reference: Reference?
        var sourceRegion: ServerRegion?
        var symbol = "square.3.layers.3d"
        var adapterOverride: String?

        var kind: Kind {
            if node != nil { return adapterOverride == "reference" ? .chain : .node }
            return adapterOverride == nil ? .builtin : .group
        }
        var origin: Origin {
            if let reference { return .source(reference.source) }
            return kind == .builtin ? .builtin : .mine
        }

        var adapter: String { adapterOverride ?? node?.transport ?? id }
    }

    @Environment(\.wayline) private var theme
    let model: PersonalModel
    let tab: PersonalGroupTab
    let excluded: Set<String>
    let sources: [UUID]
    let followGlobal: Bool
    @Binding var values: [String:String]
    @Binding var draft: GroupDraft
    @Binding var references: [String:PersonalLibrary.GroupNode]
    @ViewState private var origin = Origin.all
    @ViewState private var query = ""
    @ViewState private var selectedPane = false
    @ViewState private var external = [UUID:[Choice]]()
    @ViewState private var loading = true
    @FocusState private var focused: Bool

    private var input: Input {
        Input(items: model.sources?.items ?? [], revisions: model.sources?.revisions ?? [:],
              failed: model.sources?.loadFailed ?? false)
    }

    private var personal: [Choice] {
        guard let catalog = model.catalog else { return [] }
        let mine = String(localized: "我的代理") + " · "
        let servers = catalog.servers.map {
            Choice(id: $0.name, name: $0.name, detail: mine + $0.transport.uppercased(), node: $0)
        }
        let chains = catalog.chains.map {
            Choice(id: $0.name, name: $0.name, detail: mine + String(localized: "代理链"), node: $0, adapterOverride: "reference")
        }
        let groups = catalog.groups.map {
            Choice(id: $0.name, name: $0.name, detail: mine + String(localized: "策略组"), adapterOverride: $0.mode.adapterType)
        }
        return (servers + chains + groups).filter { !excluded.contains($0.id) && $0.id != values["name"] }
    }

    private var builtins: [Choice] {
        [Choice(id: "DIRECT", name: String(localized: "直连"), detail: "DIRECT", symbol: "arrow.up.right"),
         Choice(id: "REJECT", name: String(localized: "拒绝"), detail: "REJECT", symbol: "nosign")]
    }

    private func load(_ snapshot: Input) async {
        loading = true
        external = [:]
        if case .source(let id) = origin, !snapshot.items.contains(where: { $0.id == id }) { origin = .all }
        guard let store = model.sources, !snapshot.failed else { loading = false; return }
        for item in snapshot.items {
            let catalog = try? await store.catalog(for: item)
            guard !Task.isCancelled else { return }
            guard let catalog, !catalog.blocked else { continue }
            let label = store.displayLabel(for: item)
            external[item.id] = catalog.nodes.map { node in
                let ref = Reference(source: item.id, original: node.name)
                return Choice(id: ref.key, name: node.name, detail: label + " · " + node.transport.uppercased(),
                              node: node, reference: ref, sourceRegion: .identify(name: node.name))
            }
        }
        loading = false
    }

    // An existing personal alias and a direct pick can refer to the same source node.
    private var selectedKeys: [String:String] {
        var keys = Dictionary(uniqueKeysWithValues: draft.selected.map { ($0, $0) })
        for link in model.value.links {
            let key = Reference(source: link.source, original: link.original).key
            if draft.selected.contains(key) { keys[link.name] = key }
            if draft.selected.contains(link.name) { keys[key] = link.name }
        }
        return keys
    }

    private func dynamic(_ mine: [Choice], selected: [String:String]) -> [Choice]? {
        guard GroupSettings.includes("include-all-proxies", values) else { return [] }
        let matches = GroupSettings.nodeFilter(values)
        let pool = sources.isEmpty ? mine : sources.flatMap { external[$0] ?? [] }
        var result = [Choice]()
        for item in pool where selected[item.id] == nil {
            guard let node = item.node, !model.unresolved(node) else { continue }
            guard let accepted = matches(node.name, item.adapter) else { return nil }
            if accepted { result.append(item) }
        }
        return result
    }

    private func summary(_ lookup: [String:Choice], extra: [Choice]?) -> String {
        if loading { return String(localized: "正在加载节点…", table: "Proxies") }
        let unknown = String(localized: "暂时无法预览成员数量", table: "Proxies")
        guard let extra else { return unknown }
        if GroupSettings.includes("include-all-proxies", values), sources.contains(where: { external[$0] == nil }) {
            return String(localized: "部分来源不可用", table: "Proxies")
        }
        // Inclusion filters only apply to dynamic members. Exclusions apply to both.
        var explicit = values
        explicit["filter"] = ""
        let matches = GroupSettings.nodeFilter(explicit)
        var count = extra.count
        for key in draft.selected {
            guard let item = lookup[key], item.node.map(model.unresolved) != true,
                  let accepted = matches(item.reference?.original ?? key, item.adapter) else { return unknown }
            if accepted { count += 1 }
        }
        return String(localized: "筛选后共 \(count) 个成员", table: "Proxies")
    }

    var body: some View {
        let snapshot = input
        VStack(alignment: .leading, spacing: 0) {
            if tab != .yaml {
                let mine = personal
                let keys = selectedKeys
                let extra = dynamic(mine, selected: keys)
                let all = snapshot.items.flatMap { external[$0.id] ?? [] } + mine + builtins
                let lookup = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                if tab == .settings {
                    Label(summary(lookup, extra: extra), systemImage: "line.3.horizontal.decrease.circle")
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    panels(snapshot, all: all, keys: keys, lookup: lookup, extra: extra ?? [])
                }
            }
        }
        .task(id: snapshot) { await load(snapshot) }
        .onChange(of: speed.effectiveURL) { resetTests() }
        .onChange(of: overview.generation) { resetTests() }
        .onChange(of: snapshot) { resetTests() }
        .onDisappear { resetTests() }
    }

    private var speed: KernelSettings.SpeedTest {
        var result = overview.settings.settings.kernel.speedTest
        if let url = values["url"], !url.isEmpty { result.url = url }
        else if !followGlobal { result.url = "" }
        return result
    }

    private func resetTests() {
        tests?.cancelBatch()
        tests = nil
        onlyAvailable = false
    }

    private func location(_ item: Choice) -> ServerRegion {
        guard let node = item.node else { return .unknown }
        return item.sourceRegion ?? model.memberRegion(node) ?? .unknown
    }

    private func latency(_ item: Choice) -> Int? {
        guard let id = item.node?.id else { return nil }
        return tests?.sortingDelays[id]
    }

    private func ordered(_ choices: [Choice], by order: Sort) -> [Choice] {
        if order == .original { return choices }
        if order == .name { return choices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
        return choices.sorted {
            guard let left = latency($0) else { return false }
            guard let right = latency($1) else { return true }
            return order == .fastest ? left < right : left > right
        }
    }

    private func panels(_ snapshot: Input, all: [Choice], keys: [String:String],
                        lookup: [String:Choice], extra: [Choice]) -> some View {
        let regions = Set(all.compactMap { $0.node == nil ? nil : location($0).regionLabel }).sorted()
        let matches = ordered(all.filter { item in
            guard origin == .all || origin == item.origin, kind == .all || kind == item.kind,
                  !onlyAvailable || latency(item) != nil else { return false }
            if region.isEmpty && query.isEmpty { return true }
            let place = location(item).regionLabel
            return (region.isEmpty || (item.node != nil && region == place)) &&
                (query.isEmpty || [item.name, item.detail, place].contains { $0.localizedStandardContains(query) })
        }, by: sort)
        return GeometryReader { frame in
            let narrow = frame.size.width < 710
            VStack(spacing: theme.metrics.small) {
                if narrow {
                    WaylineSegments(title: String(localized: "策略成员", table: "Subscriptions"),
                                    values: [false, true], selection: $selectedPane) {
                        $0 ? String(localized: "已选成员（\(draft.members.count + extra.count)）", table: "Proxies") : String(localized: "选择成员", table: "Proxies")
                    }.controlSize(.small)
                }
                HStack(alignment: .top, spacing: theme.metrics.large) {
                    if !narrow || !selectedPane { available(snapshot.items, matches, keys, regions) }
                    if !narrow || selectedPane {
                        selected(lookup, extra).frame(width: narrow ? nil : (frame.size.width - theme.metrics.large) * 0.45)
                    }
                }
                if frame.size.height > 310 || selectedPane {
                    Label(hint, systemImage: "info.circle")
                        .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(theme.metrics.small)
                        .waylineCardSurface(.dialogList)
                }
            }
        }
        .background {
            Button(String(localized: "搜索成员", table: "Proxies")) {
                selectedPane = false
                Task { @MainActor in focused = true }
            }.keyboardShortcut("f").hidden()
        }
    }

    private func measure(_ nodes: [ProxyNode], selected: Bool) {
        let session = tests ?? overview.nodes.groupMeasurements()
        guard !session.measuring, !nodes.isEmpty else { return }
        tests = session
        testingSelection = selected
        let target = speed
        Task {
            guard tests === session else { return }
            _ = try? await session.measure(nodes, concurrency: target.concurrencyLimit,
                                           chainOverride: target.effectiveURL, test: target)
            if tests === session, !selected, !session.delays.isEmpty { sort = .fastest }
        }
    }

    @ViewBuilder private func testButton(_ items: [Choice], selected: Bool) -> some View {
        let nodes = items.compactMap(\.node).filter { !model.unresolved($0) }
        let title = selected ? String(localized: "测速") : String(localized: "测速当前列表", table: "Proxies")
        if let tests, tests.measuring, selected == testingSelection {
            Button { tests.cancelBatch() } label: {
                Label(String(localized: "停止") + " \(tests.total - tests.pending.count)/\(tests.total)", systemImage: "stop.fill")
            }.buttonStyle(.waylineGhost).controlSize(.small)
        } else {
            HStack(spacing: 1) {
                Button { measure(nodes, selected: selected) } label: {
                    Label(title, systemImage: "bolt.fill")
                }.buttonStyle(.waylineGhost).controlSize(.small)
                if !selected {
                    Menu {
                        let fresh = nodes.filter { tests?.tested.contains($0.id) != true }
                        let retry = nodes.filter { tests?.tested.contains($0.id) == true && tests?.delays[$0.id] == nil }
                        Button(String(localized: "仅测未测速节点", table: "Proxies")) { measure(fresh, selected: false) }.disabled(fresh.isEmpty)
                        Button(String(localized: "重测失败节点")) { measure(retry, selected: false) }.disabled(retry.isEmpty)
                    } label: { Image(systemName: "chevron.down") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
            }
            .disabled(nodes.isEmpty || tests?.measuring == true || !ServiceTarget(title, speed.effectiveURL).valid)
            .help(String(localized: "仅检测节点和代理链，按响应时间排序。", table: "Proxies"))
        }
    }

    private func filters(_ items: [Subscription], _ regions: [String]) -> some View {
        let all = String(localized: "全部来源", table: "Proxies")
        let types = String(localized: "全部类型", table: "Proxies")
        let places = String(localized: "全部地区", table: "Proxies")
        var choices: [(Origin, String)] = [(.all, all), (.mine, String(localized: "我的代理"))]
        choices += items.map { (.source($0.id), model.sources?.displayLabel(for: $0) ?? $0.name) }
        choices.append((.builtin, String(localized: "内置出口")))
        return HStack(spacing: theme.metrics.small) {
            WaylinePicker(title: all, selection: $origin, choices: choices)
            WaylinePicker(title: types, selection: $kind, choices: [
                (.all, types), (.node, String(localized: "代理节点", table: "Proxies")),
                (.chain, String(localized: "代理链")), (.group, String(localized: "策略组")),
                (.builtin, String(localized: "内置出口"))])
            WaylinePicker(title: places, selection: $region, choices: [("", places)] + regions.map { ($0, $0) })
        }
    }

    private func quickSelect(_ matches: [Choice]) -> some View {
        let aliases = linkKeys
        var seen = Set<String>()
        let responsive = matches.filter { latency($0) != nil }
        let ranked = (sort == .fastest ? responsive : ordered(responsive, by: .fastest))
            .filter { seen.insert(aliases[$0.id] ?? $0.id).inserted }
        let custom = byTime ? String(localized: "最大延迟（毫秒）", table: "Proxies") : String(localized: "选择数量", table: "Proxies")
        return Menu(String(localized: "快速选择", table: "Proxies")) {
            Button(String(localized: "全选当前结果", table: "Proxies")) { add(matches) }
            Divider()
            Group {
                Button(String(localized: "选择全部可用节点", table: "Proxies")) { add(ranked) }
                ForEach([5, 10, 20], id: \.self) { count in
                    Button(String(localized: "选择最快的 \(count) 个", table: "Proxies")) { add(Array(ranked.prefix(count))) }
                }
                Button(String(localized: "自定义数量…", table: "Proxies")) { limit = ""; byTime = false; choosingLimit = true }
                Button(String(localized: "按延迟选择…", table: "Proxies")) { limit = ""; byTime = true; choosingLimit = true }
            }.disabled(ranked.isEmpty || tests?.measuring == true)
        }.menuStyle(.borderlessButton).fixedSize()
        .popover(isPresented: $choosingLimit) {
            VStack {
                DialogField(title: custom, text: $limit, autofocus: true, numeric: true)
                Button(String(localized: "添加")) {
                    guard let n = Int(limit), n > 0 else { return }
                    add(byTime ? ranked.filter { (latency($0) ?? .max) <= n } : Array(ranked.prefix(n)))
                    choosingLimit = false
                }.disabled((Int(limit) ?? 0) <= 0).keyboardShortcut(.defaultAction)
            }.padding().frame(width: 210)
        }
    }

    private func toolbar(_ matches: [Choice]) -> some View {
        HStack {
            WaylinePicker(title: String(localized: "排序", table: "Proxies"), selection: $sort, choices: [
                (.original, String(localized: "默认排序", table: "Proxies")),
                (.fastest, String(localized: "延迟升序", table: "Proxies")),
                (.slowest, String(localized: "延迟降序", table: "Proxies")),
                (.name, String(localized: "名称排序", table: "Proxies"))], style: .inline, fillsWidth: false)
            Spacer(minLength: 0)
            Toggle(String(localized: "仅看可用", table: "Proxies"), isOn: $onlyAvailable)
                .waylineCheckbox().disabled(!onlyAvailable && tests?.delays.isEmpty != false)
            Spacer(minLength: 0)
            quickSelect(matches)
        }.font(theme.fonts.compactBody).controlSize(.small)
    }

    private func available(_ items: [Subscription], _ matches: [Choice], _ keys: [String:String], _ regions: [String]) -> some View {
        let unavailable = !loading && items.contains { (origin == .all || origin == .source($0.id)) && external[$0.id] == nil }
        return VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack {
                Text("候选成员", tableName: "Proxies").font(theme.fonts.label)
                WaylineCountBadge(matches.count)
                Spacer(minLength: 0)
                testButton(matches, selected: false)
            }
            VStack(spacing: 0) {
                VStack(spacing: theme.metrics.small) {
                    WaylineSearchField(title: String(localized: "搜索节点、策略组或来源", table: "Proxies"), query: $query, focus: $focused)
                    filters(items, regions)
                    toolbar(matches)
                    if unavailable { WaylineNotice(String(localized: "部分来源不可用", table: "Proxies")) }
                }.padding(theme.metrics.medium)
                Divider()
                if matches.isEmpty {
                    let empty = loading ? String(localized: "正在加载节点…", table: "Proxies") :
                        (query.isEmpty ? String(localized: "此来源没有可选成员", table: "Proxies") : String(localized: "没有匹配的成员"))
                    placeholder("magnifyingglass", empty)
                } else {
                    WaylineScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches) { item in
                                let checked = keys[item.id] != nil
                                let selection = Binding(get: { checked }, set: { on in
                                    if on { add([item]) } else if let key = keys[item.id] { remove(key) }
                                })
                                HStack(spacing: theme.metrics.small) {
                                    Toggle(item.name + " · " + item.detail, isOn: selection)
                                        .waylineCheckbox().labelsHidden()
                                    Button { selection.wrappedValue.toggle() } label: {
                                        label(item)
                                            .font(theme.fonts.input)
                                            .frame(maxWidth: .infinity, minHeight: theme.metrics.list.comfortable, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain).focusable(false).accessibilityHidden(true)
                                }
                                .padding(.horizontal, theme.metrics.medium)
                                .waylineListRow(.comfortable, selected: checked, separator: true)
                            }
                        }
                    }
                }
                if let tests, !tests.tested.isEmpty {
                    Divider()
                    Text("已检测 \(tests.tested.count) 个 · \(tests.delays.count) 个有响应", tableName: "Proxies")
                        .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(theme.metrics.small)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).waylineCardSurface(.dialogList)
        }.frame(maxWidth: .infinity)
    }

    private func placeholder(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: theme.metrics.small) {
            Image(systemName: symbol).font(.title2)
            Text(text).multilineTextAlignment(.center)
        }.foregroundStyle(theme.colors.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func label(_ item: Choice) -> some View {
        HStack {
            if item.node != nil {
                ServerRegionIcon(region: location(item), size: 22)
            } else {
                Image(systemName: item.symbol).frame(width: 22).foregroundStyle(theme.colors.muted)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.node == nil ? item.name : MemberIdentity.displayName(item.name))
                Text(verbatim: item.detail).foregroundStyle(theme.colors.muted).font(theme.fonts.caption)
            }.lineLimit(1).truncationMode(.middle)
            if let id = item.node?.id, let tests, tests.tested.contains(id) || tests.pending.contains(id) {
                Spacer(minLength: 0)
                MemberDelay(text: tests.delayText(id), level: tests.latencyLevel(id, speed: speed), compact: true, inline: true)
            }
        }.help(item.name + " · " + item.detail)
    }

    private func selected(_ lookup: [String:Choice], _ extra: [Choice]) -> some View {
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack {
                Text("已选成员", tableName: "Proxies").font(theme.fonts.label)
                WaylineCountBadge(draft.members.count + extra.count)
                Spacer()
                let explicit = draft.members.compactMap { lookup[$0.name] }
                testButton(explicit + extra, selected: true)
                Menu {
                    Button(String(localized: "延迟升序", table: "Proxies")) {
                        var ranks = [String:Int]()
                        for (index, item) in ordered(explicit, by: .fastest).enumerated() { ranks[item.id] = index }
                        replace(draft.members.sorted { (ranks[$0.name] ?? .max) < (ranks[$1.name] ?? .max) })
                    }.disabled(tests?.delays.isEmpty != false || tests?.measuring == true)
                    let failures = Set(explicit.filter { item in
                        guard let id = item.node?.id, let tests else { return false }
                        return tests.tested.contains(id) && tests.delays[id] == nil && tests.connections[id] != .notRun
                    }.map(\.id))
                    Button(String(localized: "移除检测失败的成员", table: "Proxies")) {
                        replace(draft.members.filter { !failures.contains($0.name) })
                    }.disabled(failures.isEmpty || tests?.measuring == true)
                    Divider()
                    Button(String(localized: "清空选择", table: "Subscriptions")) {
                        replace([])
                        var fields = values
                        draft.change("include-all-proxies", to: "false", fields: &fields)
                        fields["default-selected"] = ""
                        values = fields
                    }.disabled(draft.members.isEmpty && extra.isEmpty)
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            VStack(spacing: 0) {
                if draft.members.isEmpty && extra.isEmpty {
                    placeholder("checklist", String(localized: "勾选成员后会显示在这里", table: "Proxies"))
                } else {
                    List {
                        ForEach(Array(draft.members.enumerated()), id: \.element.id) { index, member in
                            picked(member.name, item: lookup[member.name], index: index)
                                .waylineScrollContent()
                        }.onMove(perform: move)
                        ForEach(extra) { item in
                            HStack {
                                label(item)
                                Spacer()
                                Text("动态加入", tableName: "Proxies").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                            }.waylineScrollContent().moveDisabled(true)
                        }
                    }.waylineNativeList(.comfortable)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).waylineCardSurface(.dialogList)
        }.frame(maxWidth: .infinity)
    }

    private func picked(_ key: String, item: Choice?, index: Int) -> some View {
        HStack {
            Image(systemName: "line.3.horizontal").foregroundStyle(theme.colors.muted)
            if values["type"] == "fallback" { Text("\(index + 1)").foregroundStyle(theme.colors.muted) }
            if let item { label(item) }
            else {
                let detail = loading ? String(localized: "正在加载节点…", table: "Proxies") : String(localized: "已失效")
                label(Choice(id: key, name: references[key]?.original ?? key, detail: detail, symbol: "questionmark.circle"))
            }
            Spacer(minLength: 0)
            if values["type"] == "select" {
                let pinned = values["default-selected"] == key
                let action = pinned ? String(localized: "取消默认", table: "Proxies") : String(localized: "设为默认", table: "Proxies")
                if pinned || (index == 0 && values["default-selected", default: ""].isEmpty) {
                    Text("默认").font(theme.fonts.caption).foregroundStyle(Color.accentColor)
                }
                Button { values["default-selected"] = pinned ? "" : key } label: {
                    if pinned { Image(systemName: "pin.fill").foregroundStyle(Color.accentColor) }
                    else { Image(systemName: "pin") }
                }.buttonStyle(.waylineIcon).controlSize(.small).help(action).accessibilityLabel(action)
            }
            Button { remove(key) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.waylineIcon).controlSize(.small).help(String(localized: "移除"))
                .accessibilityLabel(String(localized: "移除第 \(index + 1) 个成员", table: "Subscriptions"))
        }
        .contextMenu {
            Button("上移") { move(IndexSet(integer: index), index - 1) }.disabled(index == 0)
            Button("下移") { move(IndexSet(integer: index), index + 2) }.disabled(index == draft.members.count - 1)
        }
    }

    private var hint: String {
        switch values["type"] {
        case "fallback": String(localized: "按顺序使用首个可用成员，越靠前优先级越高。", table: "Subscriptions")
        case "url-test": String(localized: "自动选择延迟较低的可用成员。", table: "Proxies")
        case "load-balance": String(localized: "按分配算法在可用成员之间分配连接。", table: "Proxies")
        default: String(localized: "拖动排序，点击图钉设为默认。未指定时使用首个成员。", table: "Proxies")
        }
    }

    private var linkKeys: [String:String] {
        Dictionary(model.value.links.map {
            ($0.name, Reference(source: $0.source, original: $0.original).key)
        }, uniquingKeysWith: { first, _ in first })
    }

    private func add(_ choices: [Choice]) {
        var rows = draft.members
        var refs = references
        var selected = Set(selectedKeys.keys)
        let aliases = linkKeys
        for item in choices where selected.insert(aliases[item.id] ?? item.id).inserted {
            if let ref = item.reference { refs[item.id] = ref }
            rows.append(.init(item.id))
        }
        references = refs
        replace(rows)
    }

    private func remove(_ key: String) {
        replace(draft.members.filter { $0.name != key })
    }

    private func move(_ indices: IndexSet, _ destination: Int) {
        var rows = draft.members
        rows.move(fromOffsets: indices, toOffset: destination)
        replace(rows)
    }

    private func replace(_ rows: [GroupDraft.Member]) {
        var fields = values
        if let key = fields["default-selected"], references[key] != nil, !rows.contains(where: { $0.name == key }) {
            fields["default-selected"] = ""
        }
        draft.replace(rows, fields: &fields)
        values = fields
    }
}
