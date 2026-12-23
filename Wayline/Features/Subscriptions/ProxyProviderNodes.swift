import SwiftUI
import WaylineApplication
import WaylineDomain

/// A child page of the existing sheet. Only the outer SourceEditor may persist changes.
struct ProxyProviderNodes: View {
    let store: SubscriptionStore
    let document: SourceDocument
    let readOnly: Bool
    let inline: Bool
    let yaml: String
    let close: ((String,Int)?) -> Void
    @ViewState private var nodes = [SourceRow]()
    @ViewState private var query = ""
    @ViewState private var source = false
    @ViewState private var page = 0
    @ViewState private var selection: Selection?
    @ViewState private var loaded = false
    @ViewState private var originalNodes = [String]()
    private var dirty: Bool {
        if let acceptedText { return acceptedText != yaml }
        return !nodes.lazy.map(\.yaml).elementsEqual(originalNodes)
    }
    @ViewState private var bulk = false
    @ViewState private var revealed = false
    @ViewState private var text = ""
    @ViewState private var bulkBaseline = ""
    @ViewState private var acceptedText: String?
    @ViewState private var error: String?
    @ViewState private var discard = false
    @ViewState private var working = false
    @FocusState private var focused: Bool

    private struct Selection: Identifiable {
        let id = UUID()
        let index: Int?
        let row: SourceRow?
    }

    var body: some View {
        VStack(spacing: 0) {
            if let selection {
                PayloadNodeEditor(store: store, document: document, original: selection.row, readOnly: readOnly) { node in
                    if let node {
                        if nodes.indices.contains(where: { $0 != selection.index && nodes[$0].key(.nodes) == node.key(.nodes) }),
                           selection.row?.key(.nodes) != node.key(.nodes) || selection.index == nil {
                            throw SourceIssue.invalid(String(localized: "集合内已存在同名节点，请修改名称。", table: "Subscriptions"))
                        }
                        if let index = selection.index { nodes[index] = node }
                        else { nodes.append(node); query = ""; page = (nodes.count - 1) / 50 }
                        acceptedText = nil
                        source = false
                    }
                    self.selection = nil
                }.id(selection.id)
            } else {
                FrostDialog(size: .large, title: inline ? String(localized: "内联节点", table: "Subscriptions") : String(localized: "备用节点", table: "Subscriptions"),
                            subtitle: readOnly ? String(localized: "原始集合 · 只读", table: "Subscriptions") : String(localized: "完成后返回集合草稿，保存集合后才会写入。", table: "Subscriptions"),
                            symbol: "server.rack", error: error, busy: working,
                            enabled: readOnly || (bulk ? revealed : loaded), shortcut: readOnly ? .submit : .save,
                            cancelTitle: readOnly ? nil : String(localized: "取消"), cancel: readOnly ? finish : cancel,
                            primary: String(localized: "完成"), submit: finish) {
                    if !readOnly {
                        DialogModes(code: Binding(get: { bulk }, set: { switchMode($0) })).disabled(!loaded && error == nil)
                    }
                    if bulk {
                        if revealed {
                            Text("填写 YAML 节点列表，不含 payload 键。", tableName: "Subscriptions")
                            YAMLTextView(text: $text, editable: true).frame(height: 340)
                        } else {
                            WaylineNotice(String(localized: "节点 YAML 可能包含服务器地址、密码和私钥。", table: "Subscriptions"))
                            Button(String(localized: "显示并编辑节点 YAML", table: "Subscriptions")) { revealed = true }
                                .buttonStyle(.waylinePrimary).controlSize(.regular)
                        }
                    } else if loaded { listing }
                    else if error == nil { WaylineLoadingState(String(localized: "正在读取集合节点…", table: "Subscriptions"), delayed: true) }
                }
            }
        }
        .task {
            guard !loaded else { return }
            do {
                nodes = try await store.payloadNodes(yaml, validating: false)
                originalNodes = nodes.map(\.yaml)
                loaded = true
            }
            catch is CancellationError { }
            catch {
                self.error = sourceMessage(error)
                if !readOnly { switchMode(true) }
            }
        }
        .alert(String(localized: "放弃本次节点列表修改？", table: "Subscriptions"), isPresented: $discard) {
            Button(String(localized: "继续编辑", table: "Subscriptions"), role: .cancel) {}
            Button(String(localized: "放弃修改", table: "Subscriptions"), role: .destructive) { close(nil) }.keyboardShortcut(nil)
        }
    }

