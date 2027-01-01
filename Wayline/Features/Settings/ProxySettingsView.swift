import SwiftUI
import WaylineDomain
import WaylineApplication

struct ProxySettingsView: View {
    @Environment(\.settingLocation) private var location
    @Environment(\.wayline) private var theme
    @Environment(SettingsFeedback.self) private var feedback
    @Environment(\.scenePhase) private var phase
    @Bindable var editor: ProxyEditor
    let networks: LANNetworks
    @ViewState private var revealAfterLoad = false
    @ViewState private var refresh = 0
    @ViewState private var independent = false
    private enum LoginAction: Identifiable {
        case edit, replace
        var id: Self { self }
    }
    @ViewState private var loginAction: LoginAction?

    private var defaultsDetail: String {
        var detail = String(localized: "将恢复默认端口和关闭接管后的服务保留偏好，并关闭局域网访问。", table: "Settings")
        if editor.store.settings.proxy.credentialID != nil {
            detail += String(localized: "保存后将关闭局域网认证并移除原认证凭据。", table: "Settings")
        } else if editor.hasLogin {
            detail += String(localized: "尚未保存的局域网认证将被清除。", table: "Settings")
        }
        return detail
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { reader in
                WaylineScrollView {
                    VStack(spacing: theme.metrics.cardGap) {
                        HStack {
                            Text("本地代理").font(theme.fonts.contentTitle)
                            Spacer()
                            SettingsDefaultsButton(
                                field: .proxyDefaults, isDefault: editor.isDefault, detail: defaultsDetail,
                                overwrite: editor.changed ? String(localized: "本页尚未保存的修改将被覆盖。", table: "Settings") : nil
                            ) { editor.load(ProxySettings()) }
                        }
                        WaylineSettingsSection("本地端口", icon: SettingsIcon.ports, actions: {
                            Button(String(localized: "检测端口", table: "Settings"), systemImage: "arrow.clockwise") { refresh += 1 }
                                .buttonStyle(.waylineSecondary).controlSize(.regular)
                                .disabled(editor.listeners?.enabled.isEmpty != false)
                                .help(String(localized: "检查已启用的 IPv4 TCP 端口，不会启动代理服务。", table: "Settings"))
                                .setting(.ports)
                        }) {
                            port(.mixed, $editor.mixed, saved: editor.store.settings.proxy.mixedPort.port, subtitle: String(localized: "同时支持 HTTP 和 SOCKS5", table: "Settings")).setting(.mixed)
                            Divider()
                            DisclosureGroup(String(localized: "独立端口设置", table: "Settings"), isExpanded: $independent) {
                                VStack(spacing: 0) {
                                    port(.http, $editor.http, saved: editor.store.settings.proxy.httpPort.port).setting(.http)
                                    port(.socks, $editor.socks, saved: editor.store.settings.proxy.socksPort.port).setting(.socks)
                                }.padding(.horizontal, 6).padding(.bottom, 5)
                            }.disclosureGroupStyle(WaylineDisclosureStyle()).padding(.vertical, theme.metrics.medium)
                            Divider()
                            WaylineSettingsRow(title: String(localized: "关闭接管后保留本地代理服务", table: "Settings"),
                                               detail: String(localized: "启用局域网共享时，关闭系统代理或 TUN 仍会保留代理服务。", table: "Settings")) {
                                Toggle(String(localized: "关闭接管后保留本地代理服务", table: "Settings"), isOn: $editor.keepLocal).waylineSwitch()
                            }.setting(.keepLocal)
                            InlineCheck(.listeners, page: .proxy, link: .system)
                        }
                        addresses
                        access.id("lanAccess")
                    }.padding(theme.metrics.large)
                }
                .onChange(of: editor.allowLan) { _, enabled in
                    revealAfterLoad = enabled && networks.selected == nil
                    if enabled {
                        Task { await editor.store.refreshCredentials() }
                        reader.scrollTo("lanAccess", anchor: .top)
                    }
                }
                .onChange(of: networks.status) { _, status in
                    // The first address snapshot replaces a much shorter loading row.
                    guard revealAfterLoad, status != .loading else { return }
                    revealAfterLoad = false
                    reader.scrollTo("lanAccess", anchor: .top)
                }
            }
            if feedback.presentation.changed.contains(.proxy) || feedback.presentation.changed.count > 1 {
                DraftActions(page: .proxy, discard: { editor.load(editor.store.settings.proxy) }) {
                    feedback.saveCurrent(.proxy)
                }
            }
        }
        .font(theme.fonts.body)
        .checkPorts(editor.listeners, store: editor.store, suggest: true, refresh: refresh)
        .task(id: phase) {
            if phase == .active && loginAction == nil { await editor.store.refreshCredentials() }
        }
        .onAppear { if editor.http.enabled || editor.socks.enabled { independent = true } }
        .onChange(of: location, initial: true) { _, target in
            if let target, [.ports, .http, .socks].contains(target.field) { independent = true }
        }
        .sheet(item: $loginAction) { action in
            LoginSheet(editor: editor, replacing: action == .replace)
        }

    }

    private var currentReport: PortReport? {
        editor.store.latestPorts(for: editor.listeners)
    }

    @ViewBuilder private func availability(_ status: PortAvailability?) -> some View {
        if let status {
            Label(status.title, systemImage: status == .available ? "checkmark.circle" :
                    status == .unknown ? "questionmark.circle" : "exclamationmark.triangle")
                .font(theme.fonts.settingStatus)
                .foregroundStyle(status == .available ? theme.colors.success : status == .denied ? theme.colors.error :
                                    status == .unknown ? theme.colors.muted : theme.colors.warning)
                .help(currentReport?.checkTimeDescription ?? "")
        } else {
            WaylineLoadingState(String(localized: "检测端口中"), style: .inline)
        }
    }

    private func port(_ kind: ListenerPorts.Kind, _ binding: Binding<PortDraft>, saved: Int, subtitle: String? = nil) -> some View {
        let title = kind.localizedTitle
        let status = currentReport?.results[kind]
        return VStack(alignment: .leading, spacing: 6) {
            WaylineSettingsRow(title: title, detail: subtitle) {
                if binding.wrappedValue.enabled, editor.listeners != nil { availability(status) }
                WaylineNumberField(title: title, text: binding.text, bounds: 1...65535, prompt: String(localized: "端口"),
                                   issue: status == .occupied || status == .denied ? status?.title : nil)
                    .onSubmit { feedback.saveCurrent(.proxy) }
                    .disabled(!binding.wrappedValue.enabled && (1...65535).contains(saved))
                Toggle(title, isOn: Binding(get: { binding.wrappedValue.enabled }, set: { enabled in
                    if !enabled, (try? binding.wrappedValue.value()) == nil {
                        binding.wrappedValue.text = String(saved)
                    }
                    binding.wrappedValue.enabled = enabled
                })).waylineSwitch()
            }
            if let status, status != .available {
                HStack {
                    Text(status == .occupied ? String(localized: "TCP 端口 \(binding.wrappedValue.text) 已被占用。", table: "Settings") :
                         status == .denied ? String(localized: "无法绑定此端口，请检查系统权限。", table: "Settings") : String(localized: "无法确认端口状态，请重新检测。", table: "Settings"))
                        .foregroundStyle(theme.colors.muted)
                    Spacer()
                    if let number = currentReport?.suggestions[kind] {
                        Button(String(localized: "使用建议端口 \(String(number))", table: "Settings")) {
                            binding.wrappedValue.text = String(number)
                            refresh += 1
                        }.buttonStyle(.waylineGhost).controlSize(.small)
                    }
                }.font(theme.fonts.compactBody)
            }
        }
    }

    private var addresses: some View {
        let proxy = try? editor.candidate()
        return WaylineSettingsSection(String(localized: "本机代理地址", table: "Settings"), icon: SettingsIcon.address, actions: {
            WaylineCopyButton(title: String(localized: "复制终端代理命令")) { proxy?.terminalCommand }
                .disabled(proxy?.terminalCommand == nil).buttonStyle(.waylineSecondary).controlSize(.regular)
                .help(String(localized: "根据当前配置生成终端代理命令。请核对实际生效端口。", table: "Settings"))
                .setting(.terminal)
            WaylineCopyButton(title: String(localized: "复制取消终端代理命令"), symbol: "terminal.fill") {
                ProxySettings.unsetTerminalCommand
            }.buttonStyle(.waylineIcon).controlSize(.regular)
                .help(String(localized: "复制取消终端代理命令") + "\n" + String(localized: "在当前终端清除小写代理变量，不会恢复之前的值。"))
        }) {
            address("HTTP", proxy?.httpAddress).setting(.webAddress)
            Divider()
            address("SOCKS5", proxy?.socksAddress).setting(.socksAddress)
            if currentReport?.issues.isEmpty == false {
                Label(String(localized: "部分端口未通过检测。复制前请确认地址，避免连接到其他服务。", table: "Settings"), systemImage: "exclamationmark.triangle")
                    .font(theme.fonts.caption).foregroundStyle(theme.colors.warning)
            }
            Text(SimulationNotice.address + (editor.hasLogin ? String(localized: "复制的地址和命令不包含认证信息。", table: "Settings") : ""))
                .font(theme.fonts.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func address(_ name: String, _ value: String?) -> some View {
        WaylineSettingsRow(title: name) {
            Text(value ?? (editor.problem == nil ? String(localized: "未开启") : String(localized: "待校验", table: "Settings"))).monospaced().textSelection(.enabled)
            WaylineCopyButton(title: String(localized: "复制\(name)代理地址", table: "Settings")) { value }
                .buttonStyle(.waylineIcon).controlSize(.small).disabled(value == nil)
        }
    }

    @ViewBuilder private var sharingStatus: some View {
        switch editor.store.lanState {
        case .off:
            Text("局域网共享已关闭", tableName: "Settings").foregroundStyle(.secondary)
        case .waiting:
            Text("局域网共享等待启动", tableName: "Settings").foregroundStyle(.secondary)
        case .paused:
            Label(String(localized: "共享已暂停，请修复局域网认证。", table: "Settings"),
                  systemImage: "exclamationmark.triangle").foregroundStyle(theme.colors.warning)
        case .authenticated:
            Label(String(localized: "共享中 · 已启用认证", table: "Settings"), systemImage: "lock.fill")
        case .open:
            Label(String(localized: "共享中 · 未启用认证", table: "Settings"),
                  systemImage: "lock.open").foregroundStyle(.secondary)
        }
    }

    private var access: some View {
        WaylineSettingsSection("局域网访问", icon: SettingsIcon.localNetwork) {
            Text("本机通过回环地址连接时无需认证。开启局域网认证后，其他设备仅可使用 TCP。", tableName: "Settings").foregroundStyle(.secondary).font(theme.fonts.compactBody)
                .padding(.top, theme.metrics.small)
            WaylineSettingsRow(title: String(localized: "允许局域网连接", table: "Settings"), detail: String(localized: "为同一网络中的其他设备配置代理访问权限", table: "Settings")) {
                Toggle(String(localized: "允许局域网连接", table: "Settings"), isOn: $editor.allowLan).waylineSwitch()
            }.setting(.lan)
            sharingStatus.font(theme.fonts.compactBody).padding(.bottom, theme.metrics.small)
            if editor.allowLan {
                if !editor.hasLogin {
                    Text("未开启认证时，所有能访问代理端口的设备都可以使用代理。", tableName: "Settings")
                        .font(theme.fonts.compactBody).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, theme.metrics.medium)
                }
                Divider()
                LANAddressView(networks: networks, editor: editor, report: currentReport).padding(.vertical, theme.metrics.medium).setting(.lanAddress)
                Divider()
                Button { loginAction = .edit } label: {
                    WaylineSettingsRow(title: String(localized: "局域网认证", table: "Settings")) {
                        if !editor.loginChanged, case .failed(let failure) = editor.store.credentialStatus {
                            DiagnosticIcon(level: failure == .unavailable ? .warning : .error)
                        }
                        Text(editor.loginTitle).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).setting(.auth)
                if let problem = editor.store.credentialStatus.problem {
                    VStack(alignment: .leading, spacing: 6) {
                        if editor.loginChanged {
                            Text("当前更改尚未保存，启动检查仍使用已保存的认证。", tableName: "Settings")
                        } else if editor.store.credentialStatus == .unchecked {
                            Text("正在验证局域网认证凭据…", tableName: "Settings")
                        } else {
                            Text(problem)
                            Text("修复后重试验证即可恢复共享。本机代理仍可使用。", tableName: "Settings")
                            HStack {
                                Button(String(localized: "重试验证", table: "Settings")) { editor.store.retryCredentials() }
                                    .buttonStyle(.waylineSecondary).controlSize(.regular)
                                Button(String(localized: "重新设置…", table: "Settings")) { loginAction = .replace }
                                    .buttonStyle(.waylineSecondary).controlSize(.regular)
                            }
                        }
                    }.font(theme.fonts.compactBody).fixedSize(horizontal: false, vertical: true)
                } else if editor.hasLogin {
                    Text(editor.loginChanged ? String(localized: "保存后，其他设备连接时需填写用户名和密码。", table: "Settings") :
                         String(localized: "其他设备连接时需填写代理用户名和密码。复制的地址不含认证信息。", table: "Settings"))
                        .font(theme.fonts.compactBody).foregroundStyle(.secondary)
                }
            }
            if editor.store.needsCredentialCleanup {
                HStack {
                    Label(String(localized: "本机仍有未使用的代理凭据。", table: "Settings"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(theme.colors.warning)
                    Button(String(localized: "重试清理", table: "Settings")) { editor.store.retryCredentialCleanup() }
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                }.font(theme.fonts.compactBody)
            }
        }
    }
}

private struct LoginSheet: View {
    let editor: ProxyEditor
    let replacing: Bool
    @Environment(\.dismiss) private var dismiss
    @ViewState private var original: ProxyLogin?
    @ViewState private var username = ""
    @ViewState private var password = ""
    @ViewState private var error: String?
    @ViewState private var enabled = false

    @ViewState private var failed = false
    @Environment(\.wayline) private var theme

    var body: some View {
        FrostDialog(size: .standard, title: String(localized: "局域网认证", table: "Settings"), subtitle: "", symbol: "key",
                    icon: AnyView(RoutingGlyph.credentials.image),
                    error: enabled && ProxyLogin.exceedsLimit(username: username, password: password)
                        ? ProxyError.loginTooLong.localizedDescription : error, cancel: { dismiss() }, primary: failed ? nil : String(localized: "完成"), submit: finish) {
            if failed {
                WaylineNotice(editor.store.credentialStatus.problem ?? String(localized: "无法读取代理凭据。", table: "Settings"))
                Text("原认证设置仍保留。重新设置或关闭认证后，需要保存本地代理设置。", tableName: "Settings")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("重试读取", action: read).buttonStyle(.waylineSecondary).controlSize(.regular)
                    Button(String(localized: "重新设置", table: "Settings")) { failed = false; enabled = true }
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                    Button(String(localized: "关闭认证…", table: "Settings"), role: .destructive) { complete(nil) }
                        .buttonStyle(.waylineDanger).keyboardShortcut(nil).controlSize(.regular)
                }
            } else {
                DialogSection {
                    WaylineSettingsRow(title: String(localized: "启用用户名和密码认证", table: "Settings")) {
                        Toggle(String(localized: "启用用户名和密码认证", table: "Settings"), isOn: $enabled).waylineSwitch()
                    }
                    Label(String(localized: "开启认证后，部分 App 可能无法使用代理。其他设备只能通过 TCP 连接。", table: "Settings"),
                          systemImage: "exclamationmark.triangle")
                        .font(theme.fonts.compactBody)
                        .foregroundStyle(theme.colors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    if enabled {
                        if replacing {
                            Text("保存后将替换原凭据。取消或放弃更改会保留原认证。", tableName: "Settings")
                                .foregroundStyle(.secondary)
                        }
                        WaylineFormField(title: String(localized: "用户名")) {
                            WaylineTextField(title: String(localized: "用户名"), text: $username)
                        }
                        WaylineFormField(title: String(localized: "密码")) {
                            WaylineTextField(title: String(localized: "密码"), text: $password, kind: .secure(revealable: true))
                        }
                        Text("保存本地代理设置后，用户名和密码将以明文保存在本机。请勿分享数据目录。", tableName: "Settings")
                            .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    }
                }
            }
        }
        .onAppear(perform: read)
    }

    private func finish() {
        guard !failed else { return }
        do { complete(enabled ? try ProxyLogin(username: username, password: password) : nil) }
        catch { self.error = error.localizedDescription }
    }

    private func read() {
        enabled = editor.hasLogin
        guard enabled, !replacing else { return }
        do {
            let login = try editor.newLogin ?? editor.store.login()
            original = login
            username = login?.username ?? ""
            password = login?.password ?? ""
            failed = false
        } catch { failed = true }
    }

    private func complete(_ login: ProxyLogin?) {
        if login != original || (login == nil && editor.hasLogin) {
            let confirm = login == nil && editor.allowLan && editor.store.settings.proxy.credentialID != nil
            guard !confirm || PortSaveConfirmation.confirmRemoval(saving: false) else { return }
            editor.editLogin(login, confirmed: confirm)
        }
        dismiss()
    }
}
