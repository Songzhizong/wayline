import SwiftUI
import WaylineSystemProxy

/// Presentation only. An installed or allowed daemon is not proof of a live connection.
struct ServiceCardStatus {
    typealias Tone = WaylineStatusTone
    enum Action: String {
        case install = "安装并授权…", settings = "打开系统设置", activate = "启动服务…"
        case check = "检查连接", retry = "重新检查", diagnose = "查看诊断", reinstall = "重新安装"
    }

    let title: String
    let summary: String
    let tone: Tone
    let action: Action?

    private init(_ title: String, _ summary: String, _ tone: Tone, _ action: Action? = nil) {
        self.title = title
        self.summary = summary
        self.tone = tone
        self.action = action
    }

    @MainActor static func resolve(_ capture: SystemCapture?, registration: ServiceRegistration?,
                                   stopping: Bool) -> Self {
        guard let capture else { return Self(String(localized: "隔离环境", table: "Settings"), String(localized: "未连接系统服务，未接管网络。", table: "Settings"), .neutral) }
        if let action = capture.management {
            switch action {
            case .register: return Self(String(localized: "正在安装", table: "Settings"), String(localized: "请在系统提示中确认安装 \(HelperIdentity.name)。", table: "Settings"), .progress)
            case .activate: return Self(String(localized: "正在启动", table: "Settings"), String(localized: "启动后将自动检查服务连接。", table: "Settings"), .progress)
            case .check: return Self(String(localized: "正在检查"), String(localized: "正在核验服务身份和恢复状态。", table: "Settings"), .progress)
            case .reinstall: return Self(String(localized: "正在重新安装服务", table: "Settings"), String(localized: "请按系统提示授权，完成后会自动检查连接。", table: "Settings"), .progress)
            case .unregister: return Self(String(localized: "正在移除", table: "Settings"), String(localized: "正在核对恢复状态并移除 \(HelperIdentity.name)。", table: "Settings"), .progress)
            }
        }
        if capture.recoveryNeedsAttention {
            return Self(String(localized: "恢复待核实", table: "Settings"), capture.lastFailure == .tunRecovery ? capture.activeNotice : String(localized: "无法确认系统代理设置是否已恢复。", table: "Settings"), .error, .diagnose)
        }
        if stopping || capture.acquiring {
            return Self(String(localized: "正在切换", table: "Settings"), capture.notice, .progress)
        }
        guard let registration else { return Self(String(localized: "正在检查"), String(localized: "正在读取服务状态。", table: "Settings"), .progress) }
        switch registration {
        case .absent:
            #if DEBUG
            return Self(String(localized: "未安装"), String(localized: "启用系统代理或 TUN 前，请先安装开发服务。", table: "Settings"), .neutral, .install)
            #else
            return Self(String(localized: "未安装"), String(localized: "仅使用本地代理时，无需安装此服务。", table: "Settings"), .neutral, .install)
            #endif
        case .incomplete:
            return Self(String(localized: "安装异常", table: "Settings"), String(localized: "服务文件不完整或属于其他安装。", table: "Settings"), .error, .diagnose)
        case .pending:
            return Self(String(localized: "后台活动受限", table: "Settings"), String(localized: "请在「登录项与扩展」中允许 \(HelperIdentity.name)。", table: "Settings"), .warning, .settings)
        case .eligible, .unconfirmed: break
        }
        if capture.connected {
            if capture.waitingForProxy {
                return Self(String(localized: "等待恢复接管", table: "Runtime"), capture.waitingMessage, .warning)
            }
            if capture.waitingForNetwork {
                return Self(String(localized: "等待网络连接", table: "Runtime"), capture.activeNotice, .warning)
            }
            if capture.hasLease {
                return Self(String(localized: "使用中"), capture.tunActive ? capture.activeNotice : String(localized: "Wayline 正在接管系统代理。", table: "Settings"), .success)
            }
            if case .unconfirmed = registration {
                return Self(String(localized: "权限待确认", table: "Settings"), String(localized: "服务已连接，系统尚未确认后台权限。", table: "Settings"), .warning, .retry)
            }
            if capture.hostingCore {
                return Self(String(localized: "使用中"), String(localized: "正在托管本地代理。移除服务前请先停止代理。", table: "Settings"), .success, .check)
            }
            return Self(String(localized: "已就绪"), String(localized: "可开启系统代理或 TUN。", table: "Settings"), .success, .check)
        }
        switch capture.lastFailure {
        case .publication:
            return Self(String(localized: "服务未启动", table: "Settings"), String(localized: "服务已安装，系统尚未加载任务。", table: "Settings"), .warning, .activate)
        case .version where capture.canReinstall:
            return Self(String(localized: "服务版本不符", table: "Settings"), capture.warning ?? capture.notice, .error, .reinstall)
        case .identity, .version, .incompatibleProtocol, .incomplete, .installation:
            return Self(String(localized: "服务不可用"), capture.warning ?? String(localized: "请核对应用的安装位置与版本。", table: "Settings"), .error, .diagnose)
        case .changed, .conflict, .invalid:
            return Self(String(localized: "接管失败", table: "Settings"), capture.warning ?? capture.notice, .warning, .diagnose)
        default:
            return Self(String(localized: "连接异常", table: "Settings"), capture.warning ?? String(localized: "尚未确认服务连接，请重新检查。", table: "Settings"), .warning, .retry)
        }
    }
}

