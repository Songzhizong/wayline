import SwiftUI
import WaylineDomain
import WaylineApplication

typealias DiagnosticTarget = SettingsDiagnostic.Target

@MainActor @Observable
final class SettingsFeedback {
    let drafts: SettingsDrafts
    let navigation: SettingsNavigation
    let presentation: SettingsPresentation
    var includeDrafts = false
    var report: SettingsReport?
    var checking = false
    private(set) var saving = false
    struct SaveNotice: Identifiable {
        let id = UUID()
        let page: SettingsDrafts.Page
        let message: String
    }
    var notice: SaveNotice?
    private var store: SettingsStore { drafts.proxy.store }

    init(drafts: SettingsDrafts, navigation: SettingsNavigation) {
        self.drafts = drafts
        presentation = SettingsPresentation(drafts: drafts)
        self.navigation = navigation
    }

    func refreshEnvironment() {
        drafts.kernel.refresh()
        drafts.capture.system.refresh()
    }

    var scope: DiagnosticInput.Scope { includeDrafts && !presentation.changed.isEmpty ? .combined : .saved }

    var staleReason: String? {
        guard let report else { return nil }
        return presentation.staleReason(for: report, scope: scope)
    }

    func inspect(engine: String) async -> Bool {
        guard !checking else { return false }
        checking = true
        defer { checking = false }
        await store.refreshCredentials()
        refreshEnvironment()
        let input = drafts.diagnosticInput(scope)
        var ports: PortReport?
        if !input.unavailable, let plan = input.listeners {
            ports = await store.inspectPorts(plan)
        }
        guard !Task.isCancelled else { return false }
        report = SettingsReport(input: input, ports: ports, engine: engine)
        return true
    }

    func saveCurrent(_ page: SettingsDrafts.Page) {
        guard !saving, drafts.changed.contains(page) else { return }
        notice = nil
        if let field = drafts.failure(for: page)?.field {
            store.logEvent?(.settingsRejected)
            navigation.show(field, level: .error)
            return
        }
        if page == .proxy {
            guard let plan = drafts.proxy.savePlan else { return }
            saving = true
            Task {
                defer { saving = false }
                guard await PortSaveConfirmation.approve(plan, editor: drafts.proxy),
                      plan == drafts.proxy.savePlan, drafts.proxy.changed else { return }
                commit(page)
            }
        } else {
            commit(page)
        }
    }

    private func commit(_ page: SettingsDrafts.Page) {
        do {
            try drafts.save(page)
            if navigation.category.draftPage == page {
                notice = SaveNotice(page: page, message: String(localized: "已保存更改", table: "Settings"))
            }
        } catch {
            navigation.showFailure(error, title: String(localized: "无法保存\(page.localizedTitle)", table: "Settings"))
        }
    }

    func saveAll(exiting: Bool = false) async -> Bool {
        guard !saving else { return false }
        guard !drafts.changed.isEmpty else { return true }
        notice = nil
        let origin = navigation.category.draftPage
        saving = true
        defer { saving = false }
        refreshEnvironment()
        let plan: ListenerPorts
        do { plan = ListenerPorts(try drafts.validated().proxy) }
        catch {
            store.logEvent?(.settingsRejected)
            navigation.showFailure(error, title: exiting ? String(localized: "无法保存并退出", table: "Settings") : String(localized: "无法保存全部更改", table: "Settings"), exiting: exiting)
            return false
        }
        do {
            guard await PortSaveConfirmation.approve(plan, editor: drafts.proxy),
                  plan == drafts.proxy.savePlan else { return false }
            try drafts.saveAll()
            if !exiting, let origin, navigation.category.draftPage == origin {
                notice = SaveNotice(page: origin, message: String(localized: "已保存全部更改", table: "Settings"))
            }
            return true
        } catch {
            navigation.showFailure(error, title: exiting ? String(localized: "无法保存并退出", table: "Settings") : String(localized: "无法保存全部更改", table: "Settings"), exiting: exiting)
            return false
        }
    }
}

struct DiagnosticIcon: View {
    @Environment(\.wayline) private var theme
    let level: SettingsDiagnostic.Level

    var body: some View {
        switch level {
        case .error: Image(systemName: "xmark.circle.fill").foregroundStyle(theme.colors.error)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.colors.warning)
        case .info: Image(systemName: "info.circle").foregroundStyle(theme.colors.accent)
        case .passed: Image(systemName: "checkmark.circle").foregroundStyle(theme.colors.success)
        }
    }
}

