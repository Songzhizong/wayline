import SwiftUI
import WaylineApplication
import WaylineDomain

private extension AppSettings.General.ProxyStartup {
    var title: String {
        switch self {
        case .stopped: String(localized: "保持停止", table: "Settings")
        case .automatic: String(localized: "自动运行代理", table: "Settings")
        case .localOnly: String(localized: "仅运行本地代理", table: "Settings")
        case .restorePrevious: String(localized: "恢复上次状态", table: "Settings")
        }
    }

    var explanation: String {
        switch self {
        case .stopped: String(localized: "启动后保持停止，直到你手动开启代理。", table: "Settings")
        case .automatic: String(localized: "在已授权且上次正常退出时启动预选的系统代理。TUN 需要手动开启。", table: "Settings")
        case .localOnly: String(localized: "只启动已启用的本地端口，不开启系统代理或 TUN。", table: "Settings")
        case .restorePrevious: String(localized: "恢复上次正常退出时的本地代理、系统代理和 TUN 开关状态。异常退出后暂停恢复一次。", table: "Settings")
        }
    }
}

private extension AppSettings.General.DockIcon {
    var title: String {
        switch self {
        case .always: String(localized: "始终显示", table: "Settings")
        case .whenWindowOpen: String(localized: "仅在管理窗口打开时显示", table: "Settings")
        case .never: String(localized: "始终隐藏", table: "Settings")
        }
    }

    var explanation: String {
        switch self {
        case .always: String(localized: "Wayline 运行时始终显示 Dock 图标。关闭管理窗口后仍在后台运行。", table: "Settings")
        case .whenWindowOpen: String(localized: "关闭管理窗口后隐藏 Dock 图标，Wayline 仍在后台运行。可从菜单栏重新打开。", table: "Settings")
        case .never: String(localized: "请从菜单栏打开管理面板。Wayline 不显示在 Dock 和 ⌘Tab 切换器中，也不显示标准应用菜单。", table: "Settings")
        }
    }
}

