import SwiftUI
import WaylineDomain

enum PersonalGroupTab: CaseIterable {
    case members, settings, yaml

    var title: String {
        switch self {
        case .members: String(localized: "成员选择", table: "Proxies")
        case .settings: String(localized: "更多设置", table: "Subscriptions")
        case .yaml: "YAML"
        }
    }
}

struct GroupForm: View {
    struct Personal {
        let tab: Binding<PersonalGroupTab>
        let sources: Binding<[UUID]>
        let nodes: Binding<[String:PersonalLibrary.GroupNode]>
        let followGlobal: Binding<Bool>
    }

    @Environment(\.wayline) private var theme
    let document: SourceDocument
    let index: Int?
    let readOnly: Bool
    @Binding var values: [String:String]
    @Binding var draft: GroupDraft
    var personal: Personal?
    var localOptions: Binding<MemberSettings>?
    @Environment(OverviewModel.self) private var model
    @ViewState private var advanced = false
    @ViewState private var regex = false
    @ViewState private var revealURL = false
    @ViewState private var excluded = Set<String>()
    @ViewState private var candidates = [String]()
    @ViewState private var labels = [String:String]()
    @ViewState private var choosing = false
    @ViewState private var query = ""
    @ViewState private var scope = "全部"

    private var type: String { values["type"] ?? "" }
    @ViewState private var nodes = [String:SourceRow]()
    @ViewState private var known = Set<String>()
    @ViewState private var matches = [String]()
    private var members: [GroupDraft.Member] { draft.members }
    private var allProviders: Bool { GroupSettings.includes("include-all-providers", values) }
    private var allNodes: Bool { GroupSettings.includes("include-all-proxies", values) }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { next in
            var fields = values
            draft.change(key, to: next, fields: &fields)
            values = fields
        })
    }

    private func simple(_ value: String) -> Bool {
        !value.contains { "\\^$.?+*[](){}:,，、".contains($0) || $0.asciiValue == 96 }
    }

    @ViewBuilder private func filterField(_ key: String, _ title: String) -> some View {
        let value = binding(key)
        if readOnly || regex || !simple(value.wrappedValue) {
            field(key, title, String(localized: "正则表达式", table: "Subscriptions"))
        } else {
            DialogField(title: title, text: Binding(get: {
                value.wrappedValue.replacingOccurrences(of: "|", with: "、")
            }, set: { input in
                value.wrappedValue = input.components(separatedBy: CharacterSet(charactersIn: ",，、"))
                    .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "|")
            }), prompt: String(localized: "多个关键词用逗号分隔，如 美国、US", table: "Subscriptions"))
        }
    }

    private func detail(_ title: String, _ text: String) -> some View {
        WaylineInfoRow(title, value: document.hidesName(text) ? "••••" : text)
            .textSelection(.enabled)
    }

    @ViewBuilder private func field(_ key: String, _ title: String, _ prompt: String = String(localized: "可选")) -> some View {
        if readOnly {
            if let text = values[key], !text.isEmpty {
                if key == "name" && document[.groups].contains(where: { $0.key(.groups) == text && $0.title == "••••" }) {
                    detail(title, "••••")
                } else if key == "url" {
                    HStack {
                        Text(title).foregroundStyle(theme.colors.muted)
                        Spacer()
                        Text(revealURL ? text : "••••••").textSelection(.enabled)
                        Button { revealURL.toggle() } label: {
                            Image(systemName: revealURL ? "eye.slash" : "eye")
                        }.buttonStyle(.waylineIcon).controlSize(.small).accessibilityLabel(String(localized: "显示或隐藏测试地址", table: "Subscriptions"))
                    }
                } else { detail(title, text) }
            }
        } else {
            DialogField(title: title, text: binding(key), prompt: prompt,
                        secret: key == "url" || document.hidesName(values[key] ?? ""), autofocus: key == "name",
                        numeric: ["interval", "tolerance", "timeout", "max-failed-times"].contains(key))
        }
    }

    @ViewBuilder private func flag(_ key: String, _ title: String, defaultOn: Bool = false) -> some View {
        let all = key.hasPrefix("include-all-") && values["include-all"] == "true"
        if readOnly {
            if all || values[key] != nil { detail(title, all ? String(localized: "已开启") : NodeFlag(values[key]).localizedTitle) }
        } else {
            Toggle(title, isOn: Binding(get: { all || (values[key].map { $0 == "true" } ?? defaultOn) },
                                         set: { binding(key).wrappedValue = String($0) }))
                .waylineSwitch(fillsWidth: true)
        }
    }

    private var hasSettings: Bool {
        allNodes || ["strategy", "hash-key", "filter", "exclude-filter", "exclude-type", "interval",
                     "tolerance", "timeout", "max-failed-times", "expected-status", "empty-fallback"]
            .contains { !(values[$0] ?? "").isEmpty }
            || ["disable-udp", "hidden"].contains { values[$0] == "true" } || values["lazy"] == "false"
    }

    private func tabs(_ selection: Binding<PersonalGroupTab>) -> some View {
        let configured = hasSettings
        return WaylineSegments(title: String(localized: "编辑方式"), values: PersonalGroupTab.allCases,
                               selection: selection, label: { tab in
            tab == .settings && configured ? tab.title + " · " + String(localized: "已配置") : tab.title
        }) { tab in
            HStack(spacing: 6) {
                if tab == .yaml { Image(systemName: "chevron.left.forwardslash.chevron.right") }
                Text(tab.title)
                if tab == .settings && configured {
                    Circle().fill(theme.colors.accent).frame(width: 6, height: 6)
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: personal == nil ? theme.metrics.large : theme.metrics.medium) {
            if let personal {
                let tab = personal.tab.wrappedValue
                Group {
                    identity.disabled(tab == .yaml)
                    tabs(personal.tab)
                    PersonalGroupMembers(model: model.personal, tab: tab, excluded: excluded,
                                         sources: personal.sources.wrappedValue, followGlobal: personal.followGlobal.wrappedValue, values: $values,
                                         draft: $draft, references: personal.nodes)
                }
                .padding(.horizontal, theme.metrics.section)
                if tab == .settings {
                    WaylineScrollView {
                        VStack(alignment: .leading, spacing: theme.metrics.large) {
                            dynamicSources(personal.sources)
                            settings
                        }
                        .padding(.horizontal, theme.metrics.section)
                    }
                }
            } else {
                DialogSection(title: String(localized: "基本信息", table: "Subscriptions")) {
                    if readOnly {
                        field("name", String(localized: "策略组名称", table: "Subscriptions"))
                        detail(String(localized: "策略类型", table: "Subscriptions"), GroupSettings.labels[type] ?? (type == "relay" ? "relay" : String(localized: "未知")))
                    } else {
                        identity
                    }
                    if GroupSettings.labels[type] == nil {
                        WaylineNotice(type == "relay" ? String(localized: "链式策略组已移除，请使用节点的拨号代理。", table: "Subscriptions") : String(localized: "当前内核不支持此策略类型。", table: "Subscriptions"))
                    } else if type == "load-balance" {
                        if readOnly {
                            let algorithm = values["strategy"] ?? ""
                            detail(String(localized: "分配算法", table: "Subscriptions"), GroupSettings.algorithms[algorithm] ?? algorithm)
                        } else {
                            algorithmPicker
                        }
                    }
                }
                membership
                settings
            }
        }
        .onAppear {
            excluded = document.groupExclusions(index: index)
            var names = personal == nil ? GroupSettings.builtins : ["DIRECT", "REJECT"]
            var result = Dictionary(uniqueKeysWithValues: names.map { ($0, String(localized: "内置出口")) })
            var lookup = [String:SourceRow]()
            for kind in [ResourceKind.groups, .nodes] {
                for row in document[kind] where row.title != "••••" && GroupSettings.validName(row.title) && result[row.title] == nil {
                    if kind == .nodes { lookup[row.title] = row }
                    names.append(row.title)
                    result[row.title] = kind == .groups ? String(localized: "策略组") : (row.type == "reference" ? String(localized: "引用出口", table: "Subscriptions") : row.displayType(kind).uppercased())
                }
            }
            nodes = lookup
            known = Set((document[.nodes] + document[.groups]).map { $0.key(.nodes) }).union(GroupSettings.builtins)
            candidates = names
            labels = result
            refreshMatches()
        }
        .onChange(of: query) { refreshMatches() }
        .onChange(of: scope) { refreshMatches() }
        .onChange(of: values["name"]) { refreshMatches() }
    }

    private func hint(_ message: String) -> some View {
        Text(message).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
    }

    private var identity: some View {
        HStack {
            field("name", String(localized: "策略组名称", table: "Subscriptions"), String(localized: "为策略组命名", table: "Subscriptions"))
            DialogPicker(title: String(localized: "策略类型", table: "Subscriptions"), selection: binding("type"), choices: GroupSettings.types,
                         labels: GroupSettings.labels)
            if let personal {
                GroupTargetField(address: binding("url"), follows: personal.followGlobal)
            }
        }
    }

    private var algorithmPicker: some View {
        DialogPicker(title: String(localized: "分配算法", table: "Subscriptions"), selection: binding("strategy"),
                     choices: [""] + GroupSettings.strategies, labels: GroupSettings.algorithms)
    }

    private func dynamicSources(_ personalSources: Binding<[UUID]>) -> some View {
        DialogSection(title: String(localized: "成员来源", table: "Subscriptions")) {
            if type == "load-balance" { algorithmPicker }
            flag("include-all-proxies", String(localized: "动态引入节点", table: "Subscriptions"))
            if allNodes {
                hint(String(localized: "未选择配置时使用我的代理。选中配置后，仅动态引入所选配置的独立节点。", table: "Subscriptions"))
                let availableSources = model.personal.sources?.items ?? []
                ForEach(availableSources) { source in
                    Toggle(model.personal.sources?.displayLabel(for: source) ?? source.name, isOn: Binding(get: { personalSources.wrappedValue.contains(source.id) }, set: { on in
                        personalSources.wrappedValue.removeAll { $0 == source.id }
                        if on { personalSources.wrappedValue.append(source.id) }
                    })).waylineCheckbox()
                }
                if personalSources.wrappedValue.contains(where: { id in !availableSources.contains { $0.id == id } }) {
                    Button(String(localized: "移除失效的配置引用", table: "Subscriptions")) {
                        personalSources.wrappedValue.removeAll { id in !availableSources.contains { $0.id == id } }
                    }.buttonStyle(.waylineGhost).controlSize(.small)
                }
            }
            if type == "select", allNodes, !draft.selected.contains(values["default-selected"] ?? "") {
                field("default-selected", String(localized: "默认成员", table: "Subscriptions"), String(localized: "未指定时使用首个成员", table: "Subscriptions"))
            }
        }
    }

    @ViewBuilder private var settings: some View {
        if !readOnly || ["filter", "exclude-filter", "exclude-type"].contains(where: { values[$0] != nil }) {
            DialogSection(title: String(localized: "节点筛选", table: "Subscriptions")) {
                if !readOnly {
                    Toggle(String(localized: "使用正则表达式", table: "Subscriptions"), isOn: $regex).waylineCheckbox(.compact)
                        .onAppear {
                            if ["filter", "exclude-filter"].contains(where: { !simple(values[$0] ?? "") }) { regex = true }
                        }
                }
                filterField("filter", String(localized: "包含匹配", table: "Subscriptions"))
                if !readOnly { hint(String(localized: "包含匹配仅用于自动引入的节点和代理集合中的节点。", table: "Subscriptions")) }
                filterField("exclude-filter", String(localized: "排除匹配", table: "Subscriptions"))
                if !readOnly { hint(String(localized: "排除匹配和排除协议也会影响手动指定的成员。", table: "Subscriptions")) }
                HStack(alignment: .bottom) {
                    field("exclude-type", String(localized: "排除协议", table: "Subscriptions"), String(localized: "以 | 分隔，例如 Shadowsocks|VMess", table: "Subscriptions"))
                    if !readOnly {
                        checklist(String(localized: "选择协议", table: "Subscriptions"), key: "exclude-type",
                                  items: ["Shadowsocks","VMess","VLESS","Trojan","Hysteria2","TUIC","AnyTLS","Http","Socks5"],
                                  separator: "|")
                    }
                }
            }
        }
        if type != "select" || advanced { health }
        WaylineDisclosure(title: String(localized: "高级设置"), expanded: $advanced)
        if advanced {
            DialogSection(title: String(localized: "出口与显示", table: "Subscriptions")) {
                flag("disable-udp", String(localized: "禁用 UDP", table: "Subscriptions"))
                flag("hidden", String(localized: "隐藏策略组", table: "Subscriptions"))
                if readOnly { field("empty-fallback", String(localized: "空组回退出口", table: "Subscriptions")) }
                else {
                    let choices = candidates.filter { (nodes[$0] != nil || ["DIRECT", "REJECT", "REJECT-DROP"].contains($0)) && !excluded.contains($0) }
                    WaylineSearchPicker(title: String(localized: "空组回退出口", table: "Subscriptions"), placeholder: String(localized: "默认拒绝（REJECT）", table: "Subscriptions"),
                                choices: choices, selection: binding("empty-fallback"),
                                maskSelection: document.hidesName(values["empty-fallback"] ?? "")) { name, _ in AnyView(memberLabel(name)) }
                }
            }
        }
    }

    @ViewBuilder private var health: some View {
        let keys = ["url", "timeout", "interval", "lazy", "expected-status", "max-failed-times", "tolerance"]
        if !readOnly || keys.contains(where: { values[$0] != nil }) {
            DialogSection(title: String(localized: "健康检查", table: "Subscriptions")) {
                if personal == nil {
                    field("url", String(localized: "测试地址", table: "Subscriptions"), String(localized: "使用集合或内核默认地址", table: "Subscriptions"))
                }
                HStack {
                    field("interval", String(localized: "测试间隔（秒）", table: "Subscriptions"), String(localized: "内核默认"))
                    if type == "url-test" { field("tolerance", String(localized: "延迟容差（毫秒）", table: "Subscriptions"), String(localized: "内核默认")) }
                }
                if advanced || readOnly {
                    flag("lazy", String(localized: "仅在使用时检测", table: "Subscriptions"), defaultOn: true)
                    HStack {
                        field("timeout", String(localized: "超时时间（毫秒）", table: "Subscriptions"), String(localized: "内核默认"))
                        field("max-failed-times", String(localized: "最大失败次数", table: "Subscriptions"), String(localized: "默认 5", table: "Subscriptions"))
                    }
                    field("expected-status", String(localized: "预期响应状态码", table: "Subscriptions"), String(localized: "例如 * 或 200/204/301-302", table: "Subscriptions"))
                }
            }
        }
    }

    private func memberLabel(_ name: String) -> MemberLabel {
        guard !document.hidesName(name) else { return MemberLabel("••••") }
        guard nodes[name] != nil else { return MemberLabel(name) }
        if personal != nil, let catalog = model.personal.catalog,
           let node = catalog.byID.values.first(where: { $0.name == name }) {
            return MemberLabel(name, region: model.personal.memberRegion(node))
        }
        return MemberLabel.sourceNode(name)
    }

    private var membership: some View {
        DialogSection(title: String(localized: "策略成员", table: "Subscriptions")) {
            let selected = members
            if !readOnly && !selected.isEmpty { hint(String(localized: "拖动成员调整顺序，也可右键上移或下移。", table: "Subscriptions")) }
            if type == "fallback" { hint(String(localized: "按顺序使用首个可用成员，越靠前优先级越高。", table: "Subscriptions")) }
            if !selected.isEmpty {
                Text("指定成员 · \(selected.count)", tableName: "Subscriptions").font(theme.fonts.label)
                List {
                    ForEach(Array(selected.enumerated()), id: \.element.id) { i, member in
                        let name = member.name
                        HStack {
                            if !readOnly { Image(systemName: "line.3.horizontal").foregroundStyle(theme.colors.muted) }
                            Text("\(i + 1)").foregroundStyle(theme.colors.muted)
                            memberLabel(name)
                            Spacer()
                            if let label = labels[name] { hint(label) }
                            else if !known.contains(name) { WaylineStatusBadge(.init(String(localized: "已失效"), .warning), style: .text) }
                            if !readOnly {
                                Button {
                                    setMembers(members.filter { $0.id != member.id })
                                } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.waylineIcon).controlSize(.small).accessibilityLabel(String(localized: "移除第 \(i + 1) 个成员", table: "Subscriptions"))
                            }
                        }
                        .contextMenu {
                            if !readOnly {
                                Button("上移") { move(selected, IndexSet(integer: i), i - 1) }.disabled(i == 0)
                                Button("下移") { move(selected, IndexSet(integer: i), i + 2) }.disabled(i == selected.count - 1)
                            }
                        }
                        .waylineScrollContent(parentInset: theme.metrics.medium)
                        .moveDisabled(readOnly)
                    }.onMove { offsets, destination in move(selected, offsets, destination) }
                }
                .waylineNativeList(parentInset: theme.metrics.medium)
                .frame(height: CGFloat(min(6, selected.count)) * theme.metrics.list.compact + 4)
            }
            if !readOnly && !labels.isEmpty && !draft.selected.isSubset(of: known) {
                Button(String(localized: "移除失效成员", table: "Subscriptions")) { setMembers(members.filter { known.contains($0.name) }) }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            }
            if !readOnly {
                Button(choosing ? String(localized: "完成选择", table: "Subscriptions") : String(localized: "添加成员", table: "Subscriptions"), systemImage: choosing ? "checkmark" : "plus.circle") {
                    choosing.toggle()
                    query = ""
                }.buttonStyle(.waylineGhost).controlSize(.small)
                if choosing { chooser }
            }
            Divider()
            if let localOptions {
                DisclosureGroup(String(localized: "跨配置和个人成员（\(localOptions.wrappedValue.additions.count)）", table: "Subscriptions")) {
                    if type != "select" { WaylineNotice(String(localized: "加入的代理可能参与自动测速和流量转发。", table: "Subscriptions")) }
                    AdditionalMembers(model: model, type: type, options: localOptions)
                }.disclosureGroupStyle(WaylineDisclosureStyle())
                GroupSources(model: model, options: localOptions)
            }
            if localOptions?.wrappedValue.followDefaults != true && localOptions?.wrappedValue.custom == nil {
            flag("include-all-proxies", String(localized: "引入全部节点", table: "Subscriptions"))
            flag("include-all-providers", String(localized: "引入全部代理集合", table: "Subscriptions"))
            if allNodes && draft.selected.contains(where: { name in
                guard let node = nodes[name] else { return false }
                return GroupSettings.inclusion(of: node, in: values) == true
            }) { WaylineNotice(String(localized: "指定节点与自动引入的节点重复，请检查顺序与分配。", table: "Subscriptions")) }
            if allProviders { hint(String(localized: "自动使用全部代理集合，手动选择不生效。", table: "Subscriptions")) }
            else {
                ProviderMembership(document: document, readOnly: readOnly, selection: binding("use"))
            }
            }
            if type == "select" {
                HStack(alignment: .bottom) {
                    field("default-selected", String(localized: "默认成员", table: "Subscriptions"), String(localized: "未指定时使用首个成员", table: "Subscriptions"))
                    if !readOnly && !selected.isEmpty {
                        WaylineSearchPicker(title: String(localized: "从成员选择", table: "Subscriptions"), placeholder: String(localized: "未指定"),
                                    choices: selected.map(\.name).filter { !excluded.contains($0) && !document.hidesName($0) },
                                    selection: binding("default-selected"), compact: true) { name, _ in AnyView(memberLabel(name)) }
                    }
                }
                if draft.clearedDefault && (values["default-selected"] ?? "").isEmpty { hint(String(localized: "原默认成员已移除，已清空默认选择。", table: "Subscriptions")) }
                if let name = values["default-selected"], !name.isEmpty, !draft.selected.contains(name),
                   !allNodes && !allProviders && GroupSettings.list(values["use"]).isEmpty { hint(String(localized: "默认成员不在组内，内核将使用首个成员。", table: "Subscriptions")) }
            }
        }
    }

    private func setMembers(_ rows: [GroupDraft.Member]) {
        var fields = values
        draft.replace(rows, fields: &fields)
        values = fields
    }

    private func move(_ names: [GroupDraft.Member], _ indices: IndexSet, _ destination: Int) {
        guard !readOnly else { return }
        var result = names
        result.move(fromOffsets: indices, toOffset: destination)
        setMembers(result)
    }

    private func refreshMatches() {
        matches = candidates.filter { name in
            let category = nodes[name] != nil ? "节点" : GroupSettings.builtins.contains(name) ? "内置出口" : "策略组"
            return name != values["name"] && !excluded.contains(name) && (scope == "全部" || scope == category)
                && (query.isEmpty || name.localizedCaseInsensitiveContains(query))
        }
    }

    private var chooser: some View {
        VStack {
            WaylineSearchField(title: String(localized: "搜索节点、策略组或内置出口", table: "Subscriptions"), query: $query, label: String(localized: "查找成员", table: "Subscriptions"))
            WaylineSegments(title: String(localized: "成员类型", table: "Subscriptions"), values: ["全部", "节点", "策略组", "内置出口"],
                            selection: $scope) { NSLocalizedString($0, comment: "") }
            if matches.isEmpty { hint(String(localized: "没有匹配的成员")) }
            else {
                WaylineScrollView(parentInset: theme.metrics.medium) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches, id: \.self) { name in
                            HStack {
                                Toggle(isOn: Binding(get: { draft.selected.contains(name) }, set: { on in
                                    guard on != draft.selected.contains(name) else { return }
                                    setMembers(on ? members + [.init(name)] : members.filter { $0.name != name })
                                })) { memberLabel(name) }.waylineCheckbox()
                                Spacer()
                                hint(labels[name] ?? "")
                            }.waylineListRow(.compact, selected: draft.selected.contains(name))
                        }
                    }
                }.frame(maxHeight: 180)
            }
        }
    }

    private func checklist(_ title: String, key: String, items: [String], separator: String) -> some View {
        WaylineFilterMenu(title: title) {
            ForEach(items, id: \.self) { item in
                let parts = GroupSettings.exclusions(values[key] ?? "")
                let same: (String) -> Bool = { $0.caseInsensitiveCompare(item) == .orderedSame }
                let checked = parts.contains(where: same)
                Toggle(document.hidesName(item) ? "••••" : item, isOn: Binding(get: { checked }, set: { on in
                    let next = on ? parts + [item] : parts.filter { !same($0) }
                    values[key] = next.joined(separator: separator)
                })).waylineCheckbox()
            }
        }.fixedSize()
    }
}

