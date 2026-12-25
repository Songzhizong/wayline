import SwiftUI
import WaylineDomain
import WaylineApplication
import WaylineSystemProxy

struct FirstRunView: View {
    @Environment(\.wayline) private var theme
    let session: AppSession
    let installation: AppInstallation
    @ViewState private var checking = true
    @ViewState private var working = false
    @ViewState private var edit: SetupPort?
    @ViewState private var port = ""
    @ViewState private var available: Bool?
    @ViewState private var error: String?
    private var store: SettingsStore { session.overview.settings }
    private var capture: SystemCapture? { session.overview.local?.capture }
    private var connected: Bool { capture?.connected == true }
    private var pending: Bool { capture?.needsApproval == true && installation.servicePrepared }
    private var running: Bool { installation.busy || capture?.managing == true }
    private var locked: Bool { checking || working || running }
    private var failure: String? { installation.message ?? (pending || connected ? nil : capture?.warning) }
    private var autoFinish: Bool { connected && !locked && edit == nil && error == nil }

    private var title: String {
        if capture?.management == .reinstall { return String(localized: "正在重新安装服务", table: "Settings") }
        if installation.authorizing { return String(localized: "正在安装或启动系统服务", table: "Settings") }
        if running { return String(localized: "正在检查服务连接", table: "Settings") }
        if connected { return String(localized: "系统服务已就绪", table: "Settings") }
        if failure != nil { return String(localized: "系统服务设置未完成", table: "Settings") }
        if pending { return String(localized: "后台活动受限", table: "Settings") }
        return String(localized: "setup.welcome.title", defaultValue: "Welcome to Wayline", table: "Settings")
    }

    private var subtitle: String {
        if installation.reauthorizing, failure == nil, edit == nil, !pending {
            return String(localized: "需要重新验证系统服务。验证成功后，Wayline 将按你设置的代理启动策略运行。", table: "Settings")
        }
        if running { return String(localized: "完成验证后将自动继续。此时不会接管网络。", table: "Settings") }
        if connected { return String(localized: "服务已连接。你可以从菜单栏开启系统代理或 TUN。", table: "Settings") }
        if capture?.canReinstall == true { return String(localized: "重新安装需要管理员授权。完成后会自动检查连接。", table: "Settings") }
        if capture?.lastFailure == .incompatibleProtocol { return String(localized: "你可以先使用本地代理。", table: "Settings") }
        if failure != nil { return String(localized: "系统代理尚未启用。你可以重试，或先使用本地代理。", table: "Settings") }
        if pending { return String(localized: "请在“登录项与扩展”允许 WaylineHelper 在后台运行。\n批准后会自动检查服务连接。", table: "Settings") }
        if edit != nil { return String(localized: "默认端口已被占用，请确认替代端口。", table: "Settings") }
        return String(localized: "setup.welcome.description", defaultValue: "The service runs the proxy core, manages System Proxy and TUN,\nand helps restore your network if Wayline quits unexpectedly.", table: "Settings")
    }

    private var shouldActivate: Bool {
        installation.servicePrepared && capture?.canActivate == true
    }

    private var primary: String {
        if running { return String(localized: "正在处理…") }
        if connected { return String(localized: "完成") }
        if pending { return String(localized: "前往系统设置", table: "Settings") }
        if capture?.canReinstall == true { return String(localized: "重新安装") }
        if shouldActivate { return String(localized: "启动服务", table: "Settings") }
        if !installation.servicePrepared && capture?.lastFailure == nil { return String(localized: "安装并授权", table: "Settings") }
        if failure != nil { return String(localized: "重新尝试") }
        return installation.servicePrepared ? String(localized: "检查连接") : String(localized: "安装并授权", table: "Settings")
    }