struct SystemServiceCard: View {
    @Environment(\.wayline) private var theme
    let session: AppSession
    let diagnose: () -> Void
    @ViewState private var details = false
    @ViewState private var preparingUpgrade = false
    @ViewState private var removing = false
    @ViewState private var registration: ServiceRegistration?

    private var capture: SystemCapture? { session.overview.local?.capture }
    private var status: ServiceCardStatus {
        .resolve(capture, registration: registration, stopping: session.overview.power.stopping)
    }

    private var locked: Bool {
        let power = session.overview.power
        if case .starting = power.phase { return true }
        return session.installation?.busy == true || power.capturing || power.stopping ||
            capture?.managing == true || capture?.hasLease == true || capture?.acquiring == true
    }

    private var installed: Bool {
        switch registration {
        case .eligible, .unconfirmed, .pending: true
        default: false
        }
    }

    private var canRemove: Bool { installed && !locked && capture?.uncertain == false && capture?.hostingCore == false }

    var body: some View {
        let state = status
        WaylineCard {
            VStack(alignment: .leading, spacing: theme.metrics.medium) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: theme.metrics.medium) {
                        info(state).fixedSize()
                        Spacer(minLength: 0)
                        controls(state)
                    }
                    VStack(alignment: .leading, spacing: theme.metrics.medium) {
                        info(state)
                        HStack { Spacer(); controls(state) }
                    }
                }
                if let warning = capture?.warning, capture?.replacement == nil, state.tone != .progress,
                   warning != state.summary, capture?.lastFailure != .publication, capture?.lastFailure != .recovery {
                    WaylineNotice(warning, kind: state.tone == .error ? .error : .warning)
                }
            }.padding(.vertical, 6)
        }
        .task(id: capture?.managing == true ? nil : capture?.service) {
            if capture?.managing == false { await readRegistration() }
        }
        #if DEBUG
        .task(id: capture?.needsApproval) {
            guard let capture, capture.needsApproval else { return }
            while !Task.isCancelled && capture.needsApproval {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await capture.refreshApproval()
            }
        }
        #endif
        .sheet(isPresented: $details) {
            if let capture {
                ServiceDetails(capture: capture, registration: registration)
                    .task { await readRegistration() }
            }
        }
        .alert(String(localized: "为手动升级移除系统服务？", table: "Settings"), isPresented: $preparingUpgrade) {
            Button("取消", role: .cancel) {}
            Button(String(localized: "移除并退出", table: "Settings"), role: .destructive) {
                Task { await session.installation?.maintain(session, uninstall: false, deleteData: false) }
            }.keyboardShortcut(nil)
        } message: {
            Text("仅在安装程序或版本说明要求时使用。Wayline 会备份当前应用并替换上次备份，恢复网络、停止内核、移除系统服务并退出。个人数据和登录偏好会保留。安装新版后需重新授权。", tableName: "Settings")
        }
        .alert(String(localized: "移除系统服务？", table: "Settings"), isPresented: $removing) {
            Button("取消", role: .cancel) {}
            Button(String(localized: "移除服务", table: "Settings"), role: .destructive) {
                Task {
                    guard canRemove else { return }
                    await capture?.manage(.unregister)
                }
            }.keyboardShortcut(nil).disabled(!canRemove)
        } message: {
            Text("移除 \(HelperIdentity.name) 需要管理员确认。应用、个人数据和本地代理功能会保留。再次使用系统代理或 TUN 前需重新安装服务。", tableName: "Settings")
        }
    }

    private func readRegistration() async {
        let value = await capture?.registration
        if !Task.isCancelled { registration = value }
    }

    private func info(_ state: ServiceCardStatus) -> some View {
        HStack(spacing: theme.metrics.cardGap) {
            Image(systemName: "gearshape.2.fill").font(theme.fonts.featureSymbol)
                .foregroundStyle(theme.colors.accent)
                .frame(width: 46, height: 46)
                .background(theme.materials.accentWash, in: RoundedRectangle(cornerRadius: theme.metrics.groupRadius))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 11) { heading; badge(state) }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) { heading; badge(state) }
                }
                Text(state.summary).font(theme.fonts.body)
                    .foregroundStyle(capture?.hasLease == true ? theme.colors.ink : theme.colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.accessibilityElement(children: .combine)
    }

    private var heading: some View {
        #if DEBUG
        WaylineCardTitle(title: String(localized: "系统服务 · 开发版", table: "Settings"))
        #else
        WaylineCardTitle(title: String(localized: "系统服务", table: "Settings"))
        #endif
    }

    private func badge(_ state: ServiceCardStatus) -> some View {
        WaylineStatusBadge(.init(state.title, state.tone), style: .inline, marker: .symbol)
    }

    private func controls(_ state: ServiceCardStatus) -> some View {
        HStack(spacing: 10) {
            if let action = state.action {
                Button(action.localizedTitle) { perform(action) }
                    .buttonStyle(action == .check ? WaylineButtonStyle.waylineSecondary : .waylinePrimary)
                    .controlSize(.regular).disabled(locked && action != .diagnose)
            }
            if let capture {
                Menu {
                    Button(String(localized: "服务详情…", table: "Settings"), systemImage: "info.circle") { details = true }
                    if state.action != .settings {
                        Button(String(localized: "打开登录项与扩展", table: "Settings"), systemImage: "gearshape") { session.startup.openLoginItems() }
                    }
                    if !locked && state.action != .check && state.action != .retry && installed {
                        Button("重新检查", systemImage: "arrow.clockwise") { perform(.retry) }
                    }
                    if capture.canActivate && installed && state.action == .retry {
                        Button("启动服务…", systemImage: "play") { perform(.activate) }.disabled(locked)
                    }
                    if state.action != .diagnose {
                        Divider()
                        Button(String(localized: "查看服务诊断", table: "Settings"), systemImage: "stethoscope", action: diagnose)
                    }
                    if installed {
                        Divider()
                        if let installation = session.installation, !installation.preview {
                            Button(String(localized: "为手动升级移除服务…", table: "Settings"), systemImage: "arrow.up.square") {
                                preparingUpgrade = true
                            }
                        }
                        Button(String(localized: "移除服务…", table: "Settings"), systemImage: "trash", role: .destructive) { removing = true }
                            .disabled(!canRemove)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }.menuStyle(.button).buttonStyle(.waylineIcon).controlSize(.regular).menuIndicator(.hidden)
                    .accessibilityLabel(String(localized: "更多服务操作", table: "Settings")).help(String(localized: "更多服务操作", table: "Settings"))
                    .disabled(state.tone == .progress || session.installation?.busy == true)
            }
        }.fixedSize()
    }

    private func perform(_ action: ServiceCardStatus.Action) {
        guard let capture else { return }
        switch action {
        case .diagnose: diagnose()
        case .settings:
            if let installation = session.installation { installation.openApproval(session) }
            else { session.startup.openLoginItems() }
        case .check, .retry:
            Task { if !locked { await capture.manage(.check) } }
        case .install, .activate, .reinstall:
            Task {
                guard !locked, action != .activate || capture.canActivate else { return }
                let operation: SystemCapture.Action
                switch action {
                case .activate: operation = .activate
                case .reinstall: operation = .reinstall
                default: operation = .register
                }
                if let installation = session.installation {
                    await installation.manageService(operation, in: session)
                } else { await capture.manage(operation) }
            }
        }
    }
}

