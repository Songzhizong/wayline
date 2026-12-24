import SwiftUI
import WaylineDomain
import WaylineApplication

private typealias Category = SettingsCategory

private extension SettingsCategory {
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .proxy: "slider.horizontal.3"
        case .capture: "globe"
        case .core: "cpu"
        case .advanced: "switch.2"
        case .about: "info.circle"
        }
    }
}

struct SettingsPage: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.wayline) private var theme
    private var feedback: SettingsFeedback { session.feedback }

    private var presentation: SettingsPresentation { feedback.presentation }

    private func status(_ rows: [SettingsDiagnostic], _ item: Category) -> String {
        var parts = [String]()
        for level in [SettingsDiagnostic.Level.error, .warning] {
            let count = rows.filter { $0.level == level }.count
            if count > 0 { parts.append(String(localized: "\(count) 个") + level.title) }
        }
        if changed(item) { parts.append(String(localized: "有未保存的更改", table: "Settings")) }
        return parts.joined(separator: "，")
    }
    let session: AppSession
    private var editor: ProxyEditor { session.proxyEditor }
    private var model: OverviewModel { session.overview }
    @ViewState private var selected: Category = .proxy
    @FocusState private var categoryListFocused: Bool

    init(session: AppSession) {
        self.session = session
        _selected = State(initialValue: session.navigation.category)
    }
    @ViewState private var query = ""
    @ViewState private var repaired = false
    private var store: SettingsStore { editor.store }
    private var savedFilter: String { String(localized: "已保存的参数错误", table: "Settings") }
    private var startupFilter: String { String(localized: "启动问题", table: "Settings") }

    @ViewState private var cursor: SettingID?
    @ViewState private var focus = 0
    @ViewState private var popup = false
    @ViewState private var location: SettingLocation?

    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var pagesOnly: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare(String(localized: "未保存")) == .orderedSame }

    private var results: [SettingsSearch.Hit] {
        guard searching else { return [] }
        if query == savedFilter || query == startupFilter {
            let items = query == savedFilter ? store.issues : store.startBlock?.issues ?? []
            return SettingsSearch.problems(items, dirty: presentation.changed)
        }
        return presentation.results(query, coreName: model.core.descriptor.name)
    }

    private func reveal(_ request: SettingLocation) {
        popup = false
        selected = request.item.category
        location = request.resolved(in: session)
    }

    private func open(_ hit: SettingsSearch.Hit) {
        cursor = hit.id
        if pagesOnly {
            popup = false
            location = nil
            selected = hit.item.category
        } else {
            reveal(SettingLocation(field: hit.id, level: hit.level))
        }
    }

    private func changed(_ category: Category) -> Bool {
        guard let page = category.draftPage else { return false }
        return presentation.changed.contains(page)
    }

    private func warningBanner(_ warning: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(warning, systemImage: "exclamationmark.triangle")
                .foregroundStyle(theme.colors.warning).fixedSize(horizontal: false, vertical: true)
            HStack {
                if editor.store.canRecover {
                    Button(String(localized: "恢复设置…", table: "Settings")) {
                        session.navigation.show(.restore)
                    }.buttonStyle(.waylinePrimary).controlSize(.regular)
                }
                Button("重新读取") {
                    editor.store.reloadSettings()
                    if editor.store.loadError == nil { session.refreshEditors() }
                }.buttonStyle(.waylineSecondary).controlSize(.regular)
                if let root = session.maintenance?.root {
                    Button(String(localized: "在 Finder 中显示", table: "Settings")) {
                        NSWorkspace.shared.activateFileViewerSelecting([root.appending(path: "settings.json")])
                    }.buttonStyle(.waylineSecondary).controlSize(.regular)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
    }

    var body: some View {
        GeometryReader { frame in
            let compact = frame.size.width < 790
            let hits = results
            let active = hits.first(where: { $0.id == cursor }) ?? hits.first
            let searchNavigation = WaylineSearchField.ResultNavigation(focusRequest: focus) { delta in
                popup = true
                guard let index = hits.firstIndex(where: { $0.id == active?.id }) else { return }
                cursor = hits[min(hits.count - 1, max(0, index + delta))].id
            } submit: {
                if let active { open(active) }
            } reopen: { popup = true } dismiss: { popup = false }
            let list = SettingsResults(hits: hits, selected: active?.id, pagesOnly: pagesOnly,
                                       open: open, clear: { query = "" })
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if !compact {
                        VStack(spacing: 0) {
                            if searching { list.padding(.top, theme.metrics.medium) } else { navigation }
                        }
                        .frame(width: min(230, frame.size.width * 0.235))
                        .onAppear {
                            if !searching { categoryListFocused = true }
                        }
                        Divider()
                    }
                    VStack(spacing: 0) {
                        if let warning = editor.store.loadError {
                            warningBanner(warning)
                        } else if !store.issues.isEmpty {
                            SettingsHealthView(session: session) {
                                query = savedFilter
                                popup = true
                            }
                        } else if let file = editor.store.archivedFile {
                            HStack {
                                Label(String(localized: "设置已恢复，损坏原件已保留。", table: "Settings"), systemImage: "checkmark.circle")
                                Button(String(localized: "在 Finder 中显示", table: "Settings")) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                                    .buttonStyle(.waylineSecondary).controlSize(.small)
                                Button("关闭", systemImage: "xmark") { editor.store.dismissRecoveryNotice() }
                                    .buttonStyle(.waylineIcon).controlSize(.small).help("关闭")
                            }.padding(12)
                        }
                        if let block = store.startBlock, block.issues.isEmpty || store.issues.isEmpty {
                            StartupBanner(store: store, navigation: session.navigation, block: block)
                        } else if repaired {
                            Label(String(localized: "设置参数已修复，已恢复正常保存和备份。", table: "Settings"), systemImage: "checkmark.circle")
                                .foregroundStyle(theme.colors.success).padding(10)
                        }
                        if let reason = location?.reason {
                            Label(reason, systemImage: "info.circle")
                                .font(theme.fonts.compactBody).padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        detail.disabled((editor.store.loadError != nil || feedback.saving) && selected.draftPage != nil)
                            .overlay(alignment: .bottom) { saveNotice }
                            .environment(\.settingLocation, location)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .overlay(alignment: .topLeading) {
                    if compact && searching && popup {
                        Color.clear.contentShape(Rectangle()).onTapGesture { popup = false }
                            .overlay(alignment: .topLeading) {
                                list.padding(.top, 10)
                                    .frame(width: min(390, frame.size.width - 218),
                                           height: min(frame.size.height - 80, CGFloat(min(6, hits.count)) * 65 + 92))
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                                    .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                                    .padding(.leading, 72)
                            }
                    }
                }
            }
            .toolbar {
                WaylinePageHeader(title: String(localized: "设置"), compact: compact) {
                    WaylineSearchField(title: String(localized: "搜索设置", table: "Settings"), query: $query, size: .compact, navigation: searchNavigation)
                        .frame(width: compact ? 164 : 280)
                    if compact { categoryMenu }
                }
            }
        }
        .background {
            Button(String(localized: "搜索设置", table: "Settings")) { focus += 1; popup = true }
                .keyboardShortcut("f", modifiers: .command).hidden()
        }
        .onChange(of: selected) { _, category in
            popup = query == startupFilter && location?.showStartIssues == true
            feedback.notice = nil
            session.navigation.category = category
            if location?.item.category != category { location = nil }
        }
        .onChange(of: query) { _, _ in
            cursor = nil
            popup = searching
            if !searching || query == savedFilter || query == startupFilter { presentation.clearQuery() }
        }
        .onDisappear {
            presentation.clearQuery()
            feedback.notice = nil
        }
        .onChange(of: presentation.changed) { _, pages in
            if let notice = feedback.notice, pages.contains(notice.page) { feedback.notice = nil }
        }
        .task(id: feedback.notice?.id) {
            guard let id = feedback.notice?.id else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            if feedback.notice?.id == id { feedback.notice = nil }
        }
        .task(id: location?.token) {
            guard location != nil else { return }
            do { try await Task.sleep(for: .seconds(2)); location = nil } catch {}
        }
        .onChange(of: store.issues) { old, issues in
            if !old.isEmpty && issues.isEmpty {
                repaired = true
                if query == savedFilter { query = "" }
            }
        }
        .onChange(of: store.startBlock?.id) { _, _ in
            if query == startupFilter && store.startBlock?.issues.isEmpty != false { query = "" }
        }
        .task(id: repaired) {
            guard repaired else { return }
            do { try await Task.sleep(for: .seconds(3)); repaired = false } catch {}
        }
        .environment(feedback)
        .task(id: phase == .active) {
            guard phase == .active else { return }
            async let interfaces: Void = session.kernelEditor.refreshInBackground()
            await session.captureEditor.system.refreshInBackground()
            await interfaces
        }
        .onChange(of: presentation.changed.isEmpty) { _, empty in
            if empty { feedback.includeDrafts = false }
        }
        .onChange(of: session.navigation.request, initial: true) { _, request in
            guard let request else { return }
            query = request.showStartIssues ? startupFilter : ""
            reveal(request)
            if request.showStartIssues { popup = true }
            session.navigation.request = nil
        }
    }

    @ViewBuilder private var saveNotice: some View {
        // When two or more other drafts remain, the action bar shows this message itself.
        if let notice = feedback.notice, notice.page == selected.draftPage,
           presentation.changed.count < 2, !presentation.changed.contains(notice.page) {
            WaylineNotice(notice.message, kind: .success, inline: true)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 14)
                .allowsHitTesting(false)
        }
    }

    private func categoryTitle(_ item: Category) -> String {
        let prefix = presentation.problems(item).first.map { $0.level == .error ? "⊗ " : "⚠ " } ?? ""
        return prefix + item.localizedTitle + (changed(item) ? String(localized: " · 未保存", table: "Settings") : "")
    }

    private var categoryMenu: some View {
        WaylinePickerMenu(style: .compact, fillsWidth: true) {
            Picker("分类", selection: $selected) {
                ForEach(Category.allCases) { item in
                    let rows = presentation.problems(item)
                    Text(categoryTitle(item))
                        .accessibilityLabel(item.localizedTitle + " " + status(rows, item)).tag(item)
                }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            if let level = presentation.problems(selected).first?.level {
                DiagnosticIcon(level: level).font(theme.fonts.compactBody)
            }
            Text(selected.localizedTitle)
            if changed(selected) { WaylineStatusDot(.info, size: .compact) }
        }.frame(width: 148)
            .accessibilityLabel("分类")
            .accessibilityValue(selected.localizedTitle + " " + status(presentation.problems(selected), selected))
    }

    private var navigation: some View {
        List(selection: $selected) {
            section(String(localized: "应用"), [.general, .appearance])
            section(String(localized: "网络"), [.proxy, .capture, .core])
            section(String(localized: "其他"), [.advanced, .about])
        }
        .listStyle(.sidebar)
        .focused($categoryListFocused)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 36)
    }

    @ViewBuilder private func section(_ title: String, _ items: [Category]) -> some View {
        Section(title) {
            ForEach(items) { item in
                let rows = presentation.problems(item)
                Label(item.localizedTitle, systemImage: item.icon)
                    .font(theme.fonts.input)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .overlay(alignment: .trailing) {
                        HStack(spacing: 5) {
                            if let level = rows.first?.level {
                                DiagnosticIcon(level: level).font(theme.fonts.compactBody)
                                    .background(selected == item ? Color.white : .clear, in: Circle())
                            }
                            if changed(item) {
                                WaylineStatusDot(.info, size: .compact, selected: selected == item)
                                    .accessibilityHidden(true)
                            }
                        }.help(status(rows, item))
                    }
                    .accessibilityValue(status(rows, item))
                    .padding(.horizontal, 10)
                    .listRowInsets(EdgeInsets())
                    .waylineScrollContent().tag(item)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        switch selected {
        case .advanced: AdvancedSettingsView(session: session)
        case .general: GeneralSettingsView(startup: session.startup, dock: session.dock, language: session.language)
        case .core: KernelSettingsView(editor: session.kernelEditor, model: model)
        case .capture:
            NetworkCaptureView(model: model, editor: session.captureEditor) {
                session.navigation.show(.ports)
            }
        case .proxy: ProxySettingsView(editor: editor, networks: session.lanNetworks)
        case .appearance: AppearanceSettingsView(status: session.menuStatus, model: model)
        case .about: AboutSettingsView(session: session)
        }
    }
}
