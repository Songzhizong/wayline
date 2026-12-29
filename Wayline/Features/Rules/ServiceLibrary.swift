import SwiftUI
import WaylineDomain
import WaylinePersistence

extension RoutingService.Category {
    var title: String {
        switch self {
        case .ai: String(localized: "AI 服务", table: "Rules")
        case .media: String(localized: "流媒体", table: "Rules")
        case .social: String(localized: "社交与通讯", table: "Rules")
        case .developer: String(localized: "开发工具", table: "Rules")
        case .games: String(localized: "游戏平台", table: "Rules")
        case .productivity: String(localized: "生产力工具", table: "Rules")
        }
    }
}

struct RoutingLogo: View {
    let service: RoutingService?
    var size: CGFloat = 24
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if let service, let url = PersonalFiles.resource("Routing-" + service.icon, extension: "svg"),
               let image = NSImage(contentsOf: url), let hex = UInt32(service.color, radix: 16) {
                let red = Double(hex >> 16) / 255, green = Double(hex >> 8 & 255) / 255, blue = Double(hex & 255) / 255
                let luminance = 0.213 * red + 0.715 * green + 0.072 * blue
                let color = Color(red: red, green: green, blue: blue)
                let tint = service.icon == "openai" ? Color.primary : scheme == .dark && luminance < 0.26 ? Color.white : color
                let gemini = LinearGradient(colors: [.purple, color, .cyan], startPoint: .topTrailing, endPoint: .bottomLeading)
                Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
                    .foregroundStyle(service.icon == "google-ai" ? AnyShapeStyle(gemini) : AnyShapeStyle(tint))
            } else {
                Image(systemName: "square.stack.3d.up").resizable().scaledToFit().foregroundStyle(.secondary)
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct ServiceLibrary: View {
    enum Destination: Hashable { case standalone, newGroup, group(UUID) }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    @Environment(\.dialogHeight) private var available
    let model: OverviewModel
    var group: UUID?
    var linked: [String] = []
    var attach: (([String]) -> Void)?
    var addingMembers = false
    var inspect: String?
    var reveal: ((UUID) -> Void)?
    @ViewState private var destination = Destination.standalone
    @ViewState private var selected = [String]()
    @ViewState private var browsing: String?
    @ViewState private var query = ""
    @ViewState private var category: RoutingService.Category?
    @ViewState private var editing: RuleSheet?
    @ViewState private var revision: UUID?
    @ViewState private var error: String?
    @ViewState private var saving = false
    @ViewState private var finished: UUID?
    @FocusState private var searching: Bool
    @FocusState private var listFocused: Bool
    private let columnInset: CGFloat = 14

    private var library: PersonalLibrary { model.personal.value }
    private var services: RoutingServices { library.services }
    private var target: Destination { group.map(Destination.group) ?? destination }
    private var existing: Set<String> {
        if attach != nil { return Set(linked) }
        if case .group(let id) = target { return library.rules.first { $0.id == id }?.pureServiceIDs ?? [] }
        return []
    }
    private var additions: [String] {
        let skip = existing
        return selected.filter { !skip.contains($0) && availableService($0) }
    }
    private func availableService(_ id: String) -> Bool {
        !services.retired.contains(id) && services.contains(id) && services.service(id) != nil
    }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var visible: [RoutingService] {
        let q = term
        return services.catalog.filter { item in
            !services.retired.contains(item.id) && (category == nil || item.category == category) &&
            (q.isEmpty || item.matches(q) || services.entries[item.id]?.contains { $0.matches(q) } == true)
        }
    }
    private var canConfirm: Bool {
        if inspect != nil { return true }
        if case .group(let id) = target, !library.rules.contains(where: { $0.id == id }) { return false }
        return !additions.isEmpty
    }

    private var primary: String {
        if inspect != nil { return String(localized: "完成") }
        let count = additions.count
        if addingMembers { return String(localized: "添加 \(count) 条规则", table: "Rules") }
        if attach != nil { return String(localized: "关联 \(count) 个服务", table: "Rules") }
        if case .group = target { return String(localized: "添加 \(count) 条规则", table: "Rules") }
        return String(localized: "下一步", table: "Rules")
    }

    private var help: some View {
        WaylineHelpPopover(title: String(localized: "服务库", table: "Rules")) {
            Text("单击浏览，勾选或双击添加。搜索只查本机地址，不查询 DNS。", tableName: "Rules")
        }
    }

    var body: some View {
        let items = visible
        let current = inspect ?? items.first { $0.id == browsing }?.id ?? items.first?.id
        FrostDialog(size: inspect == nil ? .editor : .large,
                    title: String(localized: "服务库", table: "Rules"), subtitle: "", symbol: "square.stack.3d.up",
                    tint: theme.colors.mint, helpContent: inspect == nil ? AnyView(help) : nil,
                    leadingAction: inspect == nil ? AnyView(selection) : nil,
                    error: error, busy: saving, enabled: canConfirm,
                    cancelTitle: inspect == nil ? String(localized: "取消") : nil, cancel: { dismiss() },
                    primary: primary, submit: confirm) {
            HStack(spacing: columnInset) {
                if inspect == nil {
                    browser(items, current: current).frame(width: 310)
                    Divider()
                }
                if let current {
                    ServiceDetail(services: services, id: current, rules: library.rules, term: term,
                                  reveal: reveal == nil ? nil : { finish($0) }).id(current)
                } else {
                    Text(services.catalog.isEmpty ? String(localized: "无法读取服务库。", table: "Rules")
                         : String(localized: "没有匹配的服务", table: "Rules"))
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
            }.frame(height: min(510, max(300, theme.metrics.dialogLimit(available) - 178)))
        }
        .onAppear {
            if revision == nil { revision = library.ruleSet.revision }
            listFocused = true
        }
        .onChange(of: services.retired) {
            let valid = selected.filter(availableService)
            if valid.count != selected.count {
                selected = valid
                error = String(localized: "服务库已更新，已取消选择不可用的服务。", table: "Rules")
            }
        }
        .onChange(of: library.ruleSet.revision) {
            if attach == nil && inspect == nil && !saving && editing == nil { error = sourceMessage(SourceIssue.stale) }
        }
        .sheet(item: $editing, onDismiss: { if let finished { finish(finished) } }) { request in
            if request.rule.isGroup {
                RuleGroupEditor(model: model, request: request) { finished = $0 }
            } else {
                PersonalRuleEditor(model: model, request: request) { finished = $0 }
            }
        }
    }

    private var selection: some View {
        let count = additions.count
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("已选择 \(selected.count) 个服务", tableName: "Rules").monospacedDigit()
                if selected.count > 0 && (attach == nil || addingMembers) {
                    Group {
                        if target == .standalone && !addingMembers {
                            Text("合并为一条规则，共用匹配条件", tableName: "Rules")
                        } else {
                            Text("将添加 \(count) 条可分别启停的成员规则", tableName: "Rules")
                        }
                    }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer()
            if group == nil && attach == nil {
                WaylinePickerMenu {
                    destinationChoice(.standalone, title: String(localized: "新建独立规则", table: "Rules"),
                                      detail: String(localized: "合并为一条规则，共用匹配条件", table: "Rules"))
                    destinationChoice(.newGroup, title: String(localized: "新建规则组", table: "Rules"),
                                      detail: String(localized: "每个服务一条规则，共用组出口", table: "Rules"))
                    let groups = library.rules.filter(\.isGroup)
                    if !groups.isEmpty {
                        Section(String(localized: "已有规则组", table: "Rules")) {
                            ForEach(groups) { row in
                                destinationChoice(.group(row.id), title: row.name,
                                                  detail: model.outlet(row.exit).identifiedTitle + (row.enabled ? "" : " · " + String(localized: "已停用")))
                            }
                        }
                    }
                } label: { Text(destinationTitle).lineLimit(1) }
                    .frame(maxWidth: 235, alignment: .trailing)
                    .accessibilityLabel(String(localized: "添加到", table: "Rules")).accessibilityValue(destinationTitle)
            }
        }
    }

    private var destinationTitle: String {
        switch destination {
        case .standalone: String(localized: "新建独立规则", table: "Rules")
        case .newGroup: String(localized: "新建规则组", table: "Rules")
        case .group(let id): library.rules.first { $0.id == id }?.name ?? String(localized: "请选择")
        }
    }

    private func destinationChoice(_ value: Destination, title: String, detail: String) -> some View {
        Toggle(isOn: Binding(get: { destination == value }, set: { if $0 { destination = value } })) {
            Text(verbatim: title)
            Text(verbatim: detail)
        }
    }

    private func browser(_ items: [RoutingService], current: String?) -> some View {
        VStack(spacing: 10) {
            HStack {
                WaylineSearchField(title: String(localized: "搜索服务、域名或 IP", table: "Rules"),
                                   query: $query, focus: $searching)
                    .background { Button("") { searching = true }.keyboardShortcut("f").hidden() }
                    .onSubmit { listFocused = true }
                Picker("", selection: $category) {
                    Text("全部分类", tableName: "Rules").tag(nil as RoutingService.Category?)
                    ForEach(RoutingService.Category.allCases, id: \.self) { item in
                        Text(item.title).tag(Optional(item))
                    }
                }.labelsHidden().frame(width: 118).accessibilityLabel(String(localized: "全部分类", table: "Rules"))
            }
            if items.isEmpty {
                Spacer()
                if !services.catalog.isEmpty {
                    Button(String(localized: "清除筛选", table: "Rules")) { query = ""; category = nil }
                }
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    WaylineScrollView(parentInset: columnInset) {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(RoutingService.Category.allCases, id: \.self) { section in
                                let members = items.filter { $0.category == section }
                                if !members.isEmpty {
                                    Text(section.title).font(theme.fonts.label).foregroundStyle(.secondary).padding(.top, 8)
                                    ForEach(members) { item in row(item, current == item.id).id(item.id) }
                                }
                            }
                        }
                    }
                    .focusable().focused($listFocused).focusEffectDisabled()
                    .onKeyPress(keys: [.upArrow, .downArrow, .space]) { key in
                        guard let current, let index = items.firstIndex(where: { $0.id == current }) else { return .ignored }
                        if key.key == .space { toggle(current) }
                        else {
                            browsing = items[min(items.count - 1, max(0, index + (key.key == .upArrow ? -1 : 1)))].id
                        }
                        return .handled
                    }
                    .onChange(of: current) { if let current { proxy.scrollTo(current) } }
                }
            }
        }
    }

    private func row(_ item: RoutingService, _ active: Bool) -> some View {
        let already = existing.contains(item.id)
        let count = services.entries[item.id]?.count ?? 0
        return HStack(spacing: 9) {
            Toggle(item.name, isOn: Binding(get: { selected.contains(item.id) },
                                            set: { _ in toggle(item.id) }))
                .waylineCheckbox().labelsHidden().disabled(already && !selected.contains(item.id))
            HStack(spacing: 9) {
                RoutingLogo(service: item)
                Text(item.name).font(theme.fonts.label).lineLimit(1)
                Spacer(minLength: 0)
                Text(already ? String(localized: "已添加", table: "Rules") : String(localized: "\(count) 个地址", table: "Rules"))
                    .font(theme.fonts.compactBody).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
                .onTapGesture { browsing = item.id; listFocused = true }
                .simultaneousGesture(TapGesture(count: 2).onEnded { toggle(item.id) })
                .accessibilityElement(children: .combine).accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityAction { browsing = item.id }
        }.padding(.horizontal, 7).frame(height: 35)
            .background(theme.colors.accent.opacity(active ? 0.15 : 0), in: RoundedRectangle(cornerRadius: 7))
    }

    private func toggle(_ id: String) {
        browsing = id
        listFocused = true
        if let index = selected.firstIndex(of: id) { selected.remove(at: index) }
        else if !existing.contains(id) { selected.append(id) }
    }

    private func finish(_ id: UUID) {
        dismiss()
        reveal?(id)
    }

    private func confirm() {
        if inspect != nil { dismiss(); return }
        let ids = additions
        guard !ids.isEmpty else { return }
        if let attach { attach(ids); dismiss(); return }
        guard let revision, revision == library.ruleSet.revision else { error = sourceMessage(SourceIssue.stale); return }
        do {
            switch target {
            case .group(let id):
                var rows = library.editableRules
                guard let i = rows.firstIndex(where: { $0.id == id }) else { throw SourceIssue.stale }
                try rows[i].appendServices(ids, from: services)
                saving = true
                Task {
                    defer { saving = false }
                    do { try await model.personal.saveRules(rows, revision: revision); finish(id) }
                    catch { self.error = sourceMessage(error) }
                }
            case .newGroup:
                var row = PersonalRule()
                row.members = []
                try row.appendServices(ids, from: services)
                editing = RuleSheet(rule: row, revision: revision)
            case .standalone:
                var row = PersonalRule()
                row.name = ids.map(services.name).joined(separator: " + ")
                row.serviceIDs = ids
                editing = RuleSheet(rule: services.resolving(row), revision: revision)
            }
        } catch { self.error = sourceMessage(error) }
    }
}
