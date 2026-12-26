import SwiftUI
import WaylineApplication
import WaylineDomain

// Measure the detail column once for both the content and its window toolbar.
struct ProxyLayout: Equatable {
    let compact: Bool
    let compactToolbar: Bool
    let inlineExit: Bool
    let groupWidth: CGFloat

    init(width: CGFloat) {
        compact = width < 820
        compactToolbar = width < 940
        inlineExit = width >= 1140
        groupWidth = min(260, max(220, width * 0.25))
    }
}

struct ProxiesView: View {
    @Environment(\.wayline) private var theme
    @Bindable var model: OverviewModel
    let layout: ProxyLayout
    @ViewState private var searching = false
    @FocusState private var searchFocused: Bool
    @ViewState private var members: SourceEditorRequest?
    @ViewState private var search = ""
    @ViewState private var dragScope = UUID()
    @ViewState private var dropTarget: String?

    @ViewState private var page: PersonalPage?
    @ViewState private var sheet: PersonalSheet?
    private var personal: PersonalModel { model.personal }
    private func present(_ action: PersonalAction) {
        guard !personal.busy, personal.document != nil, personal.failure == nil else { return }
        sheet = PersonalSheet(action: action, revision: personal.value.revision)
    }

    private func completed(_ action: PersonalAction) {
        endSearch()
        switch action {
        case .edit(.groups, let index, let copy):
            if !copy, let target = index, personal.groups.indices.contains(target) { open(personal.groups[target].id) }
            else if let group = personal.groups.last { open(group.id) }
        case .edit, .link: page = .servers
        case .chain: page = .chains
        case .remove(let id, _):
            model.settings.updateState { state in
                let key = PersonalLibrary.key(id)
                state.mockSelections["personal"]?[key] = nil
                for scope in Array((state.mockGroupFavorites ?? [:]).keys) {
                    state.mockGroupFavorites?[scope]?.removeAll { $0 == key }
                }
            }
            if page == .chains && personal.value.chains.isEmpty { page = .servers }
            if personal.value.outlets.isEmpty { page = nil }
        }
    }

    private var addMenu: some View {
        Menu {
            Button(String(localized: "添加代理服务器…", table: "Proxies")) { present(.edit(.nodes, nil)) }
            Button(String(localized: "引用配置节点…", table: "Proxies")) { present(.link(nil)) }
            Button(String(localized: "新建代理链…", table: "Proxies")) { present(.chain(nil)) }
            Button(String(localized: "新建个人策略组…", table: "Proxies")) { present(.edit(.groups, nil)) }
            Divider()
            Button(String(localized: "重新读取我的代理", table: "Proxies")) { personal.reload() }
        } label: {
            Image(systemName: "plus")
        }.menuStyle(.button).buttonStyle(.waylineIcon).controlSize(.small).menuIndicator(.hidden)
            .disabled(personal.busy || personal.document == nil).accessibilityLabel(String(localized: "添加个人代理", table: "Proxies")).help(String(localized: "添加个人代理", table: "Proxies"))
    }

