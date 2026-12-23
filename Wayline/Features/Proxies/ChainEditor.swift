import SwiftUI
import WaylineDomain
import WaylineApplication

struct ChainEditor: View {
    private typealias Hop = PersonalLibrary.Hop
    private enum Scope: Hashable { case all, personal, source(UUID) }
    private struct Input: Equatable {
        let items: [Subscription]
        let revisions: [UUID: Int]
        let failed: Bool
    }
    private struct Choice: Identifiable {
        let id: Hop
        let node: ProxyNode
        var scope: Scope {
            if case .node(let id, _) = id { return .source(id) }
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
    @ViewState private var relay: Hop?
    @ViewState private var exit: Hop?
    @ViewState private var editingRelay = true
    @ViewState private var scope = Scope.all
    @ViewState private var query = ""
    @ViewState private var external = [UUID: [Choice]]()
    @ViewState private var failed = Set<UUID>()
    @ViewState private var loading = true
    @FocusState private var searchFocused: Bool

    private var input: Input {
        Input(items: model.sources?.items ?? [], revisions: model.sources?.revisions ?? [:],
              failed: model.sources?.loadFailed ?? false)
    }
    private var personal: [Choice] {
        model.value.endpoints.compactMap { id in
            guard let catalog = model.catalog, !catalog.missing.contains(id), let node = catalog.byID[id] else { return nil }
            return Choice(id: .personal(id), node: node)
        }
    }
    private var active: Hop? { editingRelay ? relay : exit }
    private var other: Hop? { editingRelay ? exit : relay }
    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let items = input.items
        let mine = personal
        let choices = mine + items.flatMap { external[$0.id] ?? [] }
        let first = choices.first { $0.id == relay }
        let last = choices.first { $0.id == exit }
        let valid = first != nil && last != nil && relay.map(model.value.resolvedHop) != exit.map(model.value.resolvedHop)
        FrostDialog(size: .editor, title: chain == nil ? String(localized: "新建代理链", table: "Proxies") : String(localized: "编辑代理链", table: "Proxies"),
                    subtitle: "", symbol: "point.3.connected.trianglepath.dotted", error: error, busy: model.busy,
                    enabled: valid && target.valid && GroupSettings.validName(cleanName) && !SourcePrivacy.sensitive(cleanName),
                    shortcut: .submitAndSave, cancel: cancel, primary: String(localized: "保存"), submit: {
            guard let relay, let exit else { return }
            var value = PersonalLibrary.Chain(id: chain?.id ?? UUID(), name: cleanName, relay: relay, exit: exit)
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
                tile(true, first)
                Button {
                    (relay, exit) = (exit, relay)
                } label: {
                    Image(systemName: "arrow.left.arrow.right").font(theme.fonts.fieldIcon)
                        .foregroundStyle(theme.colors.accent).frame(width: 36, height: 36)
                        .background(theme.materials.dialogField, in: Circle())
                        .overlay(Circle().stroke(theme.materials.dialogBorder))
                }.buttonStyle(.plain).disabled(relay == nil || exit == nil)
                    .accessibilityLabel(String(localized: "交换顺序", table: "Proxies")).help(String(localized: "交换顺序", table: "Proxies"))
                tile(false, last)
            }
            Divider()
            HStack {
                Text(editingRelay ? String(localized: "选择前置中转", table: "Proxies") : String(localized: "选择最终出口", table: "Proxies")).font(theme.fonts.cardTitle)
                Spacer()
                WaylineSearchField(title: String(localized: "搜索节点名称或地区", table: "Proxies"), query: $query, focus: $searchFocused)
                    .frame(width: 300)
            }
            HStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        sourceButton(.all, String(localized: "全部节点"), "square.3.layers.3d", choices.count)
                        sourceButton(.personal, String(localized: "我的代理服务器", table: "Proxies"), "network", mine.count)
                        sources(items.filter { !$0.isLocal }, local: false)
                        sources(items.filter(\.isLocal), local: true)
                    }.padding(7)
                }.frame(width: 200).background(theme.colors.group)
                Divider()
                table(choices)
            }.frame(height: 240)
                .background(theme.materials.dialogField)
                .clipShape(RoundedRectangle(cornerRadius: theme.metrics.groupRadius))
                .overlay(RoundedRectangle(cornerRadius: theme.metrics.groupRadius).stroke(theme.materials.dialogBorder))
            if input.failed || !failed.isEmpty { WaylineNotice(String(localized: "部分配置无法读取，请检查配置来源。", table: "Proxies")) }
        }
        .onAppear {
            name = chain?.name ?? ""
            target = ChainTarget(saved: chain?.testAddress)
            relay = chain?.relay
            exit = chain?.exit
        }
        .task(id: input) { await load(input) }
    }

    private func load(_ snapshot: Input) async {
        external = [:]
        failed = []
        loading = true
        if case .source(let id) = scope, !snapshot.items.contains(where: { $0.id == id }) { scope = .all }
        guard let store = model.sources, !snapshot.failed else { loading = false; return }
        for item in snapshot.items {
            let catalog = try? await store.catalog(for: item)
            guard !Task.isCancelled else { return }
            guard let catalog, !catalog.blocked else { failed.insert(item.id); continue }
            external[item.id] = catalog.nodes.map { Choice(id: .node(item.id, $0.name), node: $0) }
        }
        loading = false
    }

    private func activate(_ first: Bool) {
        editingRelay = first
        scope = .all
        query = ""
        searchFocused = true
    }

    private func tile(_ first: Bool, _ choice: Choice?) -> some View {
        let selected = first == editingRelay
        let hop = first ? relay : exit
        let node = choice?.node ?? hop.flatMap { model.catalog?.endpoint($0) }
        let shape = RoundedRectangle(cornerRadius: theme.metrics.groupRadius)
        return Button { activate(first) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(first ? String(localized: "前置中转") : String(localized: "最终出口")).font(theme.fonts.label)
                    .foregroundStyle(selected ? theme.colors.accent : theme.colors.muted)
                HStack(spacing: theme.metrics.medium) {
                    ServerRegionIcon(region: node.map(model.region) ?? .unknown, size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: node.map { MemberIdentity.displayName($0.name) } ?? String(localized: "选择节点", table: "Proxies")).font(theme.fonts.cardTitle)
                        if choice == nil && hop != nil {
                            Text(loading ? String(localized: "正在检查…", table: "Proxies") : String(localized: "引用失效，请重新选择", table: "Proxies")).foregroundStyle(theme.colors.warning)
                        } else {
                            Text(node?.source ?? String(localized: "从下方列表选择", table: "Proxies")).foregroundStyle(theme.colors.muted)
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

    @ViewBuilder private func sources(_ items: [Subscription], local: Bool) -> some View {
        if !items.isEmpty {
            Text(local ? String(localized: "本地配置") : String(localized: "订阅")).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                .padding(.top, 8).padding(.leading, 8)
            ForEach(items) { item in
                sourceButton(.source(item.id), model.sources?.displayLabel(for: item) ?? item.name,
                             local ? "laptopcomputer" : "antenna.radiowaves.left.and.right", external[item.id]?.count)
            }
        }
    }

    private func sourceButton(_ key: Scope, _ label: String, _ icon: String, _ count: Int?) -> some View {
        Button { scope = key } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).frame(width: 18).foregroundStyle(scope == key ? theme.colors.accent : theme.colors.muted)
                Text(label).lineLimit(1)
                Spacer(minLength: 0)
                Text(count.map(String.init) ?? "—").foregroundStyle(theme.colors.muted).font(theme.fonts.caption)
            }.padding(.horizontal, 8).frame(height: 30).contentShape(Rectangle())
                .waylineListRow(.compact, selected: scope == key, radius: theme.metrics.iconRadius)
        }.buttonStyle(.waylineRow).help(label).accessibilityAddTraits(scope == key ? .isSelected : [])
    }

    private func table(_ choices: [Choice]) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = choices.filter { (scope == .all || scope == $0.scope) &&
            (term.isEmpty || $0.node.name.localizedCaseInsensitiveContains(term) || $0.node.source.localizedCaseInsensitiveContains(term)) }
        let excluded = other.map(model.value.resolvedHop)
        return VStack(spacing: 0) {
            WaylineTableHeader { columns(nil, disabled: false) }
            if rows.isEmpty && loading {
                WaylineLoadingState(String(localized: "正在加载节点…", table: "Proxies"), delayed: true)
            } else if rows.isEmpty {
                WaylineEmptyState(title: term.isEmpty ? String(localized: "没有可用的独立节点", table: "Proxies") : String(localized: "没有匹配的节点"),
                                  size: .compact, reset: term.isEmpty ? nil : .init(searchOnly: true) { query = "" })
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    WaylineScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in
                                let disabled = model.value.resolvedHop(row.id) == excluded
                                Button {
                                    if editingRelay {
                                        relay = row.id
                                        if exit == nil { activate(false) }
                                    } else { exit = row.id }
                                } label: {
                                    columns(row, disabled: disabled)
                                }.buttonStyle(.waylineRow)
                                    .waylineListRow(selected: row.id == active, separator: row.id != rows.last?.id,
                                                    radius: theme.metrics.iconRadius)
                                    .accessibilityAddTraits(row.id == active ? .isSelected : [])
                                    .disabled(disabled).id(row.id)
                                    .help(row.node.name + " · " + row.node.source)
                            }
                        }
                    }
                    .onChange(of: active, initial: true) { _, id in
                        if let id { reader.scrollTo(id, anchor: .center) }
                    }
                    .onChange(of: loading) { if !loading, let active { reader.scrollTo(active, anchor: .center) } }
                    .id(scope)
                }
            }
        }.padding(.horizontal, 5)
    }

    private func columns(_ choice: Choice?, disabled: Bool) -> some View {
        HStack(spacing: 8) {
            if let node = choice?.node { ServerRegionIcon(region: model.region(node), size: 21) }
            Text(verbatim: choice.map { MemberIdentity.displayName($0.node.name) } ?? String(localized: "节点名称")).frame(maxWidth: .infinity, alignment: .leading)
            Text(choice?.node.source ?? String(localized: "来源")).waylineColumn(.init(124))
            Text(choice?.node.transport.uppercased() ?? String(localized: "协议")).waylineColumn(.init(90))
            Group {
                if disabled { Text(editingRelay ? String(localized: "已作出口", table: "Proxies") : String(localized: "已作中转", table: "Proxies")).font(theme.fonts.caption) }
                else if let choice, active == choice.id { Image(systemName: "checkmark").foregroundStyle(theme.colors.accent) }
                else { Color.clear }
            }.frame(width: 58, alignment: .trailing)
        }.lineLimit(1).padding(.horizontal, 8).frame(height: theme.metrics.list.regular).contentShape(Rectangle())
    }
}
