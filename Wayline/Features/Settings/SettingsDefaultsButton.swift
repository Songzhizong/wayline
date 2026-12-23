import SwiftUI
import WaylineApplication
import WaylineDomain

/// The search destination, accessible name and confirmation all describe the same scope.
struct SettingsDefaultsButton: View {
    let field: SettingID
    let isDefault: Bool
    let detail: String
    var overwrite: String? = nil
    var expandedList = false
    let apply: () -> Void
    @ViewState private var confirming = false

    private var label: String {
        switch field {
        case .kernelDefaults: String(localized: "恢复全部默认设置", table: "Settings")
        case .listDefaults: String(localized: "恢复默认列表", table: "Settings")
        default: String(localized: "恢复默认设置", table: "Settings")
        }
    }

    private var title: String {
        field == .listDefaults ? String(localized: "恢复默认绕过列表", table: "Settings") : SettingItem[field].title
    }

    private var timing: String {
        if field == .appearanceDefaults { return String(localized: "确认后立即保存。", table: "Settings") }
        if expandedList { return String(localized: "点击「完成」后返回网络接管页，保存更改后生效。", table: "Settings") }
        return String(localized: "仅修改草稿，保存更改后生效。", table: "Settings")
    }

    var body: some View {
        Button(label) { confirming = true }.buttonStyle(.waylineSecondary).controlSize(.regular)
            .fixedSize()
            .disabled(isDefault)
            .accessibilityLabel(title)
            .help(isDefault ? String(localized: "当前已是默认设置。", table: "Settings") : title + "。" + timing)
            .setting(field)
            .alert(title + "？", isPresented: $confirming) {
                Button("取消", role: .cancel) {}
                Button("恢复默认", role: .destructive, action: apply)
                    .keyboardShortcut(nil)
            } message: {
                Text([detail, overwrite, timing].compactMap { $0 }.joined(separator: "\n\n"))
            }
    }
}
