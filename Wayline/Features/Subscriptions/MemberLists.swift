import SwiftUI
import WaylineApplication
import WaylineDomain

enum MemberStatus: String, CaseIterable {
    case all = "全部", retained = "已保留", excluded = "已排除"
}

enum MemberCategory: String, CaseIterable {
    case all = "全部", configurations = "其他配置", personal = "我的代理", groups = "策略组", builtins = "内置"

    init(_ source: GroupMembership.Source) {
        switch source {
        case .configuration: self = .configurations
        case .personal: self = .personal
        case .groups: self = .groups
        case .builtins: self = .builtins
        }
    }

    @MainActor var icon: WaylineSectionIcon {
        switch self {
        case .all: .init("square.stack.3d.up", .blue)
        case .configurations: .init("tray.full", .blue)
        case .personal: .init("person", .indigo)
        case .groups: .policyGroup
        case .builtins: .init("arrow.up.forward.square", .gray)
        }
    }
}

private struct MemberPane<Filters: View, Rows: View>: View {
    @Environment(\.wayline) private var theme
    let title: String
    var count: Int?
    let prompt: String
    @Binding var query: String
    let focus: FocusState<Bool>.Binding
    @Binding var position: ScrollPosition
    @ViewBuilder let filters: () -> Filters
    @ViewBuilder let rows: () -> Rows

    var body: some View {
        VStack(spacing: theme.metrics.small) {
            VStack(alignment: .leading, spacing: theme.metrics.small) {
                HStack(spacing: theme.metrics.medium) {
                    WaylineCardTitle(title: title)
                    if let count { WaylineCountBadge(count, size: .compact) }
                }
                WaylineSearchField(title: prompt, query: $query, focus: focus)
                filters().controlSize(.small).frame(height: 28)
            }.padding(.horizontal, theme.metrics.large).padding(.top, theme.metrics.medium)
            WaylineScrollView {
                LazyVStack(spacing: 0) { rows() }
                    .padding(.horizontal, theme.metrics.large).padding(.bottom, theme.metrics.medium)
            }.scrollPosition($position)
        }.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct MemberHeading: View {
    @Environment(\.wayline) private var theme
    let title: String
    var icon: WaylineSectionIcon?
    var detail: String?
    let collapsed: Bool
    let toggle: () -> Void

    var body: some View {
        WaylineDisclosureHeader(expanded: !collapsed, grouped: true, toggle: toggle) {
            icon
            Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            if let detail { Text(detail).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted) }
        }.help(title)
    }
}

private enum MemberIcon {
    case glyph(RoutingGlyph)
    case region(ServerRegion)

    @MainActor init(_ member: ProxyMember?, personal: PersonalModel) {
        switch member {
        case .direct: self = .glyph(.direct)
        case .reject: self = .glyph(.reject)
        case .group: self = .glyph(.group)
        case .node(let node):
            self = .region(MemberIdentity(.node(node), personal: personal).region ?? .unknown)
        case nil: self = .glyph(.system("exclamationmark.triangle"))
        }
    }
}

private struct MemberLine<Trailing: View>: View {
    @Environment(\.wayline) private var theme
    let name: String
    var icon: MemberIcon?
    var muted = false
    var source: String?
    let separator: Bool
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: theme.metrics.small) {
            Group {
                if case .region(let region) = icon {
                    MemberLabel(name, region: region, size: 21)
                } else {
                    if case .glyph(let glyph) = icon {
                        glyph.icon(21).font(theme.fonts.fieldIcon).frame(width: 22)
                            .foregroundStyle(theme.colors.accent).accessibilityHidden(true)
                    }
                    Text(verbatim: name).truncationMode(.middle)
                }
            }.foregroundStyle(muted ? theme.colors.muted : theme.colors.ink).layoutPriority(1)
            Spacer(minLength: 0)
            if let source {
                Text(verbatim: source).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    .truncationMode(.middle)
            }
            trailing().fixedSize()
        }
        .lineLimit(1).waylineListRow(separator: separator)
        .help([name, source].compactMap { $0 }.joined(separator: " · "))
    }
}

