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
            if mode == .system, model.local?.capture?.proxyNeedsAttention == true {
                WaylineTag(String(localized: "系统代理待核实", table: "Runtime"))
            } else if mode == .tun, model.local?.capture?.tunUncertain == true {
                WaylineTag(String(localized: "恢复待核实", table: "Settings"))
            } else if mode == .system, model.acquiringProxy {
                WaylineTag(String(localized: "正在接管", table: "Runtime"))
            } else if mode == .system, model.waitingForProxy {
                WaylineTag(String(localized: "等待恢复接管", table: "Runtime"))
            } else if model.waitingForNetwork(mode) {
                WaylineTag(String(localized: "等待网络连接", table: "Runtime"))
            } else if model.settings.isActive(mode) {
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
                    Text("网络接管").font(theme.fonts.contentTitle)
                    WaylineSettingsSection("接管方式", icon: SettingsIcon.network, spacing: theme.metrics.small, actions: {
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
                        } else if !model.power.capturing && model.power.localRuntime &&
                                    !model.power.supportsTUN && model.capture == .tun {
                            Button(String(localized: "使用系统代理", table: "Settings")) { model.capture = .system }
                                .buttonStyle(.waylineSecondary).controlSize(.regular)
                        }
                        Text(model.runtimeNotice).font(theme.fonts.label)
                        Text(model.captureHelp).font(theme.fonts.compactBody).foregroundStyle(.secondary)
                        WaylineSettingsRow(title: String(localized: "网络恢复或切换时自动重新接管", table: "Settings")) {
                            Toggle(String(localized: "网络恢复或切换时自动重新接管", table: "Settings"),
                                   isOn: Bindable(system).draft.reapplyOnChange).waylineSwitch()
                        }.setting(.reapply)
                        Text("断网时保留已开启的系统代理和 TUN 开关。网络恢复后自动重试，手动关闭可取消。", tableName: "Settings")
                            .font(theme.fonts.compactBody).foregroundStyle(.secondary)
                    }
                    BypassCard(editor: editor)
                    sectionHeader(.system)
                    SystemProxySettingsView(editor: system, installation: model.installation, openPorts: openPorts)
                    sectionHeader(.tun)
                    TUNSettingsView(editor: tun)
                }.padding(theme.metrics.large)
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
