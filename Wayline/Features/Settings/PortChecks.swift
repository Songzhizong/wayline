import SwiftUI
import WaylineApplication
import WaylineDomain

@MainActor
enum PortSaveConfirmation {
    static func confirmRemoval(saving: Bool) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "允许局域网设备免认证连接？", table: "Settings")
        alert.informativeText = String(localized: "保存后，能访问代理端口的设备无需用户名和密码即可连接。请仅在可信网络中共享。", table: "Settings")
            + (saving ? "" : String(localized: "\n\n本次只修改草稿，保存设置时才会删除原凭据。", table: "Settings"))
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: saving ? String(localized: "关闭认证并保存", table: "Settings") : String(localized: "关闭认证", table: "Settings")).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    static func approve(_ plan: ListenerPorts, editor: ProxyEditor) async -> Bool {
        let warnings = await editor.saveWarnings(for: plan)
        guard !Task.isCancelled else { return false }
        if editor.requiresRemovalConfirmation && !confirmRemoval(saving: true) { return false }
        guard !warnings.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "部分 TCP 端口当前不可用", table: "Settings")
        alert.informativeText = warnings.joined(separator: "\n") +
            String(localized: "\n\n仍可保存这些设置。所有已启用端口通过检测后才能启动代理。", table: "Settings")
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: String(localized: "仍然保存", table: "Settings"))
        return alert.runModal() == .alertSecondButtonReturn
    }
}

/// Views request checks on demand and read matching results from the shared store.
private struct PortChecks: ViewModifier {
    let plan: ListenerPorts?
    let store: SettingsStore
    let suggest: Bool
    let refresh: Int
    @Environment(\.scenePhase) private var phase
    @ViewState private var previous: ListenerPorts?
    @ViewState private var lastRefresh = 0

    private struct Request: Equatable {
        let plan: ListenerPorts?
        let refresh: Int
        let active: Bool
    }

    func body(content: Content) -> some View {
        content.task(id: Request(plan: plan, refresh: refresh, active: phase == .active)) {
            let delay = previous != nil && previous != plan && lastRefresh == refresh
            previous = plan
            lastRefresh = refresh
            guard phase == .active, let plan, !plan.enabled.isEmpty else { return }
            if delay { try? await Task.sleep(for: .milliseconds(500)) }
            guard !Task.isCancelled else { return }
            await store.inspectPorts(plan, suggest: suggest)
        }
    }
}

extension View {
    func checkPorts(_ plan: ListenerPorts?, store: SettingsStore,
                    suggest: Bool = false, refresh: Int = 0) -> some View {
        modifier(PortChecks(plan: plan, store: store, suggest: suggest, refresh: refresh))
    }
}

extension PortReport {
    var checkTimeDescription: String {
        let time = checkedAt.formatted(date: Calendar.current.isDateInToday(checkedAt) ? .omitted : .abbreviated,
                                       time: .standard)
        return String(localized: "上次检测 \(time)\nIPv4 TCP 端口状态仅反映检测时的情况，启动代理前会重新检测。端口可用不代表代理服务已启动。", table: "Settings")
    }
}
