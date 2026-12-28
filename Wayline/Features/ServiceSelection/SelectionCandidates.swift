import SwiftUI
import WaylineDomain
import WaylineApplication

struct SelectionCandidates: View {
    @Environment(\.wayline) private var theme
    @Bindable var run: SelectionSession
    let narrow: Bool
    let short: Bool
    @Binding var selectedTab: Bool
    let focus: FocusState<Bool>.Binding
    @ViewState private var query = ""
    @ViewState private var regions = Set<String>()
    @ViewState private var protocols = Set<String>()
    @ViewState private var statuses = Set<Int>()
    @ViewState private var collapsed = Set<String>()
    @ViewState private var favorites = false
    @ViewState private var order = 0
    @ViewState private var custom = false
    @ViewState private var count = "5"
    @ViewState private var browsing: String?

    private var model: OverviewModel { run.model }
    private var scopes: [(String, String)] {
        var result = [("all", selectionText("全部来源"))]
        if run.initialIDs != nil { result.append(("scope", selectionText("带入的范围"))) }
        if let group = run.group { result.append(("group", group.name)) }
        result += [("stars", selectionText("收藏")), ("recent", selectionText("本组最近使用")), ("nodes", selectionText("全部节点"))]
        result += model.configurations.map { ($0.key, $0.label) }
        result += [("personal", selectionText("我的代理")), ("groups", String(localized: "策略组"))]
        if let browsing, let group = model.proxies.groups.first(where: { $0.id == browsing }) { result.append(("inside", group.name)) }
        return result
    }

    private func identity(_ item: SelectionChoice) -> MemberIdentity { MemberIdentity(item.member, personal: model.personal) }
    private func region(_ item: SelectionChoice) -> String { (identity(item).region ?? .unknown).regionLabel }
    private func status(_ item: SelectionChoice) -> Int {
        if !run.normalDelay(item.id) { return 4 }
        switch model.nodes.measurementStatus(item.id, speed: model.settings.settings.kernel.speedTest) {
        case .normal: return 1
        case .slow: return 2
        case .timeout, .failure: return 3
        case nil: return 4
        }
    }

    private var recent: [String] {
        guard let group = run.group, group.mode == .select else { return [] }
        return model.proxies.recentChoices(in: group.id).compactMap { entry in
            group.member(id: entry.id).flatMap { model.globalID(for: $0) }
        }
    }

