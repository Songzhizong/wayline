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
    @ViewState private var nodeDetail: ProxyMember?
    @ViewState private var members: SourceEditorRequest?

    @ViewState private var page: PersonalPage?
    @ViewState private var sheet: PersonalSheet?
    private var personal: PersonalModel { model.personal }
    private func present(_ action: PersonalAction) {
        guard !personal.busy, personal.document != nil, personal.failure == nil else { return }
        sheet = PersonalSheet(action: action, revision: personal.value.revision)
    }

    private func completed(_ action: PersonalAction) {
        switch action {
        case .edit(.groups, let index, let copy):
            if index == nil || copy { page = .groups }
        case .edit, .link: page = .servers
        case .chain: page = .chains
        case .remove(let id, _):
            model.settings.updateState { state in
                let key = PersonalLibrary.key(id)
                state.mockSelections["personal"]?[key] = nil
                state.recentChoices?["personal"]?[key] = nil
            }
            if page == nil, model.browsing[model.profile] == PersonalLibrary.key(id) {
                page = .groups
                model.browsing[model.profile] = nil
            }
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
        let configured = data.groups.filter { !$0.id.hasPrefix("personal:") }
        let current = data.groups.first { $0.id == browsed } ?? configured.first
        let displayedPage = page ?? (current == nil ? .servers : nil)
        let personalDetail = current?.id.hasPrefix("personal:") == true
        let active = displayedPage ?? (personalDetail ? .groups : nil)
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
                    groupList(route, configured: configured, current: current, active: active)
                        .frame(width: layout.groupWidth)
                    Divider()
                }
                VStack(spacing: 0) {
                    if compact {
                        compactSelection(configured, current: current, active: active)
                    }
                    if displayedPage == .groups {
                        PersonalGroupList(model: model, route: route, present: present, open: open,
                                          commands: personalCommands)
                    } else if let page = displayedPage {
                        PersonalList(model: model, page: page, present: present).id(page)
                    } else if let current {
                        NodesView(model: model, route: route, group: current, browse: open,
                                  personalCommands: personalCommands(current),
                                  backToGroups: personalDetail ? { page = .groups } : nil)
                            .id(model.profile)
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
        .sheet(item: $nodeDetail) { member in
            MemberDetails(model: model, member: member) { id in
                nodeDetail = nil
                open(id)
            }
        }
        .onChange(of: model.nodeJump, initial: true) { _, node in
            guard let node else { return }
            model.nodeJump = nil
            if personal.catalog?.servers.contains(where: { $0.id == node.id }) == true { page = .servers }
            else if personal.catalog?.chains.contains(where: { $0.id == node.id }) == true { page = .chains }
            nodeDetail = .node(node)
        }
        .onChange(of: model.proxyJump, initial: true) { _, jump in
            guard let jump else { return }
            open(jump)
            model.proxyJump = nil
        }
    }

    private func compactSelection(_ configured: [ProxyGroup], current: ProxyGroup?, active: PersonalPage?) -> some View {
        HStack(spacing: theme.metrics.small) {
            destinations(active: active)
                .fixedSize(horizontal: true, vertical: false)
            addMenu
            Spacer(minLength: 0)
            if !configured.isEmpty {
                WaylinePicker(title: String(localized: "代理分组", table: "Proxies"),
                              selection: Binding(get: { active == nil ? current?.id ?? "" : "" }, set: { open($0) }),
                              choices: configured.map { ($0.id, $0.name) }, style: .compact,
                              fillsWidth: false, placeholder: String(localized: "当前配置"))
            }
        }.padding(.horizontal, theme.metrics.medium).padding(.top, theme.metrics.small)
    }

    private func open(_ group: String) {
        page = nil
        model.browsing[model.profile] = group
    }

    private func groupList(_ route: GlobalRoute, configured: [ProxyGroup], current: ProxyGroup?, active: PersonalPage?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Group {
                HStack { section(String(localized: "我的代理")); Spacer(); addMenu }
                destinations(active: active)
                theme.materials.divider.frame(height: 1).padding(.vertical, theme.metrics.medium)
                section(String(localized: "当前配置"))
            }.padding(.horizontal, theme.metrics.medium)
            WaylineScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(configured) { group in row(group, route: route, current: current) }
                    if configured.isEmpty {
                        WaylineEmptyState(title: String(localized: "暂无策略组", table: "Proxies"),
                                          size: .compact).padding(theme.metrics.small)
                    }
                }
                .padding(.horizontal, theme.metrics.medium)
                .padding(.bottom, theme.metrics.large)
            }
        }.padding(.top, theme.metrics.large)
    }

    private func destinations(active: PersonalPage?) -> some View {
        ForEach(PersonalPage.allCases) { entry in
            Button { page = entry } label: {
                HStack {
                    entry.icon(size: 20)
                    Text(layout.compact ? entry.compactTitle : entry.localizedTitle)
                        .font(theme.fonts.secondaryNavigation).lineLimit(1)
                    if !layout.compact { Spacer() }
                    WaylineCountBadge(entry.count(in: personal.value), inline: true)
                }.padding(.horizontal, layout.compact ? 6 : 10).frame(minHeight: theme.metrics.list.regular)
            }.buttonStyle(.waylineRow)
                .waylineListRow(selected: active == entry, radius: theme.metrics.fieldRadius)
                .accessibilityAddTraits(active == entry ? .isSelected : [])
        }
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
        guard let i = personal.value.groups.firstIndex(where: { PersonalLibrary.key($0.id) == group.id }) else { return nil }
        let id = personal.value.groups[i].id
        return AnyView(Group {
            Button(String(localized: "编辑个人策略组…", table: "Proxies")) { present(.edit(.groups, i)) }
            Button(String(localized: "复制个人策略组…", table: "Proxies")) { present(.edit(.groups, i, copy: true)) }
            Button(String(localized: "删除个人策略组…", table: "Proxies"), role: .destructive) { present(.remove(id, group.name)) }
        })
    }

    private func section(_ label: String) -> some View {
        Text(label).font(theme.fonts.section).padding(.horizontal, 6)
    }

    private func row(_ group: ProxyGroup, route: GlobalRoute, current: ProxyGroup?) -> some View {
        let data = route.selection
        let member = data.selected(group)
        let value = member.map(group.displayName) ?? data.selectionLabel(group)
        let label = member.map { MemberIdentity($0, personal: personal).label(in: group) } ?? MemberLabel(value)
        let active = page == nil && group.id == current?.id
        return Button { open(group.id) } label: {
            HStack(spacing: theme.metrics.small) {
                // Only separate an existing leading emoji for alignment. Keep the full grapheme
                // (including variation selectors, joined sequences and flags) from the source.
                let prefix = group.name.first.flatMap { character in
                    character.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }
                        ? character : nil
                }
                if let prefix {
                    Text(verbatim: String(prefix)).font(theme.fonts.rowIcon).fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: prefix == nil ? group.name : String(group.name.dropFirst()))
                        .font(theme.fonts.secondaryNavigation)
                    label
                        .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: theme.metrics.rowHeight)
        }.buttonStyle(.waylineRow)
            .clipShape(RoundedRectangle(cornerRadius: theme.metrics.fieldRadius))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityLabel(Text(verbatim: group.name)).accessibilityValue(Text(verbatim: value))
            .help(group.name + " · " + value)
            .waylineListRow(selected: active, radius: theme.metrics.fieldRadius)
            .contextMenu {
                Button("设为全局出口") { model.chooseExit("group:" + group.id, for: data.profile, from: data.profile) }
                    .disabled(!route.resolve("group:" + group.id).usable)
                personalCommands(group)
            }
    }
}