struct GeneralSettingsView: View {
    @Environment(\.wayline) private var theme
    @Environment(\.scenePhase) private var phase
    let openGuide: () -> Void
    let startup: StartupPreferences
    let dock: DockPreferences
    let language: LanguagePreferences

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.cardGap) {
                Text("通用").font(theme.fonts.contentTitle)
                WaylineSettingsSection(String(localized: "启动行为", table: "Settings"), icon: SettingsIcon.startup) {
                    row(String(localized: "登录时自动启动", table: "Settings"), String(localized: "登录 macOS 后自动打开 Wayline。", table: "Settings"), Binding(
                        get: { startup.loginStatus.registered },
                        set: { startup.setLogin($0) }
                    )).setting(.login)
                    if let message = loginNotice {
                        HStack {
                            Text(message).foregroundStyle(theme.colors.warning)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button(String(localized: "打开登录项", table: "Settings")) { startup.openLoginItems() }
                                .buttonStyle(.waylineSecondary).controlSize(.regular)
                        }.font(theme.fonts.compactBody)
                    }
                    Divider()
                    row(String(localized: "静默启动", table: "Settings"), String(localized: "启动时不显示主窗口，可从菜单栏打开管理面板。", table: "Settings"), binding(\.silentLaunch)).setting(.silent)
                    Divider()
                    languageRow
                }
                dockCard
                WaylineSettingsSection(String(localized: "代理运行", table: "Settings"), icon: SettingsIcon.network) {
                    let policy = startup.store.settings.general.proxyStartup
                    WaylineSettingsRow(title: String(localized: "启动时的代理状态", table: "Settings"), detail: policy.explanation, width: .wide) {
                        WaylinePicker(title: String(localized: "启动时的代理状态", table: "Settings"), selection: binding(\.proxyStartup),
                                          choices: AppSettings.General.ProxyStartup.allCases.map { ($0, $0.title) }, style: .compact)
                            .accessibilityHint(policy.explanation)
                    }.setting(.startup)
                    InlineCheck(.startup, link: .ports)
                    if policy == .automatic && startup.store.settings.captureMode == CaptureMode.system.rawValue {
                        InlineCheck(.listeners, link: .ports)
                    }
                    Divider()
                    row(String(localized: "退出前确认", table: "Settings"),
                        String(localized: "代理服务或独立 DNS 保护运行时，退出 Wayline 前询问。", table: "Settings"),
                        binding(\.confirmQuit)).setting(.confirmQuit)
                }
                WaylineSettingsSection(String(localized: "使用引导", table: "Settings"), icon: WaylineSectionIcon("book", .blue)) {
                    WaylineSettingsRow(title: String(localized: "setup.welcome.title", defaultValue: "Welcome to Wayline", table: "Settings"),
                                       detail: String(localized: "了解如何添加配置和选择网络接入方式。", table: "Settings")) {
                        Button(String(localized: "重新打开引导", table: "Settings"), action: openGuide)
                            .buttonStyle(.waylineSecondary)
                    }
                }
                Text("更改自动保存。静默启动和代理启动策略在下次启动时生效。\(SimulationNotice.network)", tableName: "Settings")
                    .font(theme.fonts.compactBody).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(startup.store.loadError != nil)
            .padding(theme.metrics.large)
        }
        .task(id: phase == .active) {
            if phase == .active {
                language.refresh()
                await startup.refreshInBackground()
            }
        }
    }

    private var languageRow: some View {
        let title = String(localized: "界面语言", table: "Settings")
        let hint = String(localized: "退出并重新打开 Wayline 后生效。", table: "Settings")
        return WaylineSettingsRow(title: title, detail: hint, width: .wide) {
            WaylinePicker(title: title, selection: Binding(get: { language.selection }, set: { language.choose($0) }),
                          choices: [(.system, String(localized: "跟随系统")), (.simplifiedChinese, "简体中文"), (.english, "English")],
                          style: .compact)
                .accessibilityHint(hint)
        }.setting(.language)
    }

    private var dockCard: some View {
        WaylineSettingsSection(String(localized: "窗口与 Dock", table: "Settings"), icon: SettingsIcon.window) {
            WaylineSettingsRow(title: String(localized: "Dock 图标", table: "Settings"), detail: dock.mode.explanation, width: .wide) {
                WaylinePicker(title: String(localized: "Dock 图标", table: "Settings"), selection: Binding(get: { dock.mode }, set: { dock.choose($0) }),
                                  choices: DockPreferences.Mode.allCases.map { ($0, $0.title) }, style: .compact)
                    .accessibilityHint(dock.mode.explanation)
            }.setting(.dock)
            if let warning = dock.warning {
                HStack {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(theme.colors.warning)
                    Button("重试") { dock.retry() }.buttonStyle(.waylineSecondary).controlSize(.small)
                }.font(theme.fonts.compactBody)
            }
        }
    }

    private var loginNotice: String? {
        if let error = startup.loginError { return error }
        switch startup.loginStatus {
        case .requiresApproval: return String(localized: "登录项尚未获准，请在系统设置中允许 Wayline 登录时启动。", table: "Settings")
        case .unavailable where startup.missingExpectedLoginItem: return String(localized: "无法确认之前启用的登录项，请检查系统设置或重新注册。", table: "Settings")
        default: return nil
        }
    }

    private func binding<Value>(_ key: WritableKeyPath<AppSettings.General, Value>) -> Binding<Value> {
        Binding(get: { startup.store.settings.general[keyPath: key] },
                set: { value in startup.store.update { $0.general[keyPath: key] = value } })
    }

    private func row(_ title: String, _ help: String, _ value: Binding<Bool>) -> some View {
        WaylineSettingsRow(title: title, detail: help) {
            Toggle(title, isOn: value).waylineSwitch().accessibilityHint(help)
        }
    }
}