    private func ordered(_ ids: [String]) -> [SelectionChoice] {
        let byID = Dictionary(run.catalog.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        return ids.compactMap { seen.insert($0).inserted ? byID[$0] : nil }
    }

    private var filtered: [SelectionChoice] {
        let source: [SelectionChoice]
        switch run.scope {
        case "scope": source = ordered(run.initialIDs ?? [])
        case "group", "inside":
            let group = run.scope == "group" ? run.group : model.proxies.groups.first { $0.id == browsing }
            source = ordered(group?.members.compactMap { model.globalID(for: $0) } ?? [])
        case "recent": source = ordered(recent)
        case "stars": source = run.catalog.filter { model.nodes.favorites.contains($0.id) }
        case "nodes": source = run.catalog.filter { !$0.reference }
        case "all": source = run.catalog
        default: source = run.catalog.filter { $0.owner == run.scope }
        }
        var list = source.filter { item in
            if favorites && !model.nodes.favorites.contains(item.id) { return false }
            if !regions.isEmpty && !regions.contains(region(item)) { return false }
            if !protocols.isEmpty && !protocols.contains(identity(item).kind) { return false }
            if !statuses.isEmpty {
                let state = status(item)
                if !statuses.contains(state) && !(statuses.contains(0) && [1, 2].contains(state)) { return false }
            }
            return query.isEmpty || [item.name, item.source, region(item), identity(item).kind].contains { $0.localizedCaseInsensitiveContains(query) }
        }
        switch order {
        case 1: list.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case 2: list.sort { (run.delay($0.id) ?? .max) < (run.delay($1.id) ?? .max) }
        case 3: list.sort { region($0) < region($1) }
        default: break
        }
        return list
    }

    var body: some View {
        let list = filtered
        VStack(spacing: 8) {
            if narrow {
                WaylineSegments(title: selectionText("出口"), values: [false, true], selection: $selectedTab) {
                    $0 ? selectionText("已选出口") + "  \(run.selected.count)" : selectionText("候选出口")
                }.controlSize(.small)
            }
            HStack(spacing: 0) {
                // Keep the native scroll views alive when switching compact tabs.
                candidates(list).frame(maxWidth: .infinity).selectionPane(hidden: narrow && selectedTab)
                if !narrow { Divider() }
                chosen.frame(maxWidth: narrow ? .infinity : 312).selectionPane(hidden: narrow && !selectedTab)
            }.waylineCardSurface(.dialogList)
        }
        .alert(selectionText("按常规延迟加入前 N 个"), isPresented: $custom) {
            TextField("N", text: $count)
            Button("取消", role: .cancel) {}
            Button(selectionText("加入")) { addFastest(list, n: Int(count) ?? 0) }.disabled((Int(count) ?? 0) < 1)
        } message: { Text(selectionText("仅从筛选结果加入已有有效成绩的节点，不补测。")) }
    }

    private func candidates(_ list: [SelectionChoice]) -> some View {
        let groups = Dictionary(grouping: list, by: \.owner)
        var seen = Set<String>()
        let keys = list.map(\.owner).filter { seen.insert($0).inserted }
        let selected = Set(run.selected.map(\.key))
        return VStack(alignment: .leading, spacing: 7) {
            if !narrow {
                HStack {
                    Text(selectionText("候选出口")).font(theme.fonts.cardTitle)
                    Spacer()
                    batch(list)
                }.padding(.horizontal, 12)
            }
            WaylineSearchField(title: selectionText("搜索节点、来源、地区或协议"), query: $query, size: .compact, focus: focus)
                .padding(.horizontal, 12)
            HStack {
                WaylinePicker(title: selectionText("来源"), selection: $run.scope, choices: scopes, style: .compact)
                if !narrow { regionMenu }
                filters
                if narrow { batch(list) }
            }.padding(.horizontal, 12)
            if !short && (!regions.isEmpty || !protocols.isEmpty || !statuses.isEmpty || favorites) {
                HStack {
                    Text((regions.sorted() + protocols.sorted() + statuses.sorted().map { statusNames[$0] } +
                          (favorites ? [selectionText("收藏")] : [])).joined(separator: " · "))
                        .lineLimit(1).foregroundStyle(theme.colors.muted)
                    Spacer()
                    WaylineClearFilters { clear() }
                }.font(theme.fonts.caption).padding(.horizontal, 12)
            }
            if list.isEmpty {
                WaylineEmptyState(title: selectionText("没有匹配的出口"), symbol: "network", reset: .init { clear(); run.scope = "all" })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                WaylineScrollView {
                    LazyVStack(spacing: 0) {
                        if order == 0 && !["group", "inside", "recent", "scope"].contains(run.scope) {
                            ForEach(keys, id: \.self) { key in
                                if let rows = groups[key], let first = rows.first {
                                    Button {
                                        if !collapsed.insert(key).inserted { collapsed.remove(key) }
                                    } label: {
                                        HStack {
                                            Image(systemName: collapsed.contains(key) ? "chevron.right" : "chevron.down")
                                            Image(systemName: "square.stack.3d.up")
                                            Text(key == "groups" ? String(localized: "策略组") : first.source).fontWeight(.medium)
                                            Spacer()
                                            Text(String(rows.count)).foregroundStyle(theme.colors.muted)
                                        }.padding(.horizontal, 8).frame(height: 26)
                                            .background(theme.colors.muted.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
                                    }.buttonStyle(.waylineRow).lineLimit(1)
                                    if !collapsed.contains(key) {
                                        ForEach(rows) { row($0, selected: selected.contains($0.key), source: false) }
                                    }
                                }
                            }
                        } else {
                            ForEach(list) { row($0, selected: selected.contains($0.key), source: true) }
                        }
                    }.padding(.horizontal, 12)
                }
            }
            Divider()
            HStack {
                Button(selectionText("添加直连对照（绕过代理）"), systemImage: "plus.circle") { run.add([.direct]) }
                    .buttonStyle(.waylineGhost).disabled(selected.contains(ProxyMember.direct.id))
                if run.original == ProxyMember.direct.id { Image(systemName: "scope").help(selectionText("原检测出口")) }
            }.padding(.horizontal, 10)
        }.padding(.vertical, 10)
    }

    private func row(_ item: SelectionChoice, selected: Bool, source: Bool) -> some View {
        let identity = identity(item)
        let duplicate = selected && !run.selected.contains { $0.id == item.id }
        let detail = duplicate ? selectionText("相同路径已加入") : item.reason ?? (source ? item.source : nil)
        let label = [identity.title, detail].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 6) {
            HStack(spacing: 4) {
                Toggle(label, isOn: Binding(get: { selected }, set: { _ in run.toggle(item) }))
                    .waylineCheckbox(.compact).labelsHidden()
                Button { run.toggle(item) } label: {
                    HStack(spacing: 6) {
                        if item.reference { Image(systemName: "square.3.layers.3d") }
                        else { identity.icon(18) }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(identity.title).truncationMode(.middle)
                            if let detail {
                                Text(detail).font(theme.fonts.caption)
                                    .foregroundStyle(duplicate || item.reason != nil ? Color.primary : theme.colors.muted)
                            }
                        }
                        if item.id == run.currentID { Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.colors.success) }
                        if item.id == run.original { Image(systemName: "scope").help(selectionText("原检测出口")) }
                        if model.nodes.favorites.contains(item.id) { Image(systemName: "star.fill").foregroundStyle(theme.colors.warning) }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusable(false).accessibilityHidden(true)
            }.disabled(item.reason != nil || duplicate)
            if case .group(let key, _) = item.member {
                Button(selectionText("查看成员")) { browsing = key; run.scope = "inside" }.buttonStyle(.waylineGhost)
            } else {
                if !narrow { Text(identity.kind).foregroundStyle(theme.colors.muted).frame(width: 68) }
                Text(run.delayLabel(item.id))
                    .monospacedDigit().frame(width: 72, alignment: .trailing)
            }
        }.lineLimit(1).font(theme.fonts.compactBody).padding(.vertical, 5)
            .help([item.name, item.source, item.reason].compactMap { $0 }.joined(separator: " · "))
    }

    private var chosen: some View {
        VStack(spacing: 8) {
            HStack {
                Text(selectionText("已选出口")).font(theme.fonts.cardTitle)
                Text(String(run.selected.count)).foregroundStyle(theme.colors.muted)
                Spacer()
                Button("清空") { run.selected = [] }.buttonStyle(.waylineGhost).disabled(run.selected.isEmpty)
            }.padding(.horizontal, 12)
            WaylineScrollView {
                LazyVStack(spacing: 0) {
                    if run.selected.isEmpty {
                        Text(selectionText("勾选候选出口，或单独添加参考路径。")).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    }
                    ForEach(run.selected) { item in
                        HStack {
                            ChoiceLabel(item: item, model: model, subtitle: true)
                            Spacer(minLength: 0)
                            Button(selectionText("移除"), systemImage: "minus.circle") { run.toggle(item) }
                                .labelStyle(.iconOnly).buttonStyle(.waylineIcon)
                        }.padding(.vertical, 7)
                        Divider()
                    }
                }.padding(.horizontal, 12)
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Toggle(selectionText("同时检测当前路径"), isOn: $run.current).waylineCheckbox()
                Text(selectionText("按当前分流访问，可能直连")).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12)
        }.padding(.vertical, 10)
    }

    private func clear() {
        regions = []; statuses = []; protocols = []; favorites = false; query = ""; collapsed = []
    }

    private var statusNames: [String] { ["有响应", "低延迟", "高延迟", "异常", "未测速"].map(selectionText) }
    private var regionMenu: some View {
        WaylineFilterMenu(title: regions.isEmpty ? selectionText("所有地区") : selectionText("地区") + " \(regions.count)") {
            regionOptions
        }
    }
    @ViewBuilder private var regionOptions: some View {
        ForEach(Set(run.catalog.map(region)).sorted(), id: \.self) { name in
            Toggle(name, isOn: $regions.includes(name))
        }
    }
    private var filters: some View {
        let n = statuses.count + protocols.count + (favorites ? 1 : 0) + (narrow ? regions.count : 0)
        return WaylineFilterMenu(title: selectionText("筛选") + (n > 0 ? " \(n)" : "")) {
            if narrow { Menu(selectionText("地区")) { regionOptions } }
            Menu(selectionText("协议")) {
                ForEach(Set(run.catalog.map { identity($0).kind }).sorted(), id: \.self) { title in
                    Toggle(title, isOn: $protocols.includes(title))
                }
            }
            Menu(selectionText("测速状态")) {
                ForEach(statusNames.indices, id: \.self) { i in Toggle(statusNames[i], isOn: $statuses.includes(i)) }
            }
            Toggle(selectionText("仅收藏"), isOn: $favorites)
            Menu(selectionText("排序")) {
                Picker(selectionText("排序"), selection: $order) {
                    ForEach(0..<4, id: \.self) { i in Text(selectionText(["原始顺序", "名称", "常规延迟", "地区"][i])).tag(i) }
                }.pickerStyle(.inline).labelsHidden()
            }
            Divider()
            Button("清除筛选") { clear() }
        }
    }
    private func batch(_ list: [SelectionChoice]) -> some View {
        let current = run.additions(ordered([run.currentID].compactMap { $0 }))
        let stars = run.additions(run.catalog.filter { !$0.reference && model.nodes.favorites.contains($0.id) })
        let history = run.additions(ordered(recent).filter { !$0.reference })
        let matches = run.additions(list.filter { !$0.reference })
        return WaylineFilterMenu(title: selectionText("批量加入")) {
            addButton("加入当前节点", "plus", current)
            addButton("加入全部来源的收藏节点", "star", stars)
            addButton("加入当前组最近使用", "clock", history)
            Divider()
            addButton("加入筛选结果", "line.3.horizontal.decrease", matches)
            Button(selectionText("按常规延迟加入前 5 个"), systemImage: "speedometer") { addFastest(list, n: 5) }
            Button(selectionText("按常规延迟加入前 N 个"), systemImage: "square.stack.3d.up") { custom = true }
            Divider()
            Text(selectionText("仅从筛选结果加入已有有效成绩的节点，不补测。"))
        }.fixedSize()
    }
    private func addButton(_ title: String, _ icon: String, _ choices: [SelectionChoice]) -> some View {
        Button(selectionText(title) + " (\(choices.count))", systemImage: icon) { run.add(choices) }
            .disabled(choices.isEmpty)
    }

    private func addFastest(_ list: [SelectionChoice], n: Int) {
        var keys = Set<String>()
        let values = list.filter { !$0.reference && $0.reason == nil && run.delay($0.id) != nil }
            .sorted { (run.delay($0.id) ?? .max) < (run.delay($1.id) ?? .max) }
            .filter { keys.insert($0.key).inserted }
        run.add(Array(values.prefix(max(0, n))))
    }
}

private extension Binding {
    func includes<T: Hashable & Sendable>(_ key: T) -> Binding<Bool> where Value == Set<T> {
        Binding<Bool>(get: { wrappedValue.contains(key) }, set: { value in
            if value { wrappedValue.insert(key) } else { wrappedValue.remove(key) }
        })
    }
}

struct ChoiceLabel: View {
    let item: SelectionChoice
    let model: OverviewModel
    var subtitle = false

    var body: some View {
        let identity = MemberIdentity(item.member, personal: model.personal)
        HStack(spacing: 7) {
            if item.reference { Image(systemName: "arrow.triangle.branch").foregroundStyle(Color.accentColor) }
            else if item.member.kind == "代理链" { Image(systemName: "link").foregroundStyle(Color.accentColor) }
            else { identity.icon(20) }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.reference ? item.name : identity.title).fontWeight(.medium).truncationMode(.middle)
                if subtitle {
                    Text(item.reason ?? item.source).font(.caption).foregroundStyle(.secondary)
                }
            }
        }.lineLimit(1).help(item.name + " · " + item.source)
    }
}

private extension View {
    func selectionPane(hidden: Bool) -> some View {
        frame(width: hidden ? 480 : nil)
            .frame(width: hidden ? 0 : nil)
            .opacity(hidden ? 0 : 1)
            .disabled(hidden).allowsHitTesting(!hidden).accessibilityHidden(hidden)
    }
}
