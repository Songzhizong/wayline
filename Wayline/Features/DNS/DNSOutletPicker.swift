import SwiftUI
import WaylineApplication
import WaylineDomain

struct DNSOutletPicker: View {
    let model: DNSModel
    let server: DNSServer
    let tests: DNSOutletMeasurements
    @Binding var open: Bool
    @FocusState private var focused: Bool
    private let title = String(localized: "查询出口", table: "DNS")

    private var current: String {
        switch server.route {
        case "direct": return String(localized: "直连")
        case "main": return String(localized: "跟随主要出口")
        default:
            if model.preview, let row = tests.rows.first(where: { $0.id == server.route }) { return row.summary }
            if server.route.hasPrefix("group:"), let row = model.loadedGroup(server.route) {
                return row.summary
            }
            return model.sourceNodeName(server.route) ?? model.outlets[server.route] ?? String(localized: "出口不可用")
        }
    }

    var body: some View {
        WaylineFormField(title: title) {
            Button {
                tests.load(model: model, server: server)
                open = true
            } label: {
                WaylinePickerLabel(fillsWidth: true) {
                    MemberLabel.loadedOutlet(server.route, name: current, local: model.local)
                }
            }
            .buttonStyle(WaylinePickerButtonStyle(style: .standard))
            .accessibilityLabel(title).accessibilityValue(current).help(current)
            .focused($focused)
            .onChange(of: open) { if !open { focused = true } }
        }
        .onChange(of: [server.address, server.transport, server.bootstrap]) { tests.stop(reset: true) }
        .onChange(of: model.probeContext) { reload() }
        .onChange(of: model.overview?.generation) { reload() }
        .onChange(of: model.overview?.configurations.map(\.snapshotID)) { reload() }
        .onDisappear { tests.stop() }
    }

    private func reload() {
        tests.stop(reset: true)
        if open { tests.load(model: model, server: server) }
    }
}

private extension DNSOutlet {
    var summary: String { source.isEmpty ? name : sourceTitle + "  /  " + name }

    var symbol: String {
        switch kind {
        case .builtIn: id == "direct" ? "globe" : "arrow.left.arrow.right"
        case .node: "paperplane"
        case .chain: "link"
        case .group: "square.3.layers.3d"
        }
    }
}

struct DNSOutletPanel: View {
    @Environment(\.wayline) private var theme
    @FocusState private var searchFocused: Bool
    @ViewState private var position = ScrollPosition()
    @ViewState private var pressedRows: [DNSOutlet]?
    @ViewState private var selecting = false
    private let sourceWidth: CGFloat = 156
    let model: DNSModel
    let draft: DNSSettings
    @Binding var server: DNSServer
    @Bindable var tests: DNSOutletMeasurements
    let close: () -> Void
    private var directOnly: Bool { ["UDP","DoQ"].contains(server.transport) || server.id == draft.node }
    private var target: String {
        let host = server.transport == "DoH" ? URLComponents(string: server.address)?.host : server.address
        return (host ?? "—") + " · " + server.transport
    }

