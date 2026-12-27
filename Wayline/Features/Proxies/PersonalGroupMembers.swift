import SwiftUI
import WaylineDomain
import WaylineApplication

struct PersonalGroupMembers: View {
    private typealias Reference = PersonalLibrary.GroupNode
    private enum Origin: CaseIterable {
        case subscription, mine, local, builtin

        var title: String {
            switch self {
            case .subscription: String(localized: "订阅节点", table: "Proxies")
            case .mine: String(localized: "我的代理")
            case .local: String(localized: "本地配置")
            case .builtin: String(localized: "内置出口")
            }
        }
    }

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
        var symbol = "square.3.layers.3d"
        var adapterOverride: String?

        var adapter: String { adapterOverride ?? node?.transport ?? id }
    }

    @Environment(\.wayline) private var theme
    let model: PersonalModel
    let tab: PersonalGroupTab
    let excluded: Set<String>
    let sources: [UUID]
    @Binding var values: [String:String]
    @Binding var draft: GroupDraft
    @Binding var references: [String:PersonalLibrary.GroupNode]
    @ViewState private var origin = Origin.subscription
    @ViewState private var source: UUID?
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
        let servers = catalog.servers.map {
            Choice(id: $0.name, name: $0.name, detail: $0.transport.uppercased(), node: $0)
        }
        let chains = catalog.chains.map {
            Choice(id: $0.name, name: $0.name, detail: String(localized: "代理链"), node: $0, adapterOverride: "reference")
        }
        let groups = catalog.groups.map {
            Choice(id: $0.name, name: $0.name, detail: String(localized: "策略组"), adapterOverride: $0.mode.adapterType)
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
        if let source, !snapshot.items.contains(where: { $0.id == source }) { self.source = nil }
        guard let store = model.sources, !snapshot.failed else { loading = false; return }
        for item in snapshot.items {
            let catalog = try? await store.catalog(for: item)
            guard !Task.isCancelled else { return }
            guard let catalog, !catalog.blocked else { continue }
            let label = store.displayLabel(for: item)
            external[item.id] = catalog.nodes.map { node in
                let ref = Reference(source: item.id, original: node.name)
                return Choice(id: ref.key, name: node.name, detail: label + " · " + node.transport.uppercased(),
                              node: node, reference: ref)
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
                let all = mine + builtins + snapshot.items.flatMap { external[$0.id] ?? [] }
                let lookup = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                if tab == .settings {
                    Label(summary(lookup, extra: extra), systemImage: "line.3.horizontal.decrease.circle")
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    panels(snapshot, mine: mine, keys: keys, lookup: lookup, extra: extra ?? [])
                }
            }
        }
        .task(id: snapshot) { await load(snapshot) }
        .onChange(of: origin) { source = nil; query = "" }
    }

    private func panels(_ snapshot: Input, mine: [Choice], keys: [String:String],
                        lookup: [String:Choice], extra: [Choice]) -> some View {
        let items = snapshot.items.filter { $0.isLocal == (origin == .local) }
        let pool = origin == .mine ? mine : origin == .builtin ? builtins :
            items.filter { source == nil || $0.id == source }.flatMap { external[$0.id] ?? [] }
        let matches = query.isEmpty ? pool : pool.filter {
            $0.name.localizedStandardContains(query) || $0.detail.localizedStandardContains(query)
        }
        return GeometryReader { frame in
            let narrow = frame.size.width < 660
            VStack(spacing: theme.metrics.small) {
                if narrow {
                    WaylineSegments(title: String(localized: "策略成员", table: "Subscriptions"),
                                    values: [false, true], selection: $selectedPane) {
                        $0 ? String(localized: "已选成员（\(draft.members.count + extra.count)）", table: "Proxies") : String(localized: "选择成员", table: "Proxies")
                    }.controlSize(.small)
                }
                HStack(alignment: .top, spacing: theme.metrics.large) {
                    if !narrow || !selectedPane { available(items, matches, keys) }
                    if !narrow || selectedPane { selected(lookup, extra) }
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

    private func available(_ items: [Subscription], _ matches: [Choice], _ keys: [String:String]) -> some View {
        let fromSource = origin == .subscription || origin == .local
        let unavailable = fromSource && !loading && items.contains { (source == nil || $0.id == source) && external[$0.id] == nil }
        return VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack {
                Text("选择成员", tableName: "Proxies").font(theme.fonts.label)
                Spacer()
                Button(String(localized: "全选当前结果", table: "Proxies")) { add(matches) }
                    .buttonStyle(.waylineGhost).controlSize(.small)
                    .disabled(!matches.contains { keys[$0.id] == nil })
            }
            VStack(spacing: 0) {
                VStack(spacing: theme.metrics.small) {
                    WaylineSegments(title: String(localized: "成员来源", table: "Subscriptions"),
                                    values: Origin.allCases, selection: $origin) { $0.title }
                        .controlSize(.small)
                    HStack {
                        if fromSource {
                            let title = origin == .local ? String(localized: "全部配置") : String(localized: "全部订阅", table: "Proxies")
                            WaylinePicker(title: String(localized: "节点来源", table: "Proxies"), selection: $source,
                                          choices: [(nil, title)] + items.map { (Optional($0.id), model.sources?.displayLabel(for: $0) ?? $0.name) })
                                .frame(maxWidth: 148)
                        }
                        WaylineSearchField(title: String(localized: "搜索成员", table: "Proxies"), query: $query, focus: $focused)
                    }
                    if unavailable { WaylineNotice(String(localized: "部分来源不可用", table: "Proxies")) }
                }.padding(theme.metrics.medium)
                Divider()
                if matches.isEmpty {
                    let empty = fromSource && loading ? String(localized: "正在加载节点…", table: "Proxies") :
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
            if let node = item.node {
                ServerRegionIcon(region: item.reference == nil ? model.memberRegion(node) ?? .unknown : .identify(name: node.name), size: 22)
            } else {
                Image(systemName: item.symbol).frame(width: 22).foregroundStyle(theme.colors.muted)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.node == nil ? item.name : MemberIdentity.displayName(item.name))
                Text(verbatim: item.detail).foregroundStyle(theme.colors.muted).font(theme.fonts.caption)
            }.lineLimit(1).truncationMode(.middle)
        }.help(item.name + " · " + item.detail)
    }

    private func selected(_ lookup: [String:Choice], _ extra: [Choice]) -> some View {
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack {
                Text("已选成员", tableName: "Proxies").font(theme.fonts.label)
                WaylineCountBadge(draft.members.count + extra.count)
                Spacer()
                Button(String(localized: "清空选择", table: "Subscriptions")) {
                    replace([])
                    var fields = values
                    draft.change("include-all-proxies", to: "false", fields: &fields)
                    fields["default-selected"] = ""
                    values = fields
                }
                    .buttonStyle(.waylineGhost).controlSize(.small).disabled(draft.members.isEmpty && extra.isEmpty)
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
                Divider()
                Label(hint, systemImage: "info.circle").font(theme.fonts.caption)
                    .foregroundStyle(theme.colors.muted).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(theme.metrics.medium)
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

    private func add(_ choices: [Choice]) {
        var rows = draft.members
        var refs = references
        var selected = Set(selectedKeys.keys)
        for item in choices where selected.insert(item.id).inserted {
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