struct InlineCheck: View {
    @Environment(SettingsFeedback.self) private var feedback
    @Environment(\.wayline) private var theme
    let rule: SettingsDiagnostic.Rule
    let page: SettingsDrafts.Page?
    let link: DiagnosticTarget?

    init(_ rule: SettingsDiagnostic.Rule, page: SettingsDrafts.Page? = nil, link: DiagnosticTarget? = nil) {
        self.rule = rule
        self.page = page
        self.link = link
    }

    var body: some View {
        if let row = feedback.presentation.rows(for: page).first(where: { $0.id == rule && $0.level != .passed }) {
            HStack(alignment: .top, spacing: 7) {
                DiagnosticIcon(level: row.level).accessibilityLabel(row.level.title)
                VStack(alignment: .leading, spacing: 5) {
                    Text(row.detail).fixedSize(horizontal: false, vertical: true)
                    if link != nil && feedback.presentation.resolvedTogether(rule) {
                        Text("相关草稿已调整，保存后可解决此问题。", tableName: "Settings").foregroundStyle(.secondary)
                    }
                    HStack {
                        if rule == .excludedBypass {
                            BypassCoverageButton(feedback: feedback)
                        }
                        if let link {
                            Button(String(localized: "查看\(link.localizedTitle)")) { feedback.navigation.show(row.field(for: link), level: row.level) }
                        }
                        if page == .capture && rule == .ipv6 {
                            Button("跟随内核设置") { feedback.drafts.capture.tun.draft.ipv6 = .inherit }
                        }
                        if rule == .interface {
                            Button(String(localized: "改为自动", table: "Settings")) { feedback.drafts.kernel.draft.interfaceName = "" }
                        }
                    }.buttonStyle(.waylineGhost).controlSize(.small)
                }
            }.font(theme.fonts.compactBody).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct DraftActions: View {
    @Environment(SettingsFeedback.self) private var feedback
    @Environment(\.wayline) private var theme
    let page: SettingsDrafts.Page
    let discard: () -> Void
    let save: () -> Void

    var body: some View {
        let count = feedback.presentation.changed.count
        let failure = feedback.presentation.failure(for: page)
        VStack(spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    status(failure, count: count).fixedSize()
                    Spacer(minLength: 0)
                    actions(count: count, blocked: failure != nil)
                }
                VStack(alignment: .leading, spacing: 10) {
                    status(failure, count: count)
                    actions(count: count, blocked: failure != nil)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }.padding(14).disabled(feedback.saving)
        }
    }

    @ViewBuilder private func status(_ failure: SettingsDrafts.Failure?, count: Int) -> some View {
        if feedback.saving {
            WaylineStatusBadge(.init(String(localized: "正在保存…", table: "Settings"), .progress), style: .inline)
        } else if let notice = feedback.notice, notice.page == page, !feedback.presentation.changed.contains(page) {
            WaylineStatusBadge(.init(notice.message, .success), style: .inline, marker: .symbol)
                .help(notice.message)
        } else if let failure {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                WaylineNotice(failure.message, kind: .error, inline: true)
                if let field = failure.field {
                    Button(String(localized: "定位问题", table: "Settings")) { feedback.navigation.show(field, level: .error) }
                        .buttonStyle(.waylineGhost).controlSize(.small).keyboardShortcut("s", modifiers: .command)
                        .fixedSize().help(String(localized: "定位到\(SettingItem[field].title)（⌘S）", table: "Settings"))
                }
            }
        } else {
            Text(count > 1 ? String(localized: "\(count) 个页面有未保存的更改", table: "Settings") : String(localized: "有未保存的更改", table: "Settings"))
                .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
        }
    }

    private func actions(count: Int, blocked: Bool) -> some View {
        HStack {
            Button(String(localized: "放弃更改", table: "Settings"), action: discard).disabled(!feedback.presentation.changed.contains(page))
                .buttonStyle(.waylineSecondary).controlSize(.regular)
            let current = Button(count > 1 ? String(localized: "保存当前页", table: "Settings") : String(localized: "保存更改", table: "Settings"), action: save)
                .keyboardShortcut(blocked ? nil : KeyboardShortcut("s", modifiers: .command))
                .disabled(!feedback.presentation.changed.contains(page) || blocked)
            if count > 1 {
                current.buttonStyle(.waylineSecondary).controlSize(.regular)
                Button(String(localized: "保存全部更改", table: "Settings")) { Task { _ = await feedback.saveAll() } }
                    .buttonStyle(.waylinePrimary).controlSize(.regular)
            } else {
                current.buttonStyle(.waylinePrimary).controlSize(.regular)
            }
        }.fixedSize()
    }
}