    var body: some View {
        let route = model.global
        let data = route.selection
        // Browsing starts at the first configured group. The primary ID is the
        // runtime fallback outlet and should not silently decide the page focus.
        let browsed = model.browsing[data.profile]
        let current = data.groups.first { $0.id == browsed }
            ?? data.groups.first
        let compact = layout.compact
        VStack(spacing: 0) {
            if model.mode == .global && !layout.inlineExit {
                GlobalExitMenu(model: model).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, theme.metrics.large).padding(.vertical, theme.metrics.small)
                Divider()
            }
            if model.compositionIssue == nil, let notice = model.configurationNotice {
                WaylineNotice(notice).padding(.horizontal, theme.metrics.large)
            }
            if let failure = personal.failure ?? personal.warning {
                WaylineNotice(failure, kind: personal.failure == nil ? .warning : .error) {
                    Button("重新读取") { personal.reload() }
                        .buttonStyle(.waylineSecondary).controlSize(.small).waylineLoading(personal.busy)
                }.padding(.horizontal, theme.metrics.large)
            }
            HStack(spacing: 0) {
                if !compact {
                    groupList(route, current: current)
                        .frame(width: layout.groupWidth)
                    Divider()
                }
                VStack(spacing: 0) {
                    if compact {
                        HStack {
                            compactSelection(data, current: current)
                            addMenu
                            Spacer(minLength: theme.metrics.small)
                        }.padding(.horizontal).padding(.top, 6)
                    }
                    if let page {
                        PersonalList(model: model, page: page, present: present).id(page)
                    } else if let current {
                        NodesView(model: model, route: route, group: current, browse: open,
                                  personalCommands: personalCommands(current))
                            .id(model.profile)
                    } else {
                        PersonalList(model: model, page: .servers, present: present)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .sheet(item: $members) { request in
            if case .record(_, let row, _) = request.action {
                MembershipEditor(model: model, document: request.document, group: row)
            }
        }
        .sheet(item: $sheet) { request in
            PersonalDialog(model: personal, sheet: request, completed: completed)
                .environment(model)
        }
        .font(theme.fonts.body)
        .foregroundStyle(theme.colors.ink)
        .onChange(of: model.proxyJump, initial: true) { _, jump in
            guard let jump else { return }
            open(jump)
            model.proxyJump = nil
        }
        .onChange(of: model.profile) {
            endSearch()
            dragScope = UUID()
            dropTarget = nil
        }
    }

    private enum SectionChoice: Hashable {
        case personal(PersonalPage)
        case group(String)
    }

    private func compactSelection(_ data: ProxySelection, current: ProxyGroup?) -> some View {
        let value = page.map(SectionChoice.personal) ?? current.map { .group($0.id) } ?? .personal(.servers)
        let selection = Binding(get: { value }, set: { next in
            switch next {
            case .personal(let entry): page = entry
            case .group(let id): open(id)
            }
        })
        let name = page?.localizedTitle ?? current?.name ?? PersonalPage.servers.localizedTitle
        return WaylinePickerMenu(style: .compact) {
            Picker(String(localized: "代理分组", table: "Proxies"), selection: selection) {
                ForEach(PersonalPage.allCases) { entry in
                    Text(entry.localizedTitle).tag(SectionChoice.personal(entry))
                }
                if !data.groups.isEmpty { Divider() }
                ForEach(data.groups) { group in
                    Text(verbatim: group.name).tag(SectionChoice.group(group.id))
                }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            Text(verbatim: name)
        }.accessibilityLabel(String(localized: "代理分组", table: "Proxies")).accessibilityValue(name).help(name)
    }

    private func endSearch() {
        search = ""
        searching = false
    }

    private func open(_ group: String) {
        endSearch()
        page = nil
        model.browsing[model.profile] = group
    }

    private func groupList(_ route: GlobalRoute, current: ProxyGroup?) -> some View {
        let data = route.selection
        let ids = Set(data.favorites.map(\.id))
        let matching = data.groups.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        let visible = Set(matching.map(\.id))
        let favorites = data.favorites.filter { visible.contains($0.id) }
        let others = matching.filter { !ids.contains($0.id) && !$0.id.hasPrefix("personal:") }
        let mine = matching.filter { !ids.contains($0.id) && $0.id.hasPrefix("personal:") }
        let showPersonal = search.isEmpty || !mine.isEmpty
        return VStack(spacing: 0) {
            if searching {
                WaylineSearchField(title: String(localized: "搜索策略组", table: "Proxies"), query: $search, focus: $searchFocused,
                                   autofocus: true, endSearch: endSearch)
                    .onSubmit { if matching.count == 1 { open(matching[0].id) } }
                    .onExitCommand(perform: endSearch)
                    .padding(.horizontal, theme.metrics.medium).padding(.top, theme.metrics.medium)
            }
            WaylineScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !search.isEmpty && matching.isEmpty {
                        WaylineEmptyState(title: String(localized: "没有匹配的策略组", table: "Proxies"), size: .compact,
                                          reset: .init(searchOnly: true) { search = "" }).padding(.vertical)
                    }
                    if !favorites.isEmpty {
                        section(String(localized: "常用策略组"))
                        ForEach(favorites) { group in
                            let item = row(group, route: route, current: current, favorite: true)
                            if search.isEmpty {
                                let prefix = dragScope.uuidString + ":"
                                item.draggable(prefix + group.id)
                                    .overlay {
                                        if dropTarget == group.id {
                                            RoundedRectangle(cornerRadius: theme.metrics.fieldRadius)
                                                .strokeBorder(theme.colors.accent).allowsHitTesting(false)
                                        }
                                    }
                                    .dropDestination(for: String.self) { items, _ in
                                        defer { dropTarget = nil }
                                        guard items.count == 1, let token = items.first, token.hasPrefix(prefix),
                                              search.isEmpty else { return false }
                                        return model.moveFavorite(String(token.dropFirst(prefix.count)),
                                                                  to: group.id, using: data)
                                    } isTargeted: { inside in
                                        if inside { dropTarget = group.id }
                                        else if dropTarget == group.id { dropTarget = nil }
                                    }
                            } else {
                                item.help(String(localized: "清空策略组搜索后可拖动排序", table: "Proxies"))
                            }
                        }
                    }
                    if showPersonal {
                        if !favorites.isEmpty { sectionDivider }
                        HStack { section(String(localized: "我的代理")); Spacer(); addMenu }
                        if search.isEmpty {
                            destination(.servers, count: personal.value.servers.count + personal.value.links.count,
                                        active: page == .servers || (page == nil && current == nil))
                            destination(.chains, count: personal.value.chains.count, active: page == .chains)
                        }
                        ForEach(mine) { group in row(group, route: route, current: current, favorite: false) }
                    }
                    if search.isEmpty || !others.isEmpty {
                        if showPersonal || !favorites.isEmpty { sectionDivider }
                        HStack {
                            section(String(localized: "当前配置"))
                            Spacer()
                            if !searching {
                                Button(String(localized: "搜索策略组", table: "Proxies"), systemImage: "magnifyingglass") { searching = true }
                                    .buttonStyle(.waylineIcon).controlSize(.small).help(String(localized: "搜索策略组 (⌘F)", table: "Proxies"))
                            }
                        }
                        ForEach(others) { group in row(group, route: route, current: current, favorite: false) }
                        if others.isEmpty {
                            WaylineEmptyState(title: data.groups.contains { !$0.id.hasPrefix("personal:") } ? String(localized: "策略组均已收藏", table: "Proxies") : String(localized: "暂无策略组", table: "Proxies"),
                                              size: .compact).padding(theme.metrics.small)
                        }
                    }
                }.padding(.horizontal, theme.metrics.medium).padding(.vertical, theme.metrics.large)
            }
        }
        .background {
            Button(String(localized: "搜索策略组", table: "Proxies")) { searching = true; searchFocused = true }
                .keyboardShortcut("f").opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private var sectionDivider: some View {
        theme.materials.divider.frame(height: 1).padding(.vertical, theme.metrics.medium)
    }

    private func destination(_ entry: PersonalPage, count: Int, active: Bool) -> some View {
        Button {
            page = entry
        } label: {
            HStack {
                entry.icon(size: 20)
                Text(entry.localizedTitle).font(theme.fonts.label)
                Spacer()
                WaylineCountBadge(count, inline: true)
            }.padding(.horizontal, 10).frame(minHeight: theme.metrics.list.regular)
        }.buttonStyle(.waylineRow)
            .waylineListRow(selected: active, radius: theme.metrics.fieldRadius)
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func personalCommands(_ group: ProxyGroup) -> AnyView? {
        if let source = model.current, let row = source.definitions.first(where: { $0.values["id"] == group.id }) {
            return AnyView(Button(String(localized: "管理成员…", table: "Proxies")) {
                Task {
                    guard let store = personal.sources, let item = store.items.first(where: { $0.id == source.id }),
                          let doc = try? await store.document(for: item), doc.enabled,
                          doc.version == source.version, doc.revision == source.revision, model.current?.id == item.id else {
                        personal.warning = String(localized: "请重新载入配置或启用覆写。", table: "Proxies")
                        return
                    }
                    members = SourceEditorRequest(document: doc, action: .record(.groups, row, copy: false))
                }
            })
        }
        guard let i = personal.groups.firstIndex(where: { $0.id == group.id }) else { return nil }
        let id = personal.value.groups[i].id
        return AnyView(Group {
            Button(String(localized: "编辑个人策略组…", table: "Proxies")) { present(.edit(.groups, i)) }
            Button(String(localized: "复制个人策略组…", table: "Proxies")) { present(.edit(.groups, i, copy: true)) }
            Button(String(localized: "删除个人策略组…", table: "Proxies"), role: .destructive) { present(.remove(id, group.name)) }
        })
    }

    private func section(_ label: String) -> some View {
        Text(label).font(theme.fonts.cardTitle).padding(.horizontal, 6)
    }

    private func row(_ group: ProxyGroup, route: GlobalRoute, current: ProxyGroup?, favorite: Bool) -> some View {
        let data = route.selection
        let member = data.selected(group)
        let value = member.map(group.displayName) ?? data.selectionLabel(group)
        let label = member.map { MemberIdentity($0, personal: personal).label(in: group) } ?? MemberLabel(value)
        let active = page == nil && group.id == current?.id
        let starWidth = theme.metrics.button(.small, fonts: theme.fonts).height
        return ZStack(alignment: .trailing) {
            Button { open(group.id) } label: {
                HStack(spacing: theme.metrics.small) {
                    // Only separate an existing leading emoji for alignment. Keep the full grapheme
                    // (including variation selectors, joined sequences and flags) from the source.
                    let prefix = group.name.first.flatMap { character in
                        character.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }
                            ? character : nil
                    }
                    if let prefix {
                        Text(verbatim: String(prefix)).font(theme.fonts.sheetTitle).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: prefix == nil ? group.name : String(group.name.dropFirst()))
                            .font(theme.fonts.label)
                        label
                            .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.trailing, favorite ? starWidth + 4 : 0)
                .padding(.horizontal, 10)
                .frame(minHeight: theme.metrics.list.detailed)
            }.buttonStyle(.waylineRow)
                .clipShape(RoundedRectangle(cornerRadius: theme.metrics.fieldRadius))
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityLabel(Text(verbatim: group.name)).accessibilityValue(Text(verbatim: value))
                .help(group.name + " · " + value)
            if favorite {
                Button { model.toggleFavorite(group.id, using: data) } label: {
                    Image(systemName: "star.fill").foregroundStyle(theme.colors.warning)
                }.buttonStyle(.waylineIcon).controlSize(.small).accessibilityLabel("取消收藏")
                    .help("取消收藏").padding(.trailing, 10)
            }
        }
        .waylineListRow(.detailed, selected: active, radius: theme.metrics.fieldRadius)
        .contextMenu {
            Button("设为全局出口") { model.chooseExit("group:" + group.id, for: data.profile, from: data.profile) }
                .disabled(!route.resolve("group:" + group.id).usable)
            FavoriteCommands(model: model, data: data, group: group, canMove: search.isEmpty)
            personalCommands(group)
        }
    }
}

struct FavoriteCommands: View {
    let model: OverviewModel
    let data: ProxySelection
    let group: ProxyGroup
    var canMove = true
    var body: some View {
        let ids = data.favorites.map(\.id)
        if let index = ids.firstIndex(of: group.id) {
            Button("取消收藏") { model.toggleFavorite(group.id, using: data) }
            if canMove && index > 0 {
                Button("上移") { model.moveFavorite(group.id, to: ids[index - 1], using: data) }
            }
            if canMove && index + 1 < ids.count {
                Button("下移") { model.moveFavorite(group.id, to: ids[index + 1], using: data) }
            }
        } else {
            Button(String(localized: "添加到常用策略组", table: "Proxies")) { model.toggleFavorite(group.id, using: data) }
        }
    }
}