struct AvailableMembers: View {
    @Environment(\.wayline) private var theme
    let personal: PersonalModel
    let membership: GroupMembership
    let options: MemberSettings
    @Binding var query: String
    @Binding var category: MemberCategory
    let focus: FocusState<Bool>.Binding
    let add: (String) -> Void
    @ViewState private var position = ScrollPosition()
    @ViewState private var collapsed = Set<GroupMembership.Source>()

    var body: some View {
        let categories: [MemberCategory] = options.type == "select" ? MemberCategory.allCases : [.all, .configurations, .personal]
        let matches = membership.sections.compactMap { section -> (GroupMembership.Section, [ProxyMember])? in
            guard category == .all || category == MemberCategory(section.id) else { return nil }
            let candidates = query.isEmpty || section.label.localizedCaseInsensitiveContains(query) ? section.members :
                section.members.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.node?.source.localizedCaseInsensitiveContains(query) == true }
            return candidates.isEmpty ? nil : (section, candidates)
        }
        return MemberPane(title: String(localized: "添加成员", table: "Subscriptions"), prompt: String(localized: "搜索节点、名称或来源", table: "Subscriptions"), query: $query, focus: focus, position: $position) {
            WaylineSegments(title: String(localized: "筛选来源", table: "Subscriptions"), values: categories, selection: $category, subdued: true) {
                $0 == .configurations && !options.keepOriginal ? String(localized: "配置") : $0.localizedTitle
            }
        } rows: {
            if matches.isEmpty {
                WaylineEmptyState(title: query.isEmpty ? String(localized: "暂无可添加的成员", table: "Subscriptions") : String(localized: "没有匹配的成员"),
                                  size: .compact, reset: query.isEmpty ? nil : .init(searchOnly: true) { query = "" })
                    .padding(.vertical, theme.metrics.section)
            }
            ForEach(matches, id: \.0.id) { section, members in
                MemberHeading(title: section.label, icon: MemberCategory(section.id).icon,
                              collapsed: collapsed.contains(section.id)) {
                    if !collapsed.insert(section.id).inserted { collapsed.remove(section.id) }
                }.padding(.top, section.id == matches.first?.0.id ? 0 : theme.metrics.small)
                if !collapsed.contains(section.id) {
                    ForEach(members) { member in
                        let selected = membership.selected.contains(member.id)
                        let name = member == .direct ? String(localized: "直连") : member.name
                        Button { add(member.id) } label: {
                            MemberLine(name: name, icon: MemberIcon(member, personal: personal), separator: member.id != members.last?.id) {
                                Image(systemName: selected ? "checkmark" : "plus.circle")
                                    .font(theme.fonts.rowIcon).foregroundStyle(theme.colors.accent).frame(width: 28)
                            }.padding(.leading, 26).contentShape(Rectangle())
                        }.buttonStyle(.waylineRow).disabled(selected)
                            .accessibilityLabel((selected ? String(localized: "已在组内，", table: "Subscriptions") : String(localized: "添加")) + name)
                    }
                }
            }
        }.onChange(of: query) { collapsed.removeAll(); position.scrollTo(edge: .top) }
            .onChange(of: category) { position.scrollTo(edge: .top) }
    }
}

struct SelectedMembers: View {
    @Environment(\.wayline) private var theme
    let document: SourceDocument
    let personal: PersonalModel
    let membership: GroupMembership
    @Binding var options: MemberSettings
    @Binding var query: String
    @Binding var status: MemberStatus
    let focus: FocusState<Bool>.Binding
    @ViewState private var hideOriginals = false
    @ViewState private var hideExtras = false
    @ViewState private var dragScope = UUID()
    @ViewState private var target: String?
    @ViewState private var dragging: String?
    @ViewState private var position = ScrollPosition()

    private func display(_ name: String) -> String { document.hidesName(name) ? "••••" : name }

