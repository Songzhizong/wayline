import SwiftUI
import WaylineApplication
import WaylineDomain
import WaylineSystemProxy

struct FirstRunView: View {
    @Environment(\.wayline) private var theme
    let session: AppSession
    @Environment(\.dismiss) private var dismiss
    @Binding var startAfterDismissal: CaptureMode?
    var manual = false
    private var installation: AppInstallation? { session.installation }
    private var prepared: Bool { installation?.servicePrepared ?? (capture?.canActivate == true || capture?.needsApproval == true) }
    @ViewState private var working = false
    @ViewState private var error: String?
    @ViewState private var authorizing = false
    @ViewState private var target: CaptureMode?
    private var capture: SystemCapture? { session.overview.local?.capture }
    private var connected: Bool { capture?.connected == true }
    private var pending: Bool { capture?.needsApproval == true && prepared }
    private var running: Bool { installation?.busy == true || capture?.managing == true }
    private var locked: Bool { working || running }
    private var failure: String? { installation?.message ?? (pending || connected ? nil : capture?.warning) }
    private var autoFinish: Bool { connected && !locked && error == nil }

    private var title: String {
        if capture?.management == .reinstall { return String(localized: "正在重新安装服务", table: "Settings") }
        if installation?.authorizing == true { return String(localized: "正在安装或启动系统服务", table: "Settings") }
        if running { return String(localized: "正在检查服务连接", table: "Settings") }
        if connected { return String(localized: "系统服务已就绪", table: "Settings") }
        if failure != nil { return String(localized: "系统服务设置未完成", table: "Settings") }
        if pending { return String(localized: "后台活动受限", table: "Settings") }
        return String(localized: "setup.welcome.title", defaultValue: "Welcome to Wayline", table: "Settings")
    }

    private var subtitle: String {
        if installation?.reauthorizing == true, failure == nil, !pending {
            return String(localized: "需要重新验证系统服务。验证成功后，Wayline 将按你设置的代理启动策略运行。", table: "Settings")
        }
        if authorizing && (running || connected) {
            return target == nil ? String(localized: "服务验证后，代理将保持停止。", table: "Settings")
                : String(localized: "服务验证成功后将自动开启所选代理。", table: "Settings")
        }
        if running { return String(localized: "完成验证后将自动继续。此时不会接管网络。", table: "Settings") }
        if connected { return String(localized: "服务已连接。你可以从菜单栏开启系统代理或 TUN。", table: "Settings") }
        if capture?.canReinstall == true { return String(localized: "重新安装需要管理员授权。完成后会自动检查连接。", table: "Settings") }
        if capture?.lastFailure == .incompatibleProtocol { return String(localized: "你可以先使用本地代理。", table: "Settings") }
        if failure != nil { return String(localized: "系统代理尚未启用。你可以重试，或先使用本地代理。", table: "Settings") }
        if pending { return String(localized: "请在“登录项与扩展”允许 WaylineHelper 在后台运行。\n批准后会自动检查服务连接。", table: "Settings") }
        return String(localized: "setup.welcome.description", defaultValue: "The service runs the proxy core, manages System Proxy and TUN,\nand helps restore your network if Wayline quits unexpectedly.", table: "Settings")
    }

    private var shouldActivate: Bool {
        prepared && capture?.canActivate == true
    }

    private var primary: String {
        if running { return String(localized: "正在处理…") }
        if connected { return String(localized: "完成") }
        if pending { return String(localized: "前往系统设置", table: "Settings") }
        if capture?.canReinstall == true { return String(localized: "重新安装") }
        if shouldActivate { return String(localized: "启动服务", table: "Settings") }
        if !prepared && capture?.lastFailure == nil { return String(localized: "安装并授权", table: "Settings") }
        if failure != nil { return String(localized: "重新尝试") }
        return prepared ? String(localized: "检查连接") : String(localized: "安装并授权", table: "Settings")
    }

    var body: some View {
        if (manual || installation?.firstLaunch == true) && !authorizing {
            SetupGuide(session: session, manual: manual, prepared: prepared, error: error, serviceAction: primary) { mode in
                error = nil
                target = mode
                if connected || session.overview.local == nil { finish(.system); return }
                authorizing = true
                if capture?.lastFailure != .incompatibleProtocol { submit() }
            } skip: {
                if manual { dismiss() } else { finish(.local) }
            }
        } else {
            authorization
        }
    }