    var body: some View {
        GeometryReader { bounds in
            page(compact: bounds.size.height < 500)
        }
        .dialogSurface()
        .interactiveDismissDisabled()
        .onExitCommand(perform: close)
        .onDisappear {
            model.outletFilters[server.id] = tests.filter
            tests.stop()
            tests.selected.removeAll()
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                tests.expire()
            }
        }
    }

    private func header(_ rows: [DNSOutlet]) -> some View {
        HStack(spacing: theme.metrics.large) {
            Button(String(localized: "返回", table: "DNS"), systemImage: "chevron.left", action: close)
                .buttonStyle(.waylineSecondary).keyboardShortcut(.cancelAction).fixedSize()
            VStack(alignment: .leading, spacing: 3) {
                Text("选择查询出口", tableName: "DNS")
                    .font(theme.fonts.dialogTitle).accessibilityAddTraits(.isHeader)
                HStack(spacing: 5) {
                    DNSServerIcon(server: server)
                    if !server.name.isEmpty {
                        Text(verbatim: server.name).truncationMode(.middle)
                        Text(verbatim: "·")
                    }
                    Text(verbatim: target).truncationMode(.middle).layoutPriority(1)
                }
                .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                .lineLimit(1).help(target)
            }
            Spacer(minLength: 0)
            if tests.running {
                ProgressView().controlSize(.small)
                Text("\(tests.total - tests.pending.count) / \(tests.total)").monospacedDigit()
                Button("停止") { tests.stop() }.buttonStyle(.waylineSecondary)
            } else if !directOnly {
                actions(rows)
            }
        }
    }

    @ViewBuilder private func actions(_ rows: [DNSOutlet]) -> some View {
        if selecting {
            Button("取消") { selecting = false; tests.selected.removeAll() }.buttonStyle(.waylineSecondary)
            Button(String(localized: "测速 (\(tests.selected.count))", table: "DNS"), systemImage: "speedometer") {
                position.scrollTo(edge: .top)
                run(tests.selected)
                selecting = false
                tests.selected.removeAll()
            }.buttonStyle(.waylinePrimary).disabled(tests.selected.isEmpty)
        } else {
            let untested = rows.filter { tests.samples[$0.id] == nil }
            let failed = rows.filter { tests.samples[$0.id].map { $0.ms == nil } == true }
            HStack(spacing: 2) {
                Button(String(localized: "测速当前列表", table: "DNS"), systemImage: "speedometer") {
                    measure(rows)
                }.buttonStyle(.waylinePrimary)
                Menu {
                    Button(String(localized: "选择部分出口测速", table: "DNS")) { selecting = true }
                    Button(String(localized: "仅测未测速项", table: "DNS")) { measure(untested) }
                        .disabled(untested.isEmpty)
                    Button(String(localized: "重测失败项", table: "DNS")) { measure(failed) }
                        .disabled(failed.isEmpty)
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.waylinePrimary)
                .accessibilityLabel("更多操作")
            }.fixedSize().disabled(rows.isEmpty)
        }
    }

    private func measure(_ rows: [DNSOutlet]) {
        position.scrollTo(edge: .top)
        run(Set(rows.map(\.id)))
    }

    private func page(compact: Bool) -> some View {
        let rows = pressedRows ?? tests.visible(favorites: model.favoriteOutlets)
        return VStack(alignment: .leading, spacing: compact ? 6 : theme.metrics.medium) {
            header(rows)
            if model.preview {
                Text("模拟模式未接管网络，无法执行真实查询。", tableName: "DNS")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
            if directOnly {
                if let direct = tests.rows.first(where: { $0.id == "direct" }) {
                    node(direct, in: [direct])
                }
                Text(server.id == draft.node
                     ? String(localized: "代理节点域名须使用直连 DNS，避免循环依赖。", table: "DNS")
                     : String(localized: "UDP 与 DoQ 目前仅支持直连。", table: "DNS"))
                    .foregroundStyle(theme.colors.muted)
                Spacer(minLength: 0)
            } else {
                currentRoute
                WaylineSearchField(title: String(localized: "搜索出口名称或来源", table: "DNS"),
                                   query: $tests.filter.search, focus: $searchFocused, autofocus: true)
                    .background { Button("查找") { searchFocused = true }.keyboardShortcut("f").hidden() }
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                    VStack(spacing: 0) {
                        filters(rows.count)
                        table(rows)
                    }
                }.waylineListContainer()
                .onChange(of: tests.filter) { position.scrollTo(edge: .top) }
            }
            if let error = tests.error, !model.preview {
                Text(error).foregroundStyle(theme.colors.error).font(theme.fonts.compactBody)
                    .fixedSize(horizontal: false, vertical: true).lineLimit(3).help(error)
            }
        }
        .padding(.horizontal, theme.metrics.section)
        .padding(.vertical, compact ? theme.metrics.medium : theme.metrics.section)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var currentRoute: some View {
        let current = tests.rows.first { $0.id == server.route }
        return HStack(spacing: 10) {
            Image(systemName: current == nil ? "exclamationmark.triangle" : "checkmark.circle.fill")
                .foregroundStyle(current == nil ? theme.colors.error : theme.colors.accent)
            Text("当前出口", tableName: "DNS").foregroundStyle(theme.colors.muted)
            if let current {
                Text(verbatim: current.summary).fontWeight(.medium).truncationMode(.middle).help(current.summary)
                if tests.samples[current.id] != nil || tests.pending.contains(current.id) {
                    timing(current.id, current.name)
                }
            } else { Text("出口不可用").foregroundStyle(theme.colors.error) }
            Spacer(minLength: 0)
            if selecting {
                Button(String(localized: "清空选择", table: "DNS")) { tests.selected.removeAll() }
                    .buttonStyle(.waylineGhost).disabled(tests.selected.isEmpty)
            } else if let date = tests.samples.values.map(\.date).max() {
                Text("上次测速 \(date.formatted(date: .omitted, time: .standard))", tableName: "DNS")
                    .foregroundStyle(theme.colors.muted).font(theme.fonts.compactBody)
            }
        }.lineLimit(1)
    }

    private var sources: [DNSOutlet] {
        var seen = Set<String>()
        return tests.rows.filter { !$0.sourceID.isEmpty && seen.insert($0.sourceID).inserted }
    }

    private var sidebar: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: 2) {
                section(String(localized: "常用", table: "DNS"))
                item(String(localized: "全部出口", table: "DNS"), "globe")
                item(String(localized: "我的收藏", table: "DNS"), "star", favorites: true)
                section(String(localized: "出口类型", table: "DNS"))
                item(String(localized: "策略组"), "square.3.layers.3d", kind: .group)
                item(String(localized: "代理节点", table: "DNS"), "paperplane", kind: .node)
                item(String(localized: "代理链"), "link", kind: .chain)
                if !sources.isEmpty {
                    section(String(localized: "来源"))
                    ForEach(sources) { row in
                        item(row.source, row.sourceID == "personal" ? "person" : "folder", source: row.sourceID)
                    }
                }
            }.padding(8)
        }.frame(width: 184).background(theme.colors.muted.opacity(0.07))
    }

    private func section(_ title: String) -> some View {
        Text(title).font(theme.fonts.compactBody.weight(.semibold)).foregroundStyle(theme.colors.muted)
            .padding(.horizontal, 7).padding(.top, 8).padding(.bottom, 3)
    }

    private func item(_ name: String, _ symbol: String, kind: DNSOutlet.Kind? = nil,
                      favorites: Bool = false, source: String? = nil) -> some View {
        let filter = tests.filter
        let active = filter.kind == kind && filter.favoritesOnly == favorites &&
            (source.map { filter.sources == [$0] } ?? (kind != nil || favorites || filter.sources.count != 1))
        return Button {
            tests.filter = .init()
            tests.filter.search = filter.search
            tests.filter.kind = kind
            tests.filter.favoritesOnly = favorites
            if let source { tests.filter.sources = [source] }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 18)
                Text(verbatim: name).lineLimit(1).minimumScaleFactor(0.9).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).frame(height: 29).contentShape(Rectangle())
            .foregroundStyle(active ? Color.white : theme.colors.ink)
            .background(active ? theme.colors.accent : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain).help(name).accessibilityAddTraits(active ? .isSelected : [])
    }

    private var category: String {
        if tests.filter.favoritesOnly { return String(localized: "我的收藏", table: "DNS") }
        switch tests.filter.kind {
        case .group: return String(localized: "策略组")
        case .chain: return String(localized: "代理链")
        case .node: return String(localized: "代理节点", table: "DNS")
        default: return String(localized: "全部出口", table: "DNS")
        }
    }

    private func filters(_ count: Int) -> some View {
        HStack(spacing: 8) {
            Text(category).fontWeight(.semibold)
            Text(verbatim: String(count)).foregroundStyle(theme.colors.muted)
            Spacer(minLength: 0)
            menu(group: \.sourceID, name: { $0.source }, selected: $tests.filter.sources,
                 title: String(localized: "来源"), all: String(localized: "全部来源"))
            if tests.filter.kind != .group && tests.filter.kind != .chain {
                menu(group: \.regionID, name: { $0.region.regionLabel }, selected: $tests.filter.regions,
                     title: String(localized: "地区"), all: String(localized: "全部地区", table: "DNS"))
            }
        }.padding(8).lineLimit(1)
    }

    private func menu(group: KeyPath<DNSOutlet,String>, name: (DNSOutlet) -> String,
                      selected: Binding<Set<String>>, title: String, all: String) -> some View {
        var labels = [String: String]()
        for row in tests.rows where row.kind != .builtIn && labels[row[keyPath: group]] == nil {
            labels[row[keyPath: group]] = name(row)
        }
        let names = labels
        let keys = names.keys.sorted { names[$0, default: ""].localizedStandardCompare(names[$1, default: ""]) == .orderedAscending }
        let count = selected.wrappedValue.count
        let value = count == 0 ? all : count == 1 ? selected.wrappedValue.first.flatMap { names[$0] } ?? all :
            String(localized: "已选 \(count) 项", table: "DNS")
        return WaylinePickerMenu(style: .compact, fillsWidth: true) {
            Button(all) { selected.wrappedValue = [] }
            Divider()
            ForEach(keys, id: \.self) { key in
                Toggle(isOn: membership(key, in: selected)) {
                    Text(verbatim: names[key] ?? "")
                }
            }
        } label: { Text(verbatim: value) }
        .accessibilityLabel(title).accessibilityValue(value).help(value)
        .frame(maxWidth: 156)
    }

    private func membership(_ id: String, in selection: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { selection.wrappedValue.contains(id) }, set: { checked in
            if checked { selection.wrappedValue.insert(id) }
            else { selection.wrappedValue.remove(id) }
        })
    }

    private var sortDescription: String {
        switch tests.order {
        case .original: String(localized: "测速时自动按延迟从低到高排序", table: "DNS")
        case .fastestFirst: String(localized: "延迟从低到高", table: "DNS")
        case .slowestFirst: String(localized: "延迟从高到低", table: "DNS")
        }
    }

    private func table(_ rows: [DNSOutlet]) -> some View {
        VStack(spacing: 0) {
            WaylineTableHeader {
                HStack(spacing: 10) {
                    if selecting {
                        Toggle(sources: rows.map { membership($0.id, in: $tests.selected) }, isOn: \.self) {
                            Text("全选当前结果", tableName: "DNS")
                        }
                        .waylineCheckbox(.compact).labelsHidden().disabled(rows.isEmpty || tests.running)
                        .help(String(localized: "全选当前结果", table: "DNS"))
                    } else { Color.clear.frame(width: 16, height: 1) }
                    Text("出口名称", tableName: "DNS").frame(maxWidth: .infinity, alignment: .leading)
                    Text("来源").frame(width: sourceWidth, alignment: .leading)
                    Button {
                        tests.order.toggle()
                        position.scrollTo(edge: .top)
                    } label: {
                        HStack(spacing: 4) {
                            Text("DNS 耗时", tableName: "DNS")
                            Image(systemName: tests.order == .original ? "arrow.up.arrow.down" :
                                  tests.order == .fastestFirst ? "arrow.up" : "arrow.down").accessibilityHidden(true)
                        }
                    }.buttonStyle(.plain).foregroundStyle(tests.order == .original ? theme.colors.muted : theme.colors.accent).frame(width: 100, alignment: .trailing)
                        .accessibilityValue(sortDescription).help(sortDescription)
                }
                .padding(.horizontal, 10)
            }
            if rows.isEmpty {
                VStack {
                    WaylineEmptyState(title: String(localized: "没有匹配项"), size: .compact)
                    Button(String(localized: "重置筛选", table: "DNS")) { tests.filter = .init() }
                        .buttonStyle(.waylineGhost)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                WaylineScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            node(row, in: rows)
                            if row.id != rows.last?.id { theme.listDivider.padding(.leading, 36) }
                        }
                    }
                }
                .scrollPosition($position)
                .frame(maxHeight: .infinity)
            }
        }
    }

    private func details(_ row: DNSOutlet) -> String? {
        guard row.kind == .group else { return nil }
        if model.preview {
            let mode: ProxyGroup.Mode = row.sourceID == "personal" ? .automatic : .select
            let number = mode == .automatic ? "03" : "04"
            return mode.localizedTitle + " · " + String(localized: "示例节点 \(number)", table: "DNS")
        }
        guard let selection = model.overview?.proxies,
              let group = selection.groups.first(where: { "group:" + $0.id == row.id }) else { return nil }
        if let member = selection.selected(group) {
            return group.mode.localizedTitle + " · " + group.displayName(member)
        }
        return String(localized: "\(group.mode.localizedTitle) · \(group.members.count) 个成员", table: "Nodes")
    }

    private func node(_ row: DNSOutlet, in rows: [DNSOutlet]) -> some View {
        let chosen = server.route == row.id
        let checked = membership(row.id, in: $tests.selected)
        let detail = details(row)
        return HStack(spacing: 10) {
            if selecting {
                Toggle(isOn: checked) {
                    Text("勾选测速 · \(row.name) · \(row.sourceTitle)", tableName: "DNS")
                }.waylineCheckbox(.compact).labelsHidden().disabled(tests.running)
            }
            Button {
                if selecting { checked.wrappedValue.toggle() } else { choose(row.id) }
            } label: {
                HStack(spacing: 10) {
                    if !selecting {
                        Image(systemName: "checkmark").foregroundStyle(theme.colors.accent)
                            .opacity(chosen ? 1 : 0).frame(width: 16)
                    }
                    Image(systemName: row.symbol).foregroundStyle(theme.colors.accent).frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.name).fontWeight(.medium)
                        if let detail {
                            Text(verbatim: detail).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if !directOnly {
                        Text(verbatim: row.sourceTitle.isEmpty ? "—" : row.sourceTitle)
                            .foregroundStyle(theme.colors.muted).minimumScaleFactor(0.9).frame(width: sourceWidth, alignment: .leading)
                    }
                }.lineLimit(1).truncationMode(.middle).contentShape(Rectangle())
            }
            .buttonStyle(OutletSelectionStyle { pressed in
                // Keep the clicked route under the pointer while new replies arrive.
                pressedRows = pressed && tests.running ? rows : nil
            })
            .help([row.summary, detail].compactMap { $0 }.joined(separator: "\n"))
            .accessibilityAddTraits(chosen ? .isSelected : [])
            timing(row.id, row.name)
        }
        .padding(.horizontal, 10).frame(minHeight: detail == nil ? 35 : 48)
        .background(chosen ? theme.colors.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func choose(_ id: String) {
        server.route = id
        close()
    }

    private func timing(_ id: String, _ name: String) -> some View {
        DNSOutletLatency(name: name, pending: tests.pending.contains(id), sample: tests.samples[id],
                         speed: model.overview?.settings.settings.kernel.speedTest ?? KernelSettings().speedTest) { run([id]) }
            .disabled(tests.running || selecting).frame(width: 100, alignment: .trailing)
    }

    private func run(_ ids: Set<String>) {
        var config = draft
        var target = server
        if target.name.isEmpty { target.name = target.transport }
        if directOnly { target.route = "direct" }
        config.servers.removeAll { $0.id == target.id }
        config.servers.append(target)
        tests.start(ids, model: model, server: target, config: config)
    }

}

private struct OutletSelectionStyle: ButtonStyle {
    let onPress: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.65 : 1)
            .onChange(of: configuration.isPressed) { onPress(configuration.isPressed) }
    }
}