    @ViewBuilder private var listing: some View {
        if !readOnly {
            HStack {
                Button(String(localized: "添加节点", table: "Subscriptions"), systemImage: "plus") { selection = .init(index: nil, row: nil) }
                Button(source ? String(localized: "返回集合节点", table: "Subscriptions") : String(localized: "从来源复制", table: "Subscriptions"), systemImage: "doc.on.doc") {
                    source.toggle(); page = 0; query = ""
                }
            }.buttonStyle(.waylineGhost).controlSize(.small)
        }
        WaylineSearchField(title: source ? String(localized: "搜索来源节点", table: "Subscriptions") : String(localized: "搜索节点名称或协议", table: "Subscriptions"), query: $query, focus: $focused)
            .onChange(of: query) { page = 0 }
            .background { Button("查找") { focused = true }.keyboardShortcut("f").hidden() }
        let rows = source ? document[.nodes] : nodes
        let indexes = rows.indices.filter { i in
            let row = rows[i]
            return query.isEmpty || (!document.hidesName(row.title) && row.title.localizedCaseInsensitiveContains(query)) ||
                row.displayType(.nodes).localizedCaseInsensitiveContains(query)
        }
        let slice = WaylinePageRange(count: indexes.count, size: 50, index: page)
        HStack {
            Text("\(indexes.count) 个节点", tableName: "Subscriptions").foregroundStyle(.secondary)
            Spacer()
            if slice.last > 0 { WaylinePagination(slice) { page = $0 } }
        }
        if indexes.isEmpty {
            WaylineEmptyState(title: query.isEmpty ? String(localized: "暂无节点", table: "Subscriptions") : String(localized: "没有匹配的节点"),
                              size: .compact, reset: query.isEmpty ? nil : .init(searchOnly: true) { query = "" })
        }
        let visible = indexes[slice.range]
        ForEach(visible, id: \.self) { i in
            let row = rows[i]
            HStack {
                Button {
                    if source { copy(row, suffix: false) }
                    else { selection = .init(index: i, row: row) }
                } label: {
                    HStack {
                        MemberLabel.sourceNode(document.hidesName(row.title) ? "••••" : row.title)
                        Spacer()
                        Text(row.displayType(.nodes)).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.waylineRow)
                if source {
                    Button("复制") { copy(row, suffix: false) }.buttonStyle(.waylineGhost).controlSize(.small)
                } else if !readOnly {
                    Button("上移", systemImage: "arrow.up") { move(i, -1) }.disabled(i == 0 || !query.isEmpty)
                        .buttonStyle(.waylineIcon).controlSize(.small).help("上移")
                    Button("下移", systemImage: "arrow.down") { move(i, 1) }.disabled(i+1 == rows.count || !query.isEmpty)
                        .buttonStyle(.waylineIcon).controlSize(.small).help("下移")
                    Button("复制", systemImage: "doc.on.doc") { copy(row, suffix: true) }
                        .buttonStyle(.waylineIcon).controlSize(.small).help("复制")
                    Button("删除", systemImage: "minus.circle", role: .destructive) {
                        nodes.remove(at: i); acceptedText = nil
                    }.buttonStyle(.waylineIcon).controlSize(.small).help("删除")
                }
            }.waylineListRow(separator: i != visible.last)
        }
    }

    private func move(_ i: Int, _ delta: Int) {
        nodes.swapAt(i, i+delta)
        acceptedText = nil
        page = (i+delta)/50
    }

    private func copy(_ row: SourceRow, suffix: Bool) {
        let taken = Set(nodes.map { $0.key(.nodes) })
        let base = row.title == "••••" || document.hidesName(row.title) ? String(localized: "节点") : row.key(.nodes)
        var name = suffix ? String(localized: "\(base) 副本") : base
        var n = 1
        while taken.contains(name) { name = String(localized: "\(base) 副本 \(n)", table: "Subscriptions"); n += 1 }
        do {
            let draft = try store.draft(.nodes, yaml: row.yaml, fields: ["name":name])
            selection = .init(index: nil, row: draft)
        } catch { self.error = sourceMessage(error) }
    }

    private func cancel() {
        let changed = bulk && revealed && text != bulkBaseline ? text != yaml : dirty
        if changed { discard = true } else { close(nil) }
    }

    private func switchMode(_ code: Bool) {
        guard bulk != code else { return }
        if code {
            text = acceptedText ?? (dirty ? ProxyProviderDraft.sequence(nodes.map(\.yaml)) : yaml)
            bulkBaseline = text
            source = false
            revealed = false
            bulk = true
        } else if revealed || !loaded { parse(finish: false) }
        else { bulk = false }
    }

    private func parse(finish: Bool) {
        if loaded && text == bulkBaseline {
            bulk = false
            if finish { self.finish() }
            return
        }
        working = true
        Task {
            defer { working = false }
            do {
                nodes = try await store.payloadNodes(text)
                loaded = true
                acceptedText = text
                error = nil
                bulk = false
                page = 0
                if finish { self.finish() }
            } catch { self.error = sourceMessage(error) }
        }
    }

    private func finish() {
        if readOnly { close(nil) }
        else if bulk { parse(finish: true) }
        else if dirty { close((acceptedText ?? ProxyProviderDraft.sequence(nodes.map(\.yaml)), nodes.count)) }
        else { close(nil) }
    }
}

private struct PayloadNodeEditor: View {
    let store: SubscriptionStore
    let document: SourceDocument
    let original: SourceRow?
    let readOnly: Bool
    let finish: (SourceRow?) throws -> Void
    @ViewState private var values = [String:String]()
    @ViewState private var baseline = [String:String]()
    @ViewState private var options = NodeOptionDraft()
    @ViewState private var automaticPort = false
    @ViewState private var previous = [String:([String:String], [String:String], String, NodeOptionDraft)]()
    @ViewState private var yaml = ""
    @ViewState private var generated = ""
    @ViewState private var editedYAML = false
    @ViewState private var code = false
    @ViewState private var reveal = false
    @ViewState private var error: String?
    @ViewState private var discard = false

