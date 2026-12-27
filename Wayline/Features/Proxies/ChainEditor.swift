import SwiftUI
import WaylineDomain
import WaylineApplication

extension PersonalLibrary.Chain.Mode {
    var title: String {
        switch self {
        case .fixed: String(localized: "固定节点", table: "Proxies")
        case .fallback: String(localized: "故障转移")
        case .automatic: String(localized: "自动选择")
        }
    }
}

struct ChainEditor: View {
    @Environment(OverviewModel.self) private var overview
    private typealias Mode = PersonalLibrary.Chain.Mode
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
    @ViewState private var mode = Mode.fixed
    @ViewState private var relays = [Hop]()
    private var multi: Bool { editingRelay && mode != .fixed }
    private var selected: [Hop] { mode == .fixed ? Array(relays.prefix(1)) : relays }
    private var relay: Hop? { relays.first }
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
    private var active: Hop? { editingRelay ? (multi ? nil : relay) : exit }
    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let items = input.items
        let mine = personal
        let choices = mine + items.flatMap { external[$0.id] ?? [] }
        let index = Dictionary(choices.map { ($0.id, $0.node) }, uniquingKeysWith: { first, _ in first })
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
                if mode == .fixed {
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
                WaylineSearchField(title: String(localized: "搜索节点名称或地区", table: "Proxies"), query: $query, focus: $searchFocused)
                    .frame(width: editingRelay ? 228 : 300)
            }
            HStack(spacing: 0) {
                WaylineScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        sourceButton(.all, String(localized: "全部节点"), "square.3.layers.3d", choices.count)
                        sourceButton(.personal, String(localized: "我的代理服务器", table: "Proxies"), "network", mine.count)
                        sources(items.filter { !$0.isLocal }, local: false)
                        sources(items.filter(\.isLocal), local: true)
                    }.padding(7)
                }.frame(width: multi ? 186 : 200).background(theme.colors.group)
                Divider()
                table(choices)
                if multi {
                    Divider()
                    selectionPanel(index).frame(width: 258)
                }
            }.frame(height: 240)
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
        }
        .task(id: input) { await load(input) }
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

    private var responses: [String: Int] {
        guard let chain, chain.exit == exit,
              let sample = overview.nodes.chainResults[PersonalLibrary.key(chain.id)],
              sample.address == (target.address ?? overview.settings.settings.kernel.speedTest.effectiveURL)
        else { return [:] }
        return sample.result.responses
    }

    private func selectionPanel(_ index: [Hop: ProxyNode]) -> some View {
        let ordered = mode == .fallback
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(ordered ? String(localized: "中转优先级", table: "Proxies") : String(localized: "链路延迟", table: "Proxies"))
                    .font(theme.fonts.label)
                Spacer()
                Text(String(localized: "已选 \(relays.count)", table: "Proxies")).foregroundStyle(theme.colors.muted)
            }.padding(.horizontal, 12).padding(.top, 9)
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
                        selectedRow(i, hop, index[hop])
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

    private func selectedRow(_ i: Int, _ hop: Hop, _ choice: ProxyNode?) -> some View {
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
                    Text(verbatim: choice.source).foregroundStyle(theme.colors.muted)
                } else {
                    Text(loading ? String(localized: "正在检查…", table: "Proxies") : String(localized: "引用失效"))
                        .foregroundStyle(theme.colors.warning)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if mode == .automatic {
                Text(verbatim: choice.flatMap { responses[$0.id] }.map { "\($0) ms" } ?? "—")
                    .monospacedDigit().foregroundStyle(theme.colors.muted)
            } else if i == 0 {
                Text("首选", tableName: "Proxies").foregroundStyle(theme.colors.accent)
                    .padding(.horizontal, 4).background(theme.colors.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
            }
            Button { relays.removeAll { $0 == hop } } label: { Image(systemName: "xmark") }
                .buttonStyle(.waylineIcon).controlSize(.small).accessibilityLabel(String(localized: "移除\(name)"))
        }.lineLimit(1).font(theme.fonts.caption).padding(.vertical, 4).padding(.horizontal, 6)
            .background(theme.materials.dialogField, in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
            .overlay(RoundedRectangle(cornerRadius: theme.metrics.iconRadius).stroke(theme.materials.dialogBorder))
            .contentShape(Rectangle()).help(name + " · " + (node?.source ?? ""))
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
        let excluded = Set((editingRelay ? [exit].compactMap { $0 } : selected).map(model.value.resolvedHop))
        let picked = Set(selected)
        let resolved = Set(selected.map(model.value.resolvedHop))
        let inset: CGFloat = 5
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
                    WaylineScrollView(parentInset: inset) {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in
                                let id = model.value.resolvedHop(row.id)
                                let alias = multi && resolved.contains(id) && !picked.contains(row.id)
                                let disabled = excluded.contains(id) || alias
                                let checked = multi ? picked.contains(row.id) : row.id == active
                                Button {
                                    if multi {
                                        if checked { relays.removeAll { $0 == row.id } }
                                        else { relays.append(row.id) }
                                    } else if editingRelay {
                                        relays = [row.id]
                                        if exit == nil { activate(false) }
                                    } else { exit = row.id }
                                } label: {
                                    columns(row, disabled: disabled, checked: checked || alias)
                                }.buttonStyle(.waylineRow)
                                    .waylineListRow(selected: checked, separator: row.id != rows.last?.id,
                                                    radius: theme.metrics.iconRadius)
                                    .accessibilityAddTraits(checked ? .isSelected : [])
                                    .disabled(disabled).id(row.id)
                                    .help(row.node.name + " · " + row.node.source)
                            }
                        }
                    }
                    .onChange(of: active, initial: true) { _, id in
                        if let id { reader.scrollTo(id, anchor: .center) }
                    }
                    .onChange(of: loading) {
                        if !loading, let focus = multi ? relay : active { reader.scrollTo(focus, anchor: .center) }
                    }
                    .id(scope)
                }
            }
        }.padding(.horizontal, inset)
    }

    private func columns(_ choice: Choice?, disabled: Bool, checked: Bool = false) -> some View {
        HStack(spacing: 8) {
            if multi {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 16)).foregroundStyle(checked ? theme.colors.accent : theme.colors.muted)
                    .opacity(choice == nil ? 0 : 1)
            }
            if let node = choice?.node { ServerRegionIcon(region: model.region(node), size: 21) }
            Text(verbatim: choice.map { MemberIdentity.displayName($0.node.name) } ?? String(localized: "节点名称")).frame(maxWidth: .infinity, alignment: .leading)
            if multi {
                Text(choice?.node.source ?? String(localized: "来源")).waylineColumn(.init(90))
            } else {
                Text(choice?.node.source ?? String(localized: "来源")).waylineColumn(.init(124))
                Text(choice?.node.transport.uppercased() ?? String(localized: "协议")).waylineColumn(.init(90))
                Group {
                    if disabled { Text(editingRelay ? String(localized: "已作出口", table: "Proxies") : String(localized: "已作中转", table: "Proxies")).font(theme.fonts.caption) }
                    else if let choice, active == choice.id { Image(systemName: "checkmark").foregroundStyle(theme.colors.accent) }
                    else { Color.clear }
                }.frame(width: 58, alignment: .trailing)
            }
        }.lineLimit(1).padding(.horizontal, 8).frame(height: theme.metrics.list.regular).contentShape(Rectangle())
    }
}