    var body: some View {
        DialogLayout(size: .standard) {
            VStack(spacing: theme.metrics.cardGap) {
                WaylineBrandLogo(size: 64)
                Text(title).font(theme.fonts.sheetTitle).accessibilityAddTraits(.isHeader)
                Text(subtitle).foregroundStyle(theme.colors.muted)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity)
        } content: {
            status
            if let edit, !running { portRow(edit) }
        } footer: {
            DialogFooter(error: error) {
                HStack(spacing: theme.metrics.medium) {
                    if !running && !connected {
                        Button { submit(skip: true) } label: { Text("稍后设置", tableName: "Settings").frame(minWidth: 110) }
                            .buttonStyle(.waylineSecondary).controlSize(.large).keyboardShortcut(.cancelAction)
                            .disabled(locked)
                    }
                    if capture?.lastFailure != .incompatibleProtocol {
                        Button { submit(skip: false) } label: { Text(primary).frame(minWidth: 110) }
                            .buttonStyle(.waylinePrimary).controlSize(.large).keyboardShortcut(.defaultAction)
                            .disabled(locked || (edit != nil && available != true))
                    }
                }
            }
        }
        .interactiveDismissDisabled()
        .task { await inspect() }
        .task(id: port) { await checkInput() }
        .task(id: pending) { if pending { installation.awaitApprovalIfNeeded(session) } }
        .task(id: autoFinish) {
            guard autoFinish else { return }
            do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
            if autoFinish && installation.presenting { finish(.system) }
        }
    }

    @ViewBuilder private var status: some View {
        if running || checking || working {
            WaylineLoadingState(running ? String(localized: "请稍候，无需重复操作", table: "Settings") : String(localized: "正在检查本地端口…", table: "Settings"), style: .local)
                .setupRow(theme.colors.accent)
        } else if connected {
            WaylineStatusBadge(.init(String(localized: "服务连接正常", table: "Settings"), .success), style: .inline, marker: .symbol)
                .setupRow(theme.colors.success)
        } else if let failure {
            WaylineNotice(failure, kind: .error)
        } else if pending {
            HStack {
                Label(String(localized: "允许后将自动检查连接", table: "Settings"), systemImage: "clock")
                Spacer()
                Button("重新检查") { Task { await capture?.manage(.check) } }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            }.setupRow(theme.colors.warning)
        } else if edit == nil {
            Label(installation.servicePrepared ? String(localized: "服务已安装，请检查连接", table: "Settings") : String(localized: "安装服务需要管理员确认，完成后自动核验连接", table: "Settings"), systemImage: "checkmark.shield.fill")
                .setupRow(theme.colors.accent)
        }
    }

    private func portRow(_ edit: SetupPort) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.colors.warning)
            Text("\(String(edit.original.mixedPort.port)) 已占用，改用", tableName: "Settings")
            WaylineNumberField(title: String(localized: "混合代理端口"), text: $port, bounds: 1...65535,
                               fallback: edit.suggestion, prompt: String(localized: "端口"), invalid: available == false)
            Spacer()
            if let available {
                Label(available ? String(localized: "可用") : String(localized: "不可用"), systemImage: available ? "checkmark.circle.fill" : "xmark.circle")
                    .foregroundStyle(available ? theme.colors.success : theme.colors.error)
            } else { WaylineLoadingState(String(localized: "检测端口中"), style: .inline) }
        }.setupRow(theme.colors.ink).disabled(working)
    }

    private func inspect() async {
        defer { checking = false }
        let settings = store.settings.proxy
        if let report = await store.inspectPorts(ListenerPorts(settings), suggest: true),
           let choice = SetupPort(report, current: settings) {
            edit = choice
            port = String(choice.suggestion)
        }
    }

    private func checkInput() async {
        guard let edit else { return }
        available = nil
        error = nil
        guard let next = edit.candidate(port, current: store.settings.proxy) else { available = false; return }
        do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
        let report = await store.inspectPorts(ListenerPorts(next))
        if !Task.isCancelled { available = report?.results[.mixed] == .available }
    }

    private func submit(skip: Bool) {
        guard !locked else { return }
        let action: SystemCapture.Action = capture?.canReinstall == true ? .reinstall : shouldActivate ? .activate : .register
        working = true
        error = nil
        Task {
            defer { working = false }
            if let edit, !skip || available == true {
                guard let next = edit.candidate(port, current: store.settings.proxy),
                      await store.inspectPorts(ListenerPorts(next))?.results[.mixed] == .available,
                      edit.original == store.settings.proxy, !session.proxyEditor.changed,
                      next == edit.original || store.saveProxy(next, newLogin: nil) else {
                    error = String(localized: "端口已变化或无法保存，请选择可用端口后重试。", table: "Settings")
                    return
                }
                session.proxyEditor.load(next)
                self.edit = nil
            }
            if skip { finish(.local) }
            else if connected { finish(.system) }
            else if pending { installation.openApproval(session) }
            else { await installation.manageService(action, in: session) }
        }
    }

    private func finish(_ mode: SetupMode) {
        do {
            try installation.finishSetup(mode, in: session)
        } catch { self.error = String(localized: "无法保存设置，请检查应用数据目录权限。", table: "Settings") }
    }
}

