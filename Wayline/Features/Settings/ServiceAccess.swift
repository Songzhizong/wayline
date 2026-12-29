import SwiftUI
import WaylineApplication
import WaylineDomain
import WaylineSystemProxy

/// Only explicit foreground requests enter this flow. Startup and recovery use the runtime directly.
@MainActor @Observable
final class ServiceAccess {
    enum Target: Equatable {
        case proxy(CaptureMode), dns

        var installationDetail: String {
            switch self {
            case .proxy(.system): String(localized: "安装完成后，Wayline 将自动开启系统代理。", table: "Settings")
            case .proxy(.tun): String(localized: "安装完成后，Wayline 将自动开启 TUN 模式。", table: "Settings")
            case .dns: String(localized: "安装完成后，Wayline 将自动开启系统 DNS 保护。", table: "Settings")
            }
        }

        var detail: String {
            switch self {
            case .proxy(.system): String(localized: "服务就绪后将自动开启系统代理。", table: "Settings")
            case .proxy(.tun): String(localized: "服务就绪后将自动开启 TUN 模式。", table: "Settings")
            case .dns: String(localized: "服务就绪后将自动开启系统 DNS 保护。", table: "Settings")
            }
        }
    }

    private weak var session: AppSession?
    let capture: SystemCapture
    private(set) var target: Target?
    private(set) var registration: ServiceRegistration?
    private var working = false
    private(set) var showing = false
    private var approved = false

    init(session: AppSession, capture: SystemCapture) {
        self.session = session
        self.capture = capture
    }

    var busy: Bool { working || capture.managing || session?.installation?.busy == true }

    var status: ServiceCardStatus {
        .resolve(capture, registration: registration, stopping: session?.overview.power.stopping == true)
    }

    var action: ServiceCardStatus.Action? {
        let action = status.action
        if action == .retry, case .eligible = registration, capture.canActivate { return .activate }
        return action
    }

    func request(_ target: Target) {
        guard let session, self.target == nil, !working, session.installation?.presenting != true,
              session.installation?.removed != true, !session.navigation.showingGuide else { return }
        self.target = target
        check()
    }

    func check(_ action: ServiceCardStatus.Action? = nil) {
        guard let session, target != nil, !working, !approved else { return }
        if action == .diagnose {
            cancel()
            session.navigation.show(.service)
            return
        }
        if action == .settings {
            if let installation = session.installation { installation.openApproval(session) }
            else { session.startup.openLoginItems() }
            return
        }
        working = true
        Task {
            defer { working = false }
            registration = await capture.registration
            guard target != nil else { return }
            if let operation = operation(for: action) {
                if operation != .check, let installation = session.installation {
                    await installation.manageService(operation, in: session)
                } else {
                    await capture.manage(operation)
                }
                registration = await capture.registration
            }
            guard target != nil else { return }
            if case .eligible = registration, capture.connected, !capture.uncertain, !capture.needsApproval,
               !capture.managing, session.installation?.busy != true {
                approved = true
                if showing { showing = false } else { dismissed() }
            } else if !showing {
                if session.panel.canNavigateFromMenu { showing = true }
                else { target = nil }
                session.panel.presentFromMenu()
            }
        }
    }

    private func operation(for selection: ServiceCardStatus.Action?) -> SystemCapture.Action? {
        guard !capture.managing, !capture.hasLease, !capture.acquiring, !capture.uncertain,
              session?.installation?.busy != true else { return nil }
        // Never turn a stale confirmation into a different privileged operation.
        if selection == action {
            switch selection {
            case .install: return .register
            case .activate: return .activate
            case .reinstall: return .reinstall
            default: break
            }
        }
        // A health check can wake an idle service without an administrator prompt.
        guard registration != .absent, registration != .incomplete else { return nil }
        return !capture.connected || selection == .retry || selection == .check ? .check : nil
    }