struct ServiceDetails: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let capture: SystemCapture
    let registration: ServiceRegistration?

    private var installation: String {
        switch registration {
        case .absent: String(localized: "未安装")
        case .incomplete: String(localized: "安装异常或属于其他副本")
        case .eligible, .pending, .unconfirmed: String(localized: "已安装")
        case nil: String(localized: "正在读取", table: "Settings")
        }
    }

    private var permission: String {
        switch registration {
        case .eligible: String(localized: "已允许", table: "Settings")
        case .pending: String(localized: "受限", table: "Settings")
        case .absent: String(localized: "不适用")
        default: String(localized: "未确认")
        }
    }

    private func row(_ name: String, _ value: String) -> some View {
        WaylineInfoRow(name) { Text(value).fontWeight(.medium).textSelection(.enabled) }
            .accessibilityElement(children: .combine)
    }

    var body: some View {
        FrostDialog(size: .standard, title: String(localized: "服务详情", table: "Settings"), subtitle: String(localized: "托管代理内核，管理系统代理和 TUN，异常退出后尝试恢复网络。", table: "Settings"), symbol: "gearshape.2.fill",
                    primary: String(localized: "完成"), submit: { dismiss() }) {
            DialogSection {
                row(String(localized: "服务名称"), HelperIdentity.name)
                row(String(localized: "安装状态", table: "Settings"), installation)
                row(String(localized: "后台权限", table: "Settings"), permission)
                Divider()
                row(String(localized: "服务连接", table: "Settings"), capture.connected ? String(localized: "已连接") : String(localized: "未连接"))
                row(String(localized: "通信协议", table: "Settings"), capture.connected ? "v\(capture.tunActive ? HelperIdentity.tunVersion : capture.hostingCore ? HelperIdentity.coreVersion : HelperIdentity.version)" : String(localized: "未协商", table: "Settings"))
                row(String(localized: "身份验证"), capture.connected ? String(localized: "已通过") : capture.lastFailure == .identity ? String(localized: "未通过") : String(localized: "未核实", table: "Settings"))
            }
            if let warning = capture.warning { WaylineNotice(warning, kind: .error) }
        }
    }
}