private struct ProviderMembership: View {
    @Environment(\.wayline) private var theme
    let document: SourceDocument
    let readOnly: Bool
    @Binding var selection: String
    @ViewState private var expanded = false
    @ViewState private var selecting = false
    @ViewState private var search = ""

    var body: some View {
        let use = GroupSettings.list(selection)
        let conflicts = Set((document.conflicts[.proxyProviders] ?? []).map { $0.key(.proxyProviders) })
        let available = document[.proxyProviders].filter {
            $0.title != "••••" && GroupSettings.validName($0.title) && !conflicts.contains($0.title)
        }.map(\.title)
        let shown = Set(available)
        let selected = Set(use)
        if !readOnly || !use.isEmpty {
            HStack {
                WaylineDisclosure(title: String(localized: "代理集合 · \(use.count) 个已选", table: "Subscriptions"), expanded: $expanded)
                Spacer()
                if !readOnly {
                    Button(String(localized: "选择集合", table: "Subscriptions"), systemImage: "plus.circle") { search = ""; selecting = true }
                        .buttonStyle(.waylineGhost).controlSize(.small)
                        .popover(isPresented: $selecting) {
                            VStack(alignment: .leading) {
                                WaylineSearchField(title: String(localized: "搜索集合名称", table: "Subscriptions"), query: $search, label: String(localized: "代理集合"), autofocus: true)
                                let matches = available.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
                                if matches.isEmpty { Text("没有可选的集合", tableName: "Subscriptions").foregroundStyle(.secondary) }
                                WaylineScrollView(parentInset: theme.metrics.large) {
                                    LazyVStack(alignment: .leading, spacing: 0) {
                                        ForEach(matches, id: \.self) { name in
                                            Toggle(name, isOn: Binding(get: { selected.contains(name) }, set: { on in
                                                let next = on ? use + [name] : use.filter { $0 != name }
                                                selection = next.joined(separator: "\n")
                                                expanded = true
                                            })).waylineCheckbox().waylineListRow(.compact, selected: selected.contains(name))
                                        }
                                    }
                                }.frame(maxHeight: 240)
                            }.padding(theme.metrics.large).frame(width: 330)
                        }
                }
            }
            if !Set(document.proxyProviderNames).isSuperset(of: use) {
                WaylineNotice(String(localized: "找不到部分代理集合，请检查选择。", table: "Subscriptions"))
            }
            if !conflicts.isDisjoint(with: use) { WaylineNotice(String(localized: "已选集合中存在名称冲突。", table: "Subscriptions")) }
            if expanded {
                ForEach(use.indices, id: \.self) { i in
                    HStack {
                        Text(shown.contains(use[i]) ? use[i] : String(localized: "集合 #\(i+1) · 名称隐藏或不可用", table: "Subscriptions"))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if !readOnly {
                            Button("上移", systemImage: "arrow.up") { move(use, i, i-1) }.disabled(i == 0)
                                .buttonStyle(.waylineIcon).controlSize(.small).help("上移")
                            Button("下移", systemImage: "arrow.down") { move(use, i, i+1) }.disabled(i+1 == use.count)
                                .buttonStyle(.waylineIcon).controlSize(.small).help("下移")
                            Button("移除", systemImage: "minus.circle") {
                                var next = use
                                next.remove(at: i)
                                selection = next.joined(separator: "\n")
                            }.buttonStyle(.waylineIcon).controlSize(.small).help("移除")
                        }
                    }
                }
            }
        }
    }

    private func move(_ input: [String], _ i: Int, _ j: Int) {
        var next = input
        next.swapAt(i, j)
        selection = next.joined(separator: "\n")
    }
}