    private var authorization: some View {
        DialogLayout(size: .standard) {
            VStack(spacing: theme.metrics.cardGap) {
                WaylineBrandLogo(size: 64)
                Text(title).font(theme.fonts.sheetTitle).accessibilityAddTraits(.isHeader)
                Text(subtitle).foregroundStyle(theme.colors.muted)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity)
        } content: {
            status
        } footer: {
            DialogFooter(error: error) {
                HStack(spacing: theme.metrics.medium) {
                    if !running && (manual || !connected) {
                        Button {
                            if manual { installation?.stopApprovalWatch(); dismiss() }
                            else { finish(.local) }
                        } label: {
                            Text(manual ? String(localized: "取消") : String(localized: "稍后设置", table: "Settings")).frame(minWidth: 110)
                        }
                            .buttonStyle(.waylineSecondary).controlSize(.large).keyboardShortcut(.cancelAction)
                            .disabled(locked)
                    }
                    if capture?.lastFailure != .incompatibleProtocol {
                        Button { submit() } label: { Text(primary).frame(minWidth: 110) }
                            .buttonStyle(.waylinePrimary).controlSize(.large).keyboardShortcut(.defaultAction)
                            .disabled(locked)
                    }
                }
            }
        }
        .interactiveDismissDisabled()
        .task(id: pending) { if pending { installation?.awaitApprovalIfNeeded(session) } }
        .task(id: autoFinish) {
            guard autoFinish else { return }
            do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
            if autoFinish && (manual || installation?.presenting == true) { finish(.system) }
        }
    }

    @ViewBuilder private var status: some View {
        if locked {
            WaylineLoadingState(String(localized: "请稍候，无需重复操作", table: "Settings"), style: .local)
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
        } else {
            Label(prepared ? String(localized: "服务已安装，请检查连接", table: "Settings") : String(localized: "安装服务需要管理员确认，完成后自动核验连接", table: "Settings"), systemImage: prepared ? "shield" : "lock")
                .setupRow(theme.colors.muted)
        }
    }

    private func submit() {
        guard !locked else { return }
        if connected { finish(.system); return }
        if pending {
            if let installation { installation.openApproval(session) }
            else { session.startup.openLoginItems() }
            return
        }
        let action: SystemCapture.Action
        if capture?.canReinstall == true { action = .reinstall }
        else if shouldActivate { action = .activate }
        else if manual && prepared { action = .check }
        else { action = .register }
        working = true
        error = nil
        Task {
            defer { working = false }
            if let installation { await installation.manageService(action, in: session) }
            else { await capture?.manage(action) }
        }
    }

    private func finish(_ mode: SetupMode) {
        do {
            let preferred = mode == .system ? target : nil
            if manual {
                let model = session.overview
                guard model.canChooseSetupMode else { dismiss(); return }
                if model.local != nil {
                    guard connected, capture?.uncertain != true, capture?.needsApproval != true, !running else { return }
                }
                if installation?.mode == .local || (preferred != nil && preferred != model.capture) {
                    try model.saveSetupPreference(.system, preferred: preferred)
                }
                startAfterDismissal = preferred
                dismiss()
            } else if let installation, installation.presenting {
                try installation.finishSetup(mode, in: session, preferred: preferred)
                if !installation.presenting { startAfterDismissal = preferred }
            }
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

    var body: some View {
        FrostDialog(size: .standard, title: String(localized: "卸载 Wayline？", table: "Settings"),
                    subtitle: String(localized: "将恢复系统代理、注销后台服务并移除登录项。移除系统服务需要管理员确认。", table: "Settings"),
                    symbol: "trash", error: installation.message, busy: installation.busy,
                    destructive: true, cancel: { dismiss() }, primary: String(localized: "卸载", table: "Settings"), submit: {
            if erase { confirmErase = true } else { remove() }
        }) {
            Toggle(String(localized: "同时删除这台 Mac 上的 Wayline 个人数据", table: "Settings"), isOn: $erase).waylineCheckbox()
            Text(erase ? String(localized: "将永久删除订阅、个人代理、认证、规则、设置、应用内日志和更新备份。外部导出的文件保持不变。", table: "Settings")
                 : String(localized: "默认保留订阅、分流规则、代理凭据和设置，重新安装后可以继续使用。", table: "Settings"))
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
        Task { await installation.maintain(session, uninstall: true, deleteData: erase) }
    }
}