private struct DNSOutletLatency: View {
    @Environment(\.wayline) private var theme
    @ViewState private var hover = false
    let name: String
    let pending: Bool
    let sample: DNSOutletMeasurements.Sample?
    let speed: KernelSettings.SpeedTest
    let run: () -> Void

    var body: some View {
        Button(action: run) {
            HStack(spacing: 4) {
                if hover && !pending && sample != nil { Image(systemName: "arrow.clockwise").foregroundStyle(theme.colors.accent) }
                if pending {
                    Text("测速中", tableName: "DNS").foregroundStyle(theme.colors.muted)
                } else if let sample {
                    if let ms = sample.ms {
                        Text(verbatim: "\(ms) ms").monospacedDigit()
                            .foregroundStyle(theme.colors.latencyColor(speed.latencyLevel(milliseconds: ms)))
                    } else {
                        Text(sample.timeout ? String(localized: "超时") : String(localized: "失败"))
                            .foregroundStyle(theme.colors.error)
                    }
                } else {
                    if hover {
                        Label(String(localized: "测速", table: "DNS"), systemImage: "speedometer").foregroundStyle(theme.colors.accent)
                    } else {
                        Text("测速", tableName: "DNS").foregroundStyle(theme.colors.accent)
                    }
                }
            }.font(theme.fonts.compactBody.weight(.medium)).lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .trailing).contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hover = $0 }
        .accessibilityLabel(String(localized: "测速 · \(name)", table: "DNS"))
        .accessibilityValue(sample?.ms.map { "\($0) ms" } ?? sample?.detail ?? String(localized: "未测速"))
        .help(sample?.detail ?? String(localized: "测速 · \(name)", table: "DNS"))
    }
}