    func cancel() {
        target = nil
        showing = false
        approved = false
        session?.installation?.stopApprovalWatch()
    }

    func waitForApproval() async {
        guard case .pending = registration else { return }
        if let session, let installation = session.installation, !installation.preview, capture.needsApproval {
            installation.awaitApprovalIfNeeded(session)
            return
        }
        // Development builds don't have an AppInstallation to watch approval.
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            let latest = await capture.registration
            guard !Task.isCancelled else { return }
            if latest != registration { check(); return }
        }
    }

    func dismissed() {
        let requested = target
        target = nil
        showing = false
        guard approved, let requested, let session else { return }
        approved = false
        let model = session.overview
        switch requested {
        case .proxy(let mode):
            guard model.canToggle(mode), !model.settings.isActive(mode) else { return }
            model.settings.startCapture(mode)
            if model.settings.portRequest != nil || model.settings.startBlock != nil || model.settings.errorMessage != nil {
                session.panel.presentFromMenu()
            }
        case .dns:
            guard session.dns.settings.scope == "system", !session.dns.switchedOn else { return }
            session.dns.enable()
        }
    }
}

struct ServiceAccessDialog: View {
    @Environment(\.wayline) private var theme
    let access: ServiceAccess

    var body: some View {
        let status = access.status
        let action = access.action
        let install = action == .install
        let title = install ? String(localized: "安装系统服务", table: "Settings") : status.title
        let detail = install ? String(localized: "安装 \(HelperIdentity.name) 需要管理员授权。", table: "Settings") : status.summary
        let primary = action == .diagnose ? String(localized: "检查服务") : action?.localizedTitle
        DialogLayout(size: .small) {
            shield.frame(maxWidth: .infinity)
        } content: {
            VStack(spacing: theme.metrics.medium) {
                Text(title).font(theme.fonts.contentTitle).accessibilityAddTraits(.isHeader)
                VStack(spacing: 6) {
                    Text(detail).foregroundStyle(theme.colors.muted)
                    if action != .diagnose, let target = access.target {
                        Text(install ? target.installationDetail : target.detail)
                    }
                }
                .font(theme.fonts.input)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            if install, let warning = access.capture.warning {
                WaylineNotice(warning, kind: .error)
            }
        } footer: {
            HStack(spacing: theme.metrics.medium) {
                Button(action: access.cancel) {
                    Text("取消").frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.waylineSecondary).keyboardShortcut(.cancelAction)
                if let primary {
                    Button { access.check(action) } label: {
                        Text(primary).frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.waylinePrimary).waylineLoading(access.busy)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.regular)
            .padding(.top, 6)
            .disabled(access.busy)
            .padding(.horizontal, theme.metrics.section)
        }
        .interactiveDismissDisabled()
        .task(id: access.registration) { await access.waitForApproval() }
        .onChange(of: access.busy) { _, busy in
            guard !busy, access.showing, access.capture.connected else { return }
            switch access.registration {
            case .pending, .eligible: access.check()
            default: break
            }
        }
    }

    private var shield: some View {
        Image(systemName: "shield.fill")
            .resizable().scaledToFit()
            .foregroundStyle(LinearGradient(colors: [Color(red: 0.47, green: 0.82, blue: 1),
                                                     .blue, Color(red: 0.02, green: 0.32, blue: 0.94)],
                                            startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                Image(systemName: "shield").resizable().scaledToFit()
                    .foregroundStyle(LinearGradient(colors: [.white.opacity(0.48), .white.opacity(0.08)],
                                                    startPoint: .top, endPoint: .bottom))
                Image(systemName: "checkmark").font(.system(size: 32, weight: .bold, design: .rounded))
                    .foregroundStyle(.white).shadow(color: .blue.opacity(0.45), radius: 1, y: 1)
            }
            .frame(width: 60, height: 64)
            .shadow(color: .blue.opacity(0.28), radius: 5, y: 3)
            .accessibilityHidden(true)
    }
}
