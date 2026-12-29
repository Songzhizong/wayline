import SwiftUI
import WaylineDomain

struct RuleAddressField: View {
    @Environment(\.wayline) private var theme
    @Binding var input: RuleAddressInput
    let excluded: Bool
    let expand: () -> Void
    var focus: FocusState<RuleEditorField?>.Binding?
    @FocusState private var editing: Bool
    @ViewState private var help = false

    private var title: String {
        excluded ? String(localized: "从服务中排除", table: "Rules") : String(localized: "自定义地址", table: "Rules")
    }

    var body: some View {
        let rows = input.rows
        let report = input.report
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if !rows.isEmpty || input.batch || input.editing != nil {
                    WaylineDisclosureHeader(expanded: !input.collapsed, toggle: { input.collapsed.toggle() }) {
                        Text(title)
                        WaylineCountBadge(report.items.count, inline: true)
                    }
                } else {
                    Text(title).font(theme.fonts.label)
                }
                Spacer(minLength: 0)
                if input.batch {
                    Button(String(localized: "展开编辑", table: "Rules"), systemImage: "arrow.up.left.and.arrow.down.right", action: expand)
                    Button(String(localized: "语法帮助", table: "Rules")) { help = true }
                        .popover(isPresented: $help) { RuleAddressHelp() }
                    Button(String(localized: "返回列表", table: "Rules")) { input.confirm() }.disabled(report.issue != nil)
                } else {
                    Button(rows.isEmpty ? String(localized: "批量输入", table: "Rules") : String(localized: "批量编辑", table: "Rules")) {
                        input.showBatch()
                    }
                    if input.editing == nil {
                        let add = excluded ? String(localized: "添加排除地址", table: "Rules") : String(localized: "添加地址", table: "Rules")
                        Button(add, systemImage: "plus") { input.edit(rows.count) }
                    }
                }
            }.buttonStyle(.waylineGhost).controlSize(.small)
            if !input.collapsed {
                if input.batch {
                    RuleTextField(title: title, hint: "example.org; *.example.org; 192.0.2.0/24",
                                  text: $input.text, field: excluded ? .exclusions : .hosts, focus: focus, issue: report.issue)
                        .frame(height: 126)
                } else if !rows.isEmpty || input.editing != nil {
                    list(rows)
                }
                if input.batch || rows.count > 1 { RuleFeedback(report: report) }
                if excluded && (input.editing != nil || input.batch || !rows.isEmpty) {
                    Text("仅影响关联服务，不影响自定义地址。IP 排除需要连接已有目标 IP。", tableName: "Rules")
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                }
            } else if excluded && !rows.isEmpty {
                Text("仅对关联服务生效", tableName: "Rules").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
        }
    }

    private func list(_ rows: [String]) -> some View {
        let count = rows.count + (input.editing == rows.count ? 1 : 0)
        return ScrollViewReader { proxy in
            WaylineScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { i in
                        HStack(spacing: 0) {
                            if input.editing == i { editor }
                            else if rows.indices.contains(i) { row(rows[i], index: i).disabled(input.editing != nil) }
                        }
                        .padding(.leading, 8).padding(.trailing, 14)
                        .frame(height: 34)
                        .overlay(alignment: .bottom) { if i + 1 < count { Divider() } }
                    }
                }
            }
            .frame(height: CGFloat(min(5, count)) * 34)
            .onChange(of: input.editing, initial: true) { _, index in
                if let index { proxy.scrollTo(index, anchor: .center) }
            }
        }.waylineCardSurface(.compact)
    }

    private var editor: some View {
        HStack(spacing: 6) {
            WaylineField(focused: editing, size: .compact, issue: input.value.isEmpty ? nil : input.issue) {
                TextField("example.org", text: Binding(get: { input.value }, set: { input.update($0) }))
                    .focused($editing).accessibilityLabel(title)
                    .task { await Task.yield(); editing = true }
                    .onSubmit { input.confirm() }
                    .onExitCommand { input.editing = nil }
            }
            scope(input.value, prefix: input.prefix) { input.prefix = $0 }
            Group {
                Button("完成", systemImage: "checkmark") { input.confirm() }.disabled(input.issue != nil)
                Button("取消", systemImage: "xmark") { input.editing = nil }
            }.buttonStyle(.waylineIcon).labelStyle(.iconOnly)
        }.controlSize(.small)
    }

    private func row(_ raw: String, index: Int) -> some View {
        let prefix = RuleAddressInput.scope(raw)
        let value = String(raw.dropFirst(prefix.count))
        return HStack(spacing: 8) {
            Button { input.edit(index) } label: {
                Text(verbatim: value).lineLimit(1).truncationMode(.middle).help(value)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            scope(value, prefix: prefix) { next in
                input.edit(index)
                input.prefix = next
                input.confirm()
            }
            Menu {
                Button("编辑") { input.edit(index) }
                Button("移除") { input.remove(index) }
            } label: { Label("更多操作", systemImage: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
        }
    }

    @ViewBuilder private func scope(_ host: String, prefix: String, choose: @escaping (String) -> Void) -> some View {
        if RuleAddressInput.isNetwork(host) {
            Text(host.contains("/") ? String(localized: "网段", table: "Rules") : "IP").foregroundStyle(.secondary)
        } else {
            let options = ["", "+.", "*."]
            let titles = [String(localized: "仅此域名", table: "Connections"), String(localized: "此域名及子域名", table: "Rules"),
                          String(localized: "仅子域名", table: "Rules")]
            let example = host.isEmpty ? "example.org" : host
            let hints = [example, example + ", www." + example, String(localized: "不包含 \(example) 本身。", table: "Connections")]
            WaylinePickerMenu(style: .compact) {
                ForEach(options.indices, id: \.self) { i in
                    Toggle(isOn: Binding(get: { prefix == options[i] }, set: { if $0 { choose(options[i]) } })) {
                        Text(titles[i])
                        Text(hints[i])
                    }
                }
            } label: { Text(titles[options.firstIndex(of: prefix) ?? 0]) }
            .fixedSize()
        }
    }
}

struct RuleAddressHelp: View {
    var body: some View {
        WaylineHelpPopover(title: String(localized: "语法帮助", table: "Rules")) {
            Text("用分号或换行分隔域名、IP 或网段。*.example.org 仅匹配子域名，+.example.org 同时匹配根域名和子域名。", tableName: "Rules")
        }
    }
}

struct ExpandedAddresses: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dialogHeight) private var available
    @Binding var text: String
    let excluded: Bool
    let name: String
    let collapse: () -> Void
    @ViewState private var help = false
    @FocusState private var focused: Bool

    var body: some View {
        let report = RuleInputReport(hosts: text)
        let title = excluded ? String(localized: "编辑排除地址", table: "Rules") : String(localized: "编辑自定义地址", table: "Rules")
        VStack(alignment: .leading, spacing: theme.metrics.medium) {
            DialogHeader(size: .large, title: title, subtitle: name, symbol: "square.and.pencil", tint: theme.colors.mint,
                         accessory: AnyView(Button(String(localized: "收起编辑", table: "Rules"), systemImage: "arrow.down.right.and.arrow.up.left", action: collapse).buttonStyle(.waylineGhost)))
            WaylineEditor(title: title, focused: focused, issue: report.issue) {
                TextEditor(text: $text).focused($focused).task { await Task.yield(); focused = true }
            }
            HStack {
                RuleFeedback(report: report)
                Spacer()
                Button(String(localized: "语法帮助", table: "Rules"), systemImage: "questionmark.circle") { help = true }
                    .buttonStyle(.waylineGhost).fixedSize().popover(isPresented: $help) { RuleAddressHelp() }
            }
        }
        .padding(theme.metrics.section).frame(width: theme.metrics.largeSheet, height: theme.metrics.dialogLimit(available))
        .dialogSurface().onExitCommand(perform: collapse)
    }
}
