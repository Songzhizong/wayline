import SwiftUI
import WaylineApplication
import WaylineDomain

struct NetworkCaptureView: View {
    @Environment(\.wayline) private var theme
    @Environment(SettingsFeedback.self) private var feedback
    @Bindable var model: OverviewModel
    let editor: CaptureEditor
    private var system: SystemProxyEditor { editor.system }
    private var tun: TUNEditor { editor.tun }
    let openPorts: () -> Void

    private func sectionHeader(_ mode: CaptureMode) -> some View {
        WaylineCardHeader(mode == .system ? String(localized: "系统代理") : String(localized: "TUN 模式")) {
            if model.settings.activeCapture == mode {
                WaylineTag(String(localized: "使用中"), kind: .highlighted)
            }
        } actions: {
            if mode == .system {
                SettingsDefaultsButton(
                    field: .systemDefaults, isDefault: system.draft == SystemProxySettings(),
                    detail: String(localized: "将恢复代理协议、网络服务和网络变化处理等参数。接管方式、共用绕过列表和 TUN 设置保持不变。", table: "Settings"),
                    overwrite: system.changed ? String(localized: "系统代理分组尚未保存的修改将被覆盖。", table: "Settings") : nil
                ) { system.load(SystemProxySettings()) }
            } else {
                SettingsDefaultsButton(
                    field: .tunDefaults, isDefault: tun.isDefault,
                    detail: String(localized: "将清空包含和排除网段，并恢复路由、网卡、DNS、IPv6 和其他高级参数。接管方式、共用绕过列表和系统代理设置保持不变。", table: "Settings"),
                    overwrite: tun.changed ? String(localized: "TUN 分组尚未保存的修改将被覆盖。", table: "Settings") : nil
                ) { tun.load(TUNSettings()) }
            }
        }.padding(.top, theme.metrics.medium)
    }

    var body: some View {
        VStack(spacing: 0) {
            WaylineScrollView {
                VStack(alignment: .leading, spacing: theme.metrics.cardGap) {
                    Text("网络接管").font(theme.fonts.pageTitle).padding(.bottom, 5)
                    WaylineSettingsSection("接管方式", symbol: "network", spacing: theme.metrics.small, actions: {
                        HStack(spacing: theme.metrics.cardGap) {
                            Toggle("系统代理", isOn: $model.systemProxyEnabled).waylineSwitch(.compact)
                                .disabled(!model.canToggle(.system))
                            Toggle("TUN 模式", isOn: $model.tunEnabled).waylineSwitch(.compact)
                                .disabled(!model.canToggle(.tun))
                                .help(model.captureHelp)
                                .setting(.capture)
                        }
                    }) {
                        if model.settings.issues.contains(where: { $0.id == .capture }) {
                            HStack {
                                Text("接管方式无效，请重新选择。", tableName: "Settings").foregroundStyle(theme.colors.error)
                                Button(String(localized: "使用系统代理", table: "Settings")) { model.capture = .system }
                                    .buttonStyle(.waylineSecondary).controlSize(.regular)
                            }
                        } else if !model.power.capturing && (model.installation?.mode == .local ||
                                  model.power.localRuntime && !model.power.supportsTUN && model.capture == .tun) {
                            Button(String(localized: "使用系统代理", table: "Settings")) { model.capture = .system }
                                .buttonStyle(.waylineSecondary).controlSize(.regular)
                        }
                        Text(model.runtimeNotice).font(theme.fonts.label)
                        if let issue = model.local?.message ?? model.local?.capture?.warning, issue != model.runtimeNotice {
                            Text(issue).font(theme.fonts.compactBody).foregroundStyle(theme.colors.error)
                        }
                        Text(model.captureHelp).font(theme.fonts.compactBody).foregroundStyle(.secondary)
                    }
                    BypassCard(editor: editor)
                    sectionHeader(.system)
                    SystemProxySettingsView(editor: system, openPorts: openPorts)
                    sectionHeader(.tun)
                    TUNSettingsView(editor: tun)
                }.padding(20)
            }
            if feedback.presentation.changed.contains(.capture) || feedback.presentation.changed.count > 1 {
                DraftActions(page: .capture, discard: editor.discard) {
                    feedback.saveCurrent(.capture)
                }
            }
        }
        .font(theme.fonts.body)
        .disabled(model.settings.loadError != nil)
    }
}
