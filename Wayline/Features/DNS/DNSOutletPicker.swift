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
        case "direct": String(localized: "直连")
        case "main": String(localized: "跟随主要出口")
        default: model.sourceNodeName(server.route) ?? model.outlets[server.route] ??
            (model.preview ? tests.rows.first { $0.id == server.route }?.name : nil) ?? String(localized: "出口不可用")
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

struct DNSOutletPanel: View {
    @Environment(\.wayline) private var theme
    @FocusState private var searchFocused: Bool
    @ViewState private var position = ScrollPosition()
    @ViewState private var pressedRows: [DNSOutlet]?
    private let sourceWidth: CGFloat = 166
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
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                tests.expire()
            }
        }
    }

    private var header: some View {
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
        }
    }

    private func page(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 6 : theme.metrics.medium) {
            header
            if model.preview {
                Text("模拟模式未接管网络，无法执行真实查询。", tableName: "DNS")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
            if !directOnly { filters }
            VStack(spacing: 0) {
                pinned("direct", String(localized: "直连"), "globe")
                if !directOnly {
                    theme.listDivider.padding(.leading, 36)
                    pinned("main", String(localized: "跟随主要出口"), "arrow.left.arrow.right")
                }
            }
            .background(theme.colors.field, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(theme.colors.line) }
            if directOnly {
                Text(server.id == draft.node
                     ? String(localized: "代理节点域名须使用直连 DNS，避免循环依赖。", table: "DNS")
                     : String(localized: "UDP 与 DoQ 目前仅支持直连。", table: "DNS"))
                    .foregroundStyle(theme.colors.muted)
                Spacer(minLength: 0)
            } else {
                table(pressedRows ?? tests.visible(favorites: model.favoriteOutlets))
            }
            if let error = tests.error {
                Text(error).foregroundStyle(theme.colors.error).font(theme.fonts.compactBody)
                    .fixedSize(horizontal: false, vertical: true).lineLimit(3).help(error)
            }
            if !directOnly || tests.running {
                Divider()
                footer
            }
        }
        .padding(.horizontal, theme.metrics.section)
        .padding(.vertical, compact ? theme.metrics.medium : theme.metrics.section)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var filters: some View {
        VStack(spacing: 10) {
            HStack {
                WaylineSearchField(title: String(localized: "搜索节点", table: "DNS"),
                                   query: $tests.filter.search, focus: $searchFocused, autofocus: true)
                    .background { Button("查找") { searchFocused = true }.keyboardShortcut("f").hidden() }
                Button(String(localized: "仅收藏", table: "DNS"), systemImage: tests.filter.favoritesOnly ? "star.fill" : "star") {
                    tests.filter.favoritesOnly.toggle()
                }
                .buttonStyle(.waylineSecondary)
                .accessibilityAddTraits(tests.filter.favoritesOnly ? .isSelected : [])
            }
            HStack(spacing: 8) {
                Text("来源").fixedSize()
                menu(group: \.sourceID, name: { $0.source }, selected: $tests.filter.sources,
                     title: String(localized: "来源"), all: String(localized: "全部来源"))
                Text("地区").fixedSize()
                menu(group: \.regionID, name: { $0.region.regionLabel }, selected: $tests.filter.regions,
                     title: String(localized: "地区"), all: String(localized: "全部地区", table: "DNS"))
                Spacer(minLength: 0)
                Button(String(localized: "重置筛选", table: "DNS")) { tests.filter = .init() }
                    .buttonStyle(.link).foregroundStyle(theme.colors.accent).fixedSize()
            }
        }
    }

    private func menu(group: KeyPath<DNSOutlet,String>, name: (DNSOutlet) -> String,
                      selected: Binding<Set<String>>, title: String, all: String) -> some View {
        let groups = Dictionary(grouping: tests.rows) { $0[keyPath: group] }
        let names = groups.mapValues { name($0[0]) }
        let keys = names.keys.sorted { names[$0, default: ""].localizedStandardCompare(names[$1, default: ""]) == .orderedAscending }
        let count = selected.wrappedValue.count
        let value = count == 0 ? all : count == 1 ? selected.wrappedValue.first.flatMap { names[$0] } ?? all :
            String(localized: "已选 \(count) 项", table: "DNS")
        return WaylinePickerMenu(style: .compact, fillsWidth: true) {
            Button(all) { selected.wrappedValue = [] }
            Divider()
            ForEach(keys, id: \.self) { key in
                Toggle(isOn: membership(key, in: selected)) {
                    Text(verbatim: "\(names[key] ?? "")   (\(groups[key]?.count ?? 0))")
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
                    Toggle(sources: rows.map { membership($0.id, in: $tests.selected) }, isOn: \.self) {
                        Text("全选当前结果", tableName: "DNS")
                    }
                    .waylineCheckbox(.compact).labelsHidden().disabled(rows.isEmpty || tests.running)
                    .help(String(localized: "全选当前结果", table: "DNS"))
                    Text("节点名称").frame(maxWidth: .infinity, alignment: .leading)
                    Text("来源").frame(width: sourceWidth, alignment: .leading)
                    Button {
                        tests.order.toggle()
                        position.scrollTo(edge: .top)
                    } label: {
                        HStack(spacing: 4) {
                            Text("延迟", tableName: "Nodes")
                            Image(systemName: tests.order == .original ? "arrow.up.arrow.down" :
                                  tests.order == .fastestFirst ? "arrow.up" : "arrow.down").accessibilityHidden(true)
                        }
                    }.buttonStyle(.plain).frame(width: 91, alignment: .trailing)
                        .accessibilityValue(sortDescription).help(sortDescription)
                }
                .padding(.horizontal, 10)
            }
            if rows.isEmpty {
                WaylineEmptyState(title: tests.rows.isEmpty ? String(localized: "暂无可选项") : String(localized: "没有匹配项"),
                                  size: .compact).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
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
        }.waylineListContainer()
    }

    private func pinned(_ id: String, _ label: String, _ symbol: String) -> some View {
        HStack(spacing: 10) {
            Button { choose(id) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark").foregroundStyle(theme.colors.accent)
                        .opacity(server.route == id ? 1 : 0).frame(width: 16)
                    Image(systemName: symbol).foregroundStyle(server.route == id ? theme.colors.accent : theme.colors.muted)
                    Text(label)
                    Spacer()
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(server.route == id ? .isSelected : [])
            timing(id, label)
        }
        .padding(.horizontal, 10).frame(height: 36)
        .background(server.route == id ? theme.colors.accent.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private func node(_ row: DNSOutlet, in rows: [DNSOutlet]) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: membership(row.id, in: $tests.selected)) {
                Text("勾选测速 · \(row.name) · \(row.source)", tableName: "DNS")
            }.waylineCheckbox(.compact).labelsHidden().disabled(tests.running)
            Button { choose(row.id) } label: {
                HStack(spacing: 10) {
                    HStack(spacing: 5) {
                        MemberLabel(row.name, region: row.id.hasPrefix("group:") ? nil : row.region, size: 19)
                        if server.route == row.id { Image(systemName: "checkmark").foregroundStyle(theme.colors.accent) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: row.source).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(theme.colors.muted).frame(width: sourceWidth, alignment: .leading)
                }.contentShape(Rectangle())
            }
            .buttonStyle(OutletSelectionStyle { pressed in
                // Keep the clicked route under the pointer while new replies arrive.
                pressedRows = pressed && tests.running ? rows : nil
            })
            .help(row.name + " · " + row.source)
            .accessibilityAddTraits(server.route == row.id ? .isSelected : [])
            timing(row.id, row.name)
        }
        .padding(.horizontal, 10).frame(height: 35)
        .background(server.route == row.id ? theme.colors.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func choose(_ id: String) {
        server.route = id
        close()
    }

    private func timing(_ id: String, _ name: String) -> some View {
        DNSOutletLatency(name: name, pending: tests.pending.contains(id), sample: tests.samples[id],
                         speed: model.overview?.settings.settings.kernel.speedTest ?? KernelSettings().speedTest) { run([id]) }
            .disabled(tests.running).frame(width: 91, alignment: .trailing)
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

    private var footer: some View {
        HStack(spacing: 12) {
            if tests.running {
                ProgressView().controlSize(.small)
                Text("\(tests.total - tests.pending.count) / \(tests.total)").monospacedDigit()
                Spacer()
                Button("停止") { tests.stop() }.buttonStyle(.waylineSecondary)
            } else {
                Text("已选 \(tests.selected.count) 个节点", tableName: "DNS")
                Button(String(localized: "清空选择", table: "DNS")) { tests.selected.removeAll() }
                    .buttonStyle(.link).foregroundStyle(theme.colors.accent).disabled(tests.selected.isEmpty)
                Spacer()
                Button(String(localized: "测速 (\(tests.selected.count))", table: "DNS"), systemImage: "speedometer") {
                    position.scrollTo(edge: .top)
                    run(tests.selected)
                }.buttonStyle(.waylinePrimary).disabled(tests.selected.isEmpty)
                    .help(String(localized: "同时测量选中节点的 DNS 查询耗时", table: "DNS"))
            }
        }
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
                        Label(String(localized: "测速"), systemImage: "speedometer").foregroundStyle(theme.colors.accent)
                    } else {
                        Text("未测速").foregroundStyle(theme.colors.muted)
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