    var body: some View {
        let excluded = membership.excluded
        let nodeNames = Set(document[.nodes].map(\.title))
        let names = membership.originals.filter { name in
            (status == .all || (status == .excluded) == excluded.contains(name)) &&
                (query.isEmpty || display(name).localizedCaseInsensitiveContains(query))
        }
        let extras = options.additions.filter { id in
            let member = membership.byID[id]
            return status != .excluded && (query.isEmpty || (member?.name ?? String(localized: "成员已失效", table: "Subscriptions")).localizedCaseInsensitiveContains(query)
                || member?.node?.source.localizedCaseInsensitiveContains(query) == true)
        }
        return MemberPane(title: String(localized: "组内成员", table: "Subscriptions"), count: membership.count, prompt: String(localized: "搜索组内成员", table: "Subscriptions"), query: $query, focus: focus, position: $position) {
            HStack(spacing: theme.metrics.small) {
                if options.keepOriginal {
                    WaylineSegments(title: String(localized: "筛选成员", table: "Subscriptions"), values: MemberStatus.allCases, selection: $status,
                                    subdued: true, label: { $0.localizedTitle }).frame(maxWidth: 205)
                    Spacer(minLength: 0)
                    WaylineFilterMenu(title: String(localized: "批量操作", table: "Subscriptions"), style: .inline) {
                        let retained = names.filter { !excluded.contains($0) }
                        let removed = names.filter(excluded.contains)
                        Button(String(localized: "排除匹配的原始成员（\(retained.count)）", table: "Subscriptions")) {
                            membership.setExcluded(true, names: retained, in: &options)
                        }.disabled(retained.isEmpty)
                        Button(String(localized: "恢复匹配的原始成员（\(removed.count)）", table: "Subscriptions")) {
                            membership.setExcluded(false, names: removed, in: &options)
                        }.disabled(removed.isEmpty)
                    }.foregroundStyle(theme.colors.accent).disabled(names.isEmpty).fixedSize()
                } else {
                    Text("拖动成员可调整顺序", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                }
            }
        } rows: {
            if !extras.isEmpty {
                MemberHeading(title: options.keepOriginal ? String(localized: "额外成员", table: "Subscriptions") : String(localized: "指定成员", table: "Subscriptions"), detail: "\(extras.count)",
                              collapsed: hideExtras) { hideExtras.toggle() }
                if !hideExtras {
                    ForEach(extras, id: \.self) { id in
                        additional(id, separator: id != extras.last)
                    }
                }
            }
            if !names.isEmpty {
                MemberHeading(title: document.local ? String(localized: "原始成员", table: "Subscriptions") : String(localized: "订阅成员", table: "Subscriptions"),
                              detail: "\(membership.originals.count - excluded.count) / \(membership.originals.count)",
                              collapsed: hideOriginals) { hideOriginals.toggle() }
                    .padding(.top, extras.isEmpty ? 0 : theme.metrics.small)
                if !hideOriginals {
                    ForEach(names, id: \.self) { name in
                        let removed = excluded.contains(name)
                        let icon: MemberIcon? = nodeNames.contains(name) && !document.hidesName(name)
                            ? .region(.identify(name: name)) : nil
                        MemberLine(name: display(name), icon: icon, muted: removed, separator: name != names.last) {
                            if removed {
                                Button("恢复") { membership.setExcluded(false, names: [name], in: &options) }
                                    .buttonStyle(.waylineGhost).controlSize(.small)
                                    .accessibilityLabel(String(localized: "恢复") + display(name))
                            } else {
                                minus(String(localized: "排除", table: "Subscriptions") + display(name)) { membership.setExcluded(true, names: [name], in: &options) }
                            }
                        }.padding(.leading, 26)
                    }
                }
            }
            if names.isEmpty && extras.isEmpty {
                WaylineEmptyState(title: emptyMessage, size: .compact, reset: query.isEmpty ? nil : .init(searchOnly: true) { query = "" })
                    .padding(.vertical, theme.metrics.section)
            }
        }
        .onChange(of: query) { hideOriginals = false; hideExtras = false; position.scrollTo(edge: .top) }
        .onChange(of: status) { hideOriginals = false; hideExtras = false; position.scrollTo(edge: .top) }
        .onChange(of: options.additions.count) { old, new in
            if new > old { hideExtras = false; position.scrollTo(edge: .top) }
        }
    }

    private var emptyMessage: String {
        if !query.isEmpty { return String(localized: "没有匹配的成员") }
        if status == .excluded { return String(localized: "没有已排除的成员", table: "Subscriptions") }
        if status == .retained { return String(localized: "没有已保留的成员", table: "Subscriptions") }
        return membership.dynamic ? String(localized: "成员由动态来源和筛选条件决定", table: "Subscriptions") : String(localized: "从「添加成员」选择要加入的成员", table: "Subscriptions")
    }

    private func minus(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "minus.circle").font(theme.fonts.rowIcon)
                .frame(width: 28, height: 28).foregroundStyle(theme.colors.muted)
        }.buttonStyle(.plain).accessibilityLabel(title).help(title)
    }

    private func additional(_ id: String, separator: Bool) -> some View {
        let member = membership.byID[id]
        let name = member == .direct ? String(localized: "直连") : member?.name ?? String(localized: "成员已失效", table: "Subscriptions")
        let sortable = options.additions.count > 1 && query.isEmpty
        return HStack(spacing: theme.metrics.small) {
            if sortable {
                HStack(spacing: 3) {
                    ForEach(0..<2) { _ in
                        VStack(spacing: 3) {
                            ForEach(0..<3) { _ in Circle().frame(width: 3, height: 3) }
                        }
                    }
                }
                .foregroundStyle(theme.colors.muted).frame(width: 18, height: 28).contentShape(Rectangle())
                .focusable().onKeyPress(.upArrow) { move(id, by: -1); return .handled }
                .onKeyPress(.downArrow) { move(id, by: 1); return .handled }
                .accessibilityElement().accessibilityLabel(String(localized: "调整顺序，") + name)
                .help(String(localized: "拖动排序，或用上下方向键移动", table: "Subscriptions"))
                .onDrag {
                    dragging = id
                    return NSItemProvider(object: dragScope.uuidString as NSString)
                }
            } else { Color.clear.frame(width: 18, height: 1) }
            MemberLine(name: name, icon: MemberIcon(member, personal: personal),
                       source: member?.node?.source ?? member?.kind, separator: separator) {
                minus(String(localized: "移除\(name)")) { options.additions.removeAll { $0 == id } }
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            if sortable {
                Button("上移") { move(id, by: -1) }.disabled(options.additions.first == id)
                Button("下移") { move(id, by: 1) }.disabled(options.additions.last == id)
            }
        }
        .overlay(alignment: dropBelow(id) ? .bottom : .top) {
            if target == id && dragging != id { theme.colors.accent.frame(height: 2) }
        }
        .dropDestination(for: String.self) { items, _ in
            defer { dragging = nil; target = nil }
            guard sortable, items == [dragScope.uuidString], let dragging,
                  let from = options.additions.firstIndex(of: dragging),
                  let to = options.additions.firstIndex(of: id), from != to else { return false }
            options.additions.move(fromOffsets: [from], toOffset: from < to ? to + 1 : to)
            return true
        } isTargeted: { over in
            if over && sortable { target = id } else if target == id { target = nil }
        }
    }

    private func dropBelow(_ id: String) -> Bool {
        guard target == id, let dragging, let from = options.additions.firstIndex(of: dragging),
              let to = options.additions.firstIndex(of: id) else { return false }
        return from < to
    }

    private func move(_ id: String, by offset: Int) {
        guard let i = options.additions.firstIndex(of: id), options.additions.indices.contains(i + offset) else { return }
        options.additions.swapAt(i, i + offset)
    }
}
