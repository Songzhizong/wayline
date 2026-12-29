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

    @ViewState private var mine = false
    @ViewState private var page: PersonalPage?
    @ViewState private var configuredScroll = ProxyScrollOffsets()
    @ViewState private var personalScroll = ProxyScrollOffsets()
    private var offsets: ProxyScrollOffsets { mine ? personalScroll : configuredScroll }
    @ViewState private var sheet: PersonalSheet?
    private var personal: PersonalModel { model.personal }
    private func present(_ action: PersonalAction) {
        guard !personal.busy, personal.document != nil, personal.failure == nil else { return }
        sheet = PersonalSheet(action: action, revision: personal.value.revision)
    }

    private func completed(_ action: PersonalAction) {
        switch action {
        case .edit(.groups, let index, let copy):
            if index == nil || copy, let added = personal.value.groups.last { open(PersonalLibrary.key(added.id)) }
        case .edit, .link: show(.servers)
        case .chain: show(.chains)
        case .remove(let id, _):
            model.settings.updateState { state in
                let key = PersonalLibrary.key(id)
                state.mockSelections["personal"]?[key] = nil
                state.recentChoices?["personal"]?[key] = nil
            }
            if model.browsing["personal"] == PersonalLibrary.key(id) {
                model.browsing["personal"] = nil
            }
        }
    }

    private var addMenu: some View {
        Menu {
            Button(String(localized: "添加代理服务器…", table: "Proxies")) { present(.edit(.nodes, nil)) }
            Button(String(localized: "引用配置节点…", table: "Proxies")) { present(.link(nil)) }
            Button(String(localized: "新建代理链…", table: "Proxies")) { present(.chain(nil)) }
            if layout.compact { createGroup }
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
        let groups = mine ? personal.groups : data.groups.filter { !$0.id.hasPrefix("personal:") }
        let browsed = model.browsing[mine ? "personal" : data.profile]
        let resource = mine ? page : nil
        let current = resource == nil ? groups.first { $0.id == browsed } ?? groups.first : nil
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
                    VStack(spacing: theme.metrics.medium) {
                        segments.padding(.horizontal, theme.metrics.medium)
                        groupList(route, groups: groups, current: current, resource: resource)
                    }.padding(.top, theme.metrics.large).frame(width: layout.groupWidth)
                    Divider()
                }
                VStack(spacing: 0) {
                    if compact {
                        compactSelection(groups, current: current, resource: resource)
                    }
                    if let resource {
                        PersonalList(model: model, page: resource, present: present, offsets: offsets)
                            .id(resource)
                    } else if let current {
                        NodesView(model: model, route: route, group: current, browse: open,
                                  personalCommands: personalCommands(current, route: route), offsets: offsets)
                            .id(current.id)
                    } else {
                        WaylineEmptyState(title: String(localized: "暂无策略组", table: "Proxies"),
                            detail: mine ? String(localized: "将服务器和代理链加入策略组，即可在分流规则中选择该组作为出口。", table: "Proxies") : nil) {
                            if mine { createGroup.buttonStyle(.waylinePrimary) }
                        }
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
            if personal.catalog?.servers.contains(where: { $0.id == node.id }) == true { show(.servers) }
            else if personal.catalog?.chains.contains(where: { $0.id == node.id }) == true { show(.chains) }
            nodeDetail = .node(node)
        }
        .onChange(of: model.proxyJump, initial: true) { _, jump in
            guard let jump else { return }
            open(jump)
            model.proxyJump = nil
        }
    }

    private var segments: some View {
        WaylineSegments(title: String(localized: "代理分组", table: "Proxies"),
                        values: [false, true], selection: $mine) {
            $0 ? String(localized: "我的代理") : String(localized: "当前配置")
        }
    }

    private var createGroup: some View {
        Button(String(localized: "新建个人策略组…", table: "Proxies"), systemImage: "plus") {
            present(.edit(.groups, nil))
        }.disabled(personal.busy || personal.document == nil || personal.failure != nil)
    }

    private func compactSelection(_ groups: [ProxyGroup], current: ProxyGroup?, resource: PersonalPage?) -> some View {
        let resources: [(String, String)] = mine ? PersonalPage.allCases.map { ($0.rawValue, $0.localizedTitle) } : []
        let choices = resources + groups.map { ($0.id, $0.name) }
        return HStack(spacing: theme.metrics.small) {
            segments.frame(width: 220)
            if !choices.isEmpty {
                WaylinePicker(title: String(localized: "代理分组", table: "Proxies"),
                              selection: Binding(get: { resource?.rawValue ?? current?.id ?? "" }, set: { id in
                                  if mine, let entry = PersonalPage(rawValue: id) { show(entry) }
                                  else { open(id) }
                              }), choices: choices, style: .compact, placeholder: String(localized: "暂无策略组", table: "Proxies"))
            }
            if mine { addMenu }
        }.padding(.horizontal, theme.metrics.medium).padding(.top, theme.metrics.small)
    }

    private func show(_ entry: PersonalPage) {
        mine = true
        page = entry
    }

    private func open(_ group: String) {
        mine = group.hasPrefix("personal:")
        if mine { page = nil }
        model.browsing[model.global.selection.scope(for: group)] = group
    }

    private func groupList(_ route: GlobalRoute, groups: [ProxyGroup], current: ProxyGroup?, resource: PersonalPage?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if mine {
                Group {
                    HStack { section(String(localized: "代理资源", table: "Proxies")); Spacer(); addMenu }
                    ForEach(PersonalPage.allCases) { entry in
                        Button { show(entry) } label: {
                            HStack {
                                entry.icon(size: 20)
                                Text(entry.localizedTitle).font(theme.fonts.secondaryNavigation).lineLimit(1)
                                Spacer()
                                WaylineCountBadge(entry.count(in: personal.value), inline: true)
                            }.padding(.horizontal, 10).frame(minHeight: theme.metrics.list.regular)
                        }.buttonStyle(.waylineRow)
                            .waylineListRow(selected: resource == entry, radius: theme.metrics.fieldRadius)
                            .accessibilityAddTraits(resource == entry ? .isSelected : [])
                    }
                    theme.materials.divider.frame(height: 1).padding(.vertical, theme.metrics.medium)
                    HStack {
                        section(String(localized: "个人策略组"))
                        Spacer()
                        createGroup.labelStyle(.iconOnly).buttonStyle(.waylineIcon).controlSize(.small)
                            .help(String(localized: "新建个人策略组…", table: "Proxies"))
                    }
                }.padding(.horizontal, theme.metrics.medium)
            }
            WaylineScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(groups) { group in row(group, route: route, current: current) }
                }
                .padding(.horizontal, theme.metrics.medium)
                .padding(.bottom, theme.metrics.large)
            }
            .modifier(ProxyScrollMemory(offsets: offsets, key: mine ? "personal" : model.profile, sidebar: true))
            .id(mine ? "personal" : model.profile)
        }
    }

    private func personalCommands(_ group: ProxyGroup, route: GlobalRoute) -> AnyView? {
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
            globalExit(group, route: route)
            Divider()
            Button(String(localized: "编辑个人策略组…", table: "Proxies")) { present(.edit(.groups, i)) }
            Button(String(localized: "复制个人策略组…", table: "Proxies")) { present(.edit(.groups, i, copy: true)) }
            Button(String(localized: "删除个人策略组…", table: "Proxies"), role: .destructive) { present(.remove(id, group.name)) }
        })
    }

    private func globalExit(_ group: ProxyGroup, route: GlobalRoute) -> some View {
        let profile = route.selection.profile
        return Button("设为全局出口") { model.chooseExit("group:" + group.id, for: profile, from: profile) }
            .disabled(!route.resolve("group:" + group.id).usable)
    }

    private func section(_ label: String) -> some View {
        Text(label).font(theme.fonts.section).padding(.horizontal, 6)
    }

    private func row(_ group: ProxyGroup, route: GlobalRoute, current: ProxyGroup?) -> some View {
        let data = route.selection
        let member = mine ? nil : data.selected(group)
        let value = mine ? String(localized: "\(group.mode.localizedTitle) · \(group.members.count) 个成员", table: "Nodes")
                         : member.map(group.displayName) ?? data.selectionLabel(group)
        let label = member.map { MemberIdentity($0, personal: personal).label(in: group) } ?? MemberLabel(value)
        let active = group.id == current?.id
        return Button { open(group.id) } label: {
            HStack(spacing: theme.metrics.small) {
                // Only separate an existing leading emoji for alignment. Keep the full grapheme
                // (including variation selectors, joined sequences and flags) from the source.
                let prefix = mine ? nil : group.name.first.flatMap { character in
                    character.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }
                        ? character : nil
                }
                if mine { PersonalGroupIcon(mode: group.mode) }
                else if let prefix {
                    Text(verbatim: String(prefix)).font(theme.fonts.rowIcon).fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: prefix == nil ? group.name : String(group.name.dropFirst()))
                        .font(theme.fonts.secondaryNavigation)
                    label.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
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
                if !mine { globalExit(group, route: route) }
                personalCommands(group, route: route)
            }
    }
}