private extension View {
    func setupRow(_ color: Color) -> some View {
        self.foregroundStyle(color).padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44).padding(.vertical, 3)
            .background(color.opacity(0.085), in: RoundedRectangle(cornerRadius: 12))
    }
}


struct NetworkAlertsToggle: View {
    let installation: AppInstallation
    var body: some View {
        Toggle(String(localized: "代理出现故障时通知我", table: "Settings"), isOn: Binding(get: { installation.notifications },
            set: { enabled in Task { await installation.setNotifications(enabled) } })).waylineSwitch()
            .disabled(installation.preview)
    }
}

struct RemovalDialog: View {
    @Environment(\.dismiss) private var dismiss
    let session: AppSession
    let installation: AppInstallation
    @ViewState private var erase = false
    @ViewState private var confirmErase = false
    @ViewState private var reviewBackground = false

    var body: some View {
        FrostDialog(size: .standard, title: String(localized: "卸载 Wayline？", table: "Settings"),
                    subtitle: String(localized: "将恢复系统代理、注销后台服务并移除登录项。移除系统服务需要管理员确认。", table: "Settings"),
                    symbol: "trash", error: installation.message, busy: installation.busy,
                    destructive: true, cancel: { dismiss() }, primary: String(localized: "卸载", table: "Settings"), submit: {
            if erase { confirmErase = true } else { remove() }
        }) {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(String(localized: "卸载后打开“登录项与扩展”", table: "Settings"), isOn: $reviewBackground).waylineCheckbox()
                Text("macOS 可能保留后台活动记录。卸载只移除 Wayline 的任务和文件。", tableName: "Settings")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Toggle(String(localized: "同时删除这台 Mac 上的 Wayline 个人数据", table: "Settings"), isOn: $erase).waylineCheckbox()
            Text(erase ? String(localized: "将永久删除订阅、个人代理、认证、规则、设置、应用内日志和更新备份。外部导出的文件保持不变。", table: "Settings")
                 : String(localized: "默认保留订阅、个人规则、代理凭据和设置，重新安装后可以继续使用。", table: "Settings"))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: installation.removed) { _, removed in if removed { dismiss() } }
        .interactiveDismissDisabled(installation.busy)
        .alert(String(localized: "永久删除个人数据？", table: "Settings"), isPresented: $confirmErase) {
            Button("取消", role: .cancel) {}
            Button(String(localized: "卸载并删除数据", table: "Settings"), role: .destructive) { remove() }.keyboardShortcut(nil)
        } message: { Text("此操作无法撤销。需要保留配置时，请先取消并导出备份。", tableName: "Settings") }
    }

    private func remove() {
        Task { await installation.maintain(session, uninstall: true, deleteData: erase, reviewBackground: reviewBackground) }
    }
}
