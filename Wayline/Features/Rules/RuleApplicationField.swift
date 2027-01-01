import SwiftUI
import WaylineDomain

struct RuleApplicationField: View {
    @Environment(\.wayline) private var theme
    let lookup: RuleApplications
    @Binding var rule: PersonalRule
    @Binding var entry: ApplicationEntry
    @Binding var error: String?
    private struct Running: Identifiable {
        let id = UUID()
        let urls: [URL]
        let startedEmpty: Bool
    }
    @ViewState private var running: Running?
    @ViewState private var targeted = false
    @ViewState private var query = ""
    @FocusState private var inlineFocus: Bool

    var focus: FocusState<RuleEditorField?>.Binding?
    @ViewState private var showRecognition = false

    var body: some View {
        let report = RuleInputReport(entry, rule: rule)
        let empty = entry.empty && entry.pending.isEmpty && !entry.batch && entry.editing == nil
        let layout = (running?.startedEmpty ?? empty) ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout())
        VStack(alignment: .leading, spacing: 6) {
            layout {
                HStack {
                    RuleFieldLabel(field: .apps)
                    Spacer(minLength: 0)
                    if empty { Text("任意应用", tableName: "Rules").foregroundStyle(theme.colors.muted) }
                }
                actions.controlSize((running?.startedEmpty ?? empty) ? .regular : .small).layoutPriority(1)
            }
            if entry.batch {
                RuleTextField(title: String(localized: "应用程序"), hint: "Example; worker*; Editor.app", text: $entry.text,
                              focus: focus, issue: report.issue)
                    .frame(height: 112)
                HStack {
                    RuleFeedback(report: report)
                    Spacer(minLength: 0)
                    if !report.details.isEmpty {
                        Button { showRecognition = true } label: {
                            HStack(spacing: 4) { Text("查看识别结果", tableName: "Rules"); Image(systemName: "chevron.down") }
                        }.buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
                            .popover(isPresented: $showRecognition) {
                                WaylineHelpPopover(title: String(localized: "查看识别结果", table: "Rules"), width: 448) {
                                    RuleRecognitionList(items: report.details)
                                }
                            }
                    }
                }
            } else { applicationList }
            bindings.disabled(entry.editing != nil)
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, entry.editing == nil else { return false }
            return attempt { try entry.insert(urls, into: &rule) }
        } isTargeted: { targeted = $0 }
        .overlay { if targeted { RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor, lineWidth: 2) } }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            Button(String(localized: "运行中的应用", table: "Rules")) {
                query = ""
                running = Running(urls: RuleApplications.candidates(lookup.running()), startedEmpty: entry.empty && entry.pending.isEmpty && !entry.batch)
            }.buttonStyle(.waylineSecondary).popover(item: $running) { runningPicker($0.urls) }
            applicationMenu(String(localized: "选择应用", table: "Rules")) {
                Button(String(localized: "选择整个应用…", table: "Rules")) { choose(true) }
                Button("选择可执行文件…") { choose(false) }
            }
            if running?.startedEmpty ?? (entry.empty && !entry.batch) { Spacer(minLength: 0) }
            Button(entry.batch ? String(localized: "返回列表", table: "Rules") :
                    entry.empty ? String(localized: "手动输入", table: "Rules") : String(localized: "批量编辑", table: "Rules")) {
                if entry.batch { attempt { try entry.showList(for: rule) } }
                else { entry.batch = true }
            }.buttonStyle(.waylineGhost)
        }.disabled(entry.editing != nil)
    }

    @ViewBuilder private var applicationList: some View {
        let lines = entry.editing?.lines ?? entry.lines
        let items = (try? ApplicationEntry(text: lines.joined(separator: "\n")).inputs(for: rule)) ?? []
        let chips = items.count <= 4 && items.allSatisfy { if case .condition(.bundle) = $0 { true } else { false } }
        if !items.isEmpty && items.count == lines.count {
            if chips {
                WaylineFilterBar {
                    ForEach(items.indices, id: \.self) { i in
                        if case .condition(.bundle(let path)) = items[i] {
                            HStack(spacing: 8) {
                                ApplicationIcon(path: path, size: 20)
                                Text(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
                                    .lineLimit(1).truncationMode(.middle).help(path)
                                Button { entry.remove(.bundle(path), from: &rule) } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                                    .accessibilityLabel(String(localized: "移除\(path)"))
                            }.padding(.horizontal, 10).padding(.vertical, 5).waylineCardSurface(.compact)
                        }
                    }
                }
            } else {
                WaylineScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(lines.indices, id: \.self) { i in
                            HStack {
                                if entry.editing?.index == i { inlineEditor }
                                else {
                                    let app = items[i]
                                    if case .condition(.bundle(let path)) = app { ApplicationIcon(path: path, size: 20) }
                                    else if lines[i].hasPrefix("/") { Image(systemName: "folder").frame(width: 20) }
                                    else { ProcessArtwork.terminal.frame(width: 20, height: 20) }
                                    Button {
                                        entry.editing = .init(lines: lines, index: i, value: lines[i])
                                    } label: {
                                        Text(app.displayValue).lineLimit(1).truncationMode(.middle).help(lines[i])
                                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                    }.buttonStyle(.plain).disabled(entry.editing != nil)
                                    Text(app.kind).foregroundStyle(theme.colors.muted)
                                    remove(lines[i]) {
                                        var next = lines
                                        next.remove(at: i)
                                        entry.text = next.joined(separator: "\n")
                                    }.disabled(entry.editing != nil)
                                }
                            }.frame(height: 34).padding(.horizontal, 12)
                            if i < lines.count - 1 { Divider() }
                        }
                    }
                }.frame(height: CGFloat(min(5, lines.count)) * 35).waylineCardSurface(.compact)
            }
        }
    }

    private var inlineEditor: some View {
        let value = entry.editing?.value ?? ""
        let issue = RuleInputReport(entry, rule: rule).issue
        return HStack {
            WaylineField(focused: inlineFocus, size: .compact, issue: issue) {
                TextField(String(localized: "应用程序"), text: Binding(get: { entry.editing?.value ?? "" }, set: { entry.replaceLine($0) }))
                    .focused($inlineFocus).task { await Task.yield(); inlineFocus = true }
                    .onSubmit { attempt { try entry.showList(for: rule) } }
                    .onExitCommand { entry.cancelLine() }
            }
            if let input = try? PersonalRule.ApplicationInput.parse(value).first {
                Text(input.kind).foregroundStyle(theme.colors.muted)
            }
            Button("完成", systemImage: "checkmark") { attempt { try entry.showList(for: rule) } }.disabled(issue != nil)
            Button("取消", systemImage: "xmark") { entry.cancelLine() }
        }.buttonStyle(.waylineIcon).labelStyle(.iconOnly)
    }

    @ViewBuilder private var bindings: some View {
        let lines = Set(entry.pickerLines(for: rule))
        ForEach(entry.pending) { pending in
            HStack {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(theme.colors.warning)
                Text(pending.choices.isEmpty ? String(localized: "未找到") : String(localized: "有多个候选", table: "Rules"))
                Text(verbatim: pending.label).lineLimit(1).truncationMode(.middle).help(pending.label)
                Spacer()
                selection(String(localized: "选择应用", table: "Rules"), choices: pending.choices) { url in
                    try entry.insert([url], into: &rule, requireApp: true)
                    entry.pending.removeAll { $0.id == pending.id }
                }
                remove(pending.label) { entry.pending.removeAll { $0.id == pending.id } }
            }
        }
        ForEach(rule.bundlePaths ?? [], id: \.self) { path in
            let id = rule.bundleIdentifiers?[path]
            if lines.contains(ApplicationEntry.line(.bundle(path))), !RuleApplications.available(path, id: id) {
                HStack {
                    WaylineStatusBadge(.init(String(localized: "已失效"), .warning), style: .inline, marker: .symbol).fixedSize()
                    Text(verbatim: path).lineLimit(1).truncationMode(.middle).help(path)
                    Spacer()
                    selection(String(localized: "重新绑定", table: "Rules"), choices: RuleApplications.candidates(id.map(lookup.byID) ?? [], id: id)) { url in
                        var next = rule
                        var updated = entry
                        updated.remove(.bundle(path), from: &next)
                        try updated.insert([url], into: &next, requireApp: true)
                        rule = next
                        entry = updated
                    }
                    remove(path) { entry.remove(.bundle(path), from: &rule) }
                }
            }
        }
    }

    private func remove(_ name: String, action: @escaping () -> Void) -> some View {
        Button { action(); error = nil } label: { Image(systemName: "minus.circle") }
            .buttonStyle(.waylineIcon).controlSize(.small).accessibilityLabel(String(localized: "移除\(name)"))
    }

    private func applicationMenu(_ title: String, @ViewBuilder options: () -> some View) -> some View {
        Menu(content: options) {
            HStack(spacing: theme.metrics.small) {
                Text(verbatim: title)
                Image(systemName: "chevron.down").font(theme.fonts.caption.weight(.semibold)).accessibilityHidden(true)
            }
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(.waylineSecondary).controlSize(.small).fixedSize()
    }

    private func selection(_ title: String, choices: [URL], apply: @escaping (URL) throws -> Void) -> some View {
        applicationMenu(title) {
            ForEach(choices, id: \.path) { url in
                Button(url.path) { attempt { try apply(url) } }
            }
            Button(String(localized: "从 Finder 选择…", table: "Rules")) {
                attempt {
                    if let file = try RuleExecutable.choose(application: true, returnBundle: true) { try apply(file) }
                }
            }
        }
    }

    private func toggle(_ url: URL, selected: Bool) {
        if selected { entry.remove(.bundle(url.path), from: &rule) }
        else { attempt { try entry.insert([url], into: &rule, requireApp: true) } }
    }

    private func runningPicker(_ urls: [URL]) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = urls.filter { url in
            let name = term.contains("/") ? url.path : url.deletingPathExtension().lastPathComponent
            return term.isEmpty || name.localizedCaseInsensitiveContains(term)
        }
        let lines = Set(entry.pickerLines(for: rule))
        let selected = urls.filter { lines.contains(ApplicationEntry.line(.bundle($0.path))) }
        return VStack(alignment: .leading, spacing: 10) {
            Text("运行中的应用", tableName: "Rules").font(theme.fonts.section)
            WaylineSearchField(title: String(localized: "搜索应用", table: "Rules"), query: $query, autofocus: true)
                .onSubmit {
                    if term.isEmpty { running = nil }
                    else if filtered.count == 1, let url = filtered.first { toggle(url, selected: selected.contains(url)) }
                }
            WaylineScrollView(parentInset: theme.metrics.large) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if filtered.isEmpty {
                        WaylineEmptyState(title: String(localized: "没有可选择的运行中应用", table: "Rules"), size: .compact)
                    }
                    ForEach(filtered, id: \.path) { url in
                        let chosen = selected.contains(url)
                        Button { toggle(url, selected: chosen) } label: {
                            HStack {
                                ApplicationIcon(path: url.path, size: 23)
                                Text(verbatim: url.deletingPathExtension().lastPathComponent).lineLimit(1)
                                Spacer()
                                if chosen { Image(systemName: "checkmark").foregroundStyle(theme.colors.accent) }
                            }.padding(.horizontal, 6).frame(height: 32).contentShape(Rectangle())
                        }.buttonStyle(.waylineRow).help(url.path)
                            .waylineListRow(.compact, selected: chosen, radius: theme.metrics.iconRadius)
                            .accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                }
            }.frame(height: min(274, CGFloat(max(2, urls.count)) * 34))
            Divider()
            HStack {
                Text("已选择 \(selected.count) 个应用", tableName: "Rules")
                Spacer()
                Button("完成") { running = nil }.buttonStyle(.waylineGhost)
            }
        }.padding(theme.metrics.large).frame(width: 350)
    }

    private func choose(_ app: Bool) {
        attempt {
            if let file = try RuleExecutable.choose(application: app, returnBundle: app) {
                try entry.insert([file], into: &rule, requireApp: app)
            }
        }
    }

    @discardableResult private func attempt(_ action: () throws -> Void) -> Bool {
        do { try action(); error = nil; return true }
        catch { self.error = sourceMessage(error); return false }
    }
}
