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
    }
    @ViewState private var running: Running?
    @ViewState private var targeted = false
    let height: CGFloat

    var focus: FocusState<RuleEditorField?>.Binding?
    var include: Binding<Bool>?
    @ViewState private var showRecognition = false

    var body: some View {
        let enabled = include?.wrappedValue ?? true
        let report = RuleInputReport(enabled ? entry : ApplicationEntry(), rule: rule)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                RuleFieldLabel(field: .apps, include: include)
                Spacer()
                Button(String(localized: "运行中的应用", table: "Rules")) {
                    running = Running(urls: RuleApplications.candidates(lookup.running()))
                }.buttonStyle(.waylineSecondary).popover(item: $running) { runningPicker($0.urls) }
                    .disabled(!enabled)
                applicationMenu(String(localized: "选择应用", table: "Rules")) {
                    Button(String(localized: "选择整个应用…", table: "Rules")) { choose(true) }
                    Button("选择可执行文件…") { choose(false) }
                }.disabled(!enabled)
            }.controlSize(.small)
            RuleTextField(title: String(localized: "应用程序"), hint: "Cursor; Google Chrome*; Editor.app", text: $entry.text,
                          focus: focus, issue: report.issue)
                .frame(height: height).disabled(!enabled)
            HStack {
                RuleFeedback(report: report)
                Spacer(minLength: 0)
                if !report.details.isEmpty {
                    Button { showRecognition = true } label: {
                        HStack(spacing: 4) { Text("查看识别结果", tableName: "Rules"); Image(systemName: "chevron.down") }
                    }.buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
                        .popover(isPresented: $showRecognition) {
                            RuleRecognitionList(items: report.details).padding(theme.metrics.large)
                        }
                }
            }
            if enabled { bindings }
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard enabled, !urls.isEmpty else { return false }
            return attempt { try entry.insert(urls, into: &rule) }
        } isTargeted: { targeted = $0 }
        .overlay { if targeted && enabled { RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor, lineWidth: 2) } }
    }

    @ViewBuilder private var bindings: some View {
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
            if entry.lines.contains(ApplicationEntry.line(.bundle(path))), !RuleApplications.available(path, id: id) {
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

    private func runningPicker(_ urls: [URL]) -> some View {
        WaylineScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if urls.isEmpty { WaylineEmptyState(title: String(localized: "没有可选择的运行中应用", table: "Rules"), size: .compact) }
                ForEach(urls, id: \.path) { url in
                    Button {
                        running = nil
                        attempt { try entry.insert([url], into: &rule, requireApp: true) }
                    } label: {
                        HStack {
                            ApplicationIcon(path: url.path, size: 24)
                            VStack(alignment: .leading) {
                                Text(verbatim: url.lastPathComponent)
                                Text(verbatim: url.path).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                            }.lineLimit(1)
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.waylineRow).help(url.path)
                        .waylineListRow(.comfortable, radius: theme.metrics.iconRadius)
                }
            }.padding()
        }.frame(width: 360, height: min(340, CGFloat(max(1, urls.count)) * 46 + 32))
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