    @ViewState private var working = false

    var body: some View {
        FrostDialog(size: .large, title: readOnly ? String(localized: "节点详情", table: "Subscriptions") : original == nil ? String(localized: "添加节点", table: "Subscriptions") : String(localized: "编辑节点", table: "Subscriptions"),
                    subtitle: String(localized: "仅用于当前代理集合", table: "Subscriptions"), symbol: "server.rack", error: error, busy: working,
                    enabled: readOnly || !code || reveal, shortcut: readOnly ? .submit : .save,
                    cancelTitle: readOnly ? nil : String(localized: "取消"), cancel: readOnly ? submit : cancel,
                    primary: String(localized: "完成"), submit: submit) {
            DialogModes(code: Binding(get: { code }, set: { switchMode($0) }), readOnly: readOnly)
            if code {
                if reveal { YAMLTextView(text: $yaml, editable: !readOnly).frame(height: 340) }
                else { Button(String(localized: "显示可能含凭据的原文", table: "Subscriptions")) { reveal = true }.buttonStyle(.waylinePrimary).controlSize(.regular) }
            } else {
                NodeForm(document: document, index: nil, readOnly: readOnly, values: $values,
                         automaticPort: $automaticPort, options: $options, selectProtocol: select, embedded: true)
                    .id(values["type"])
            }
        }
        .onAppear {
            values = original?.values ?? NodeSettings("trojan").defaults
            automaticPort = original == nil
            yaml = original?.yaml ?? ""
            baseline = original?.values ?? [:]
        }
        .alert(String(localized: "放弃本次节点编辑？", table: "Subscriptions"), isPresented: $discard) {
            Button(String(localized: "继续编辑", table: "Subscriptions"), role: .cancel) {}
            Button(String(localized: "放弃修改", table: "Subscriptions"), role: .destructive) { try? finish(nil) }.keyboardShortcut(nil)
        }
    }

    private func select(_ type: String) {
        guard let old = values["type"], old != type else { return }
        previous[old] = (values, baseline, yaml, options)
        let backup = previous[type]
        var next = backup?.0 ?? NodeSettings(type).defaults
        for key in ["name", "server"] { next[key] = values[key] }
        next["port"] = automaticPort ? NodeSettings(type).defaultPort(tls: next["tls"] == "true") : values["port"]
        values = next
        baseline = backup?.1 ?? [:]
        yaml = backup?.2 ?? ""
        options = backup?.3 ?? NodeOptionDraft()
    }

    private func current() throws -> SourceRow {
        let edits = code ? [:] : values.filter { baseline[$0.key] != $0.value }
        return try store.draft(.nodes, yaml: yaml, fields: edits)
    }

    private func switchMode(_ next: Bool) {
        guard next != code else { return }
        do {
            if next {
                yaml = try current().yaml
                generated = yaml
                baseline = values
            } else if generated != yaml {
                values = try current().values
                editedYAML = yaml != (original?.yaml ?? "")
                baseline = values
                previous.removeAll()
                options = NodeOptionDraft()
                automaticPort = false
            }
            error = nil
            code = next
            reveal = false
        } catch { self.error = sourceMessage(error) }
    }

    private func cancel() {
        let initial = original?.values ?? NodeSettings("trojan").defaults
        let changed = code && yaml != generated
            ? yaml != (original?.yaml ?? "")
            : editedYAML || ResourceKind.nodes.formChanged(values, from: initial)
        if changed {
            discard = true
        } else { try? finish(nil) }
    }

    private func submit() {
        guard !working else { return }
        do {
            if readOnly { try finish(nil); return }
            let node = try current()
            guard GroupSettings.validName(node.key(.nodes)) else { throw SourceIssue.invalid(String(localized: "请填写有效节点名称。", table: "Subscriptions")) }
            let settings = NodeSettings(node.type)
            if settings.known {
                working = true
                Task {
                    defer { working = false }
                    do {
                        _ = try await store.payloadNodes(ProxyProviderDraft.sequence([node.yaml]))
                        try finish(node)
                    } catch { self.error = sourceMessage(error) }
                }
                return
            } else if !ProxyProviderSettings.protocols.contains(node.type) {
                guard let original, try store.draft(.nodes, yaml: original.yaml, fields: ["name":node.key(.nodes)]).yaml == node.yaml
                else { throw SourceIssue.invalid(String(localized: "未知协议只允许保留原定义或复制改名。", table: "Subscriptions")) }
            }
            try finish(node)
        } catch { self.error = sourceMessage(error) }
    }
}
