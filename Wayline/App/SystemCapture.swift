import Foundation
import Observation
import WaylineApplication
import WaylineDomain
import WaylineSystemProxy

protocol CaptureClient: Sendable {
    var status: String { get async }
    var registration: ServiceRegistration { get async }
    func tun(_ id: UUID, operation: TUNOperation) async throws
    func verifyTUNInstallation() async throws
    func health() async throws
    func start(_ plan: ProxyPlan, session: UUID, confirming: UUID?) async throws
    func stop() async throws
    func verify() async throws
    func register() async throws
    func activate() async throws
    func unregister() async throws
}

extension HelperClient: CaptureClient {}

@MainActor @Observable
final class SystemCapture {
    enum Action { case check, register, activate, unregister, reinstall }
    private let client: any CaptureClient
    private weak var model: OverviewModel?
    private weak var logs: LogJournal?
    private(set) var service = String(localized: "正在检查")
    private(set) var notice = String(localized: "未接管系统网络")
    private(set) var warning: String?
    private var proxyUncertain = false
    private(set) var tunUncertain = false
    var uncertain: Bool { proxyUncertain || tunUncertain }
    var activeNotice: String {
        if tunUncertain { return HelperFailure.tunRecovery.localizedDescription }
        if proxyUncertain { return String(localized: "系统代理待核实", table: "Runtime") }
        if waitingForNetwork { return String(localized: "系统代理等待网络", table: "Runtime") }
        if tunActive && active != nil { return String(localized: "系统代理 + TUN", table: "Overview") }
        if tunActive { return String(localized: "TUN 已接管", table: "Runtime") }
        if active != nil { return String(localized: "系统代理已接管", table: "Runtime") }
        return notice
    }
    private(set) var management: Action?
    var managing: Bool { management != nil }
    var registration: ServiceRegistration { get async { await client.registration } }
    private var tunID: UUID?
    private(set) var tunActive = false {
        didSet { if oldValue != tunActive { model?.exitIP.invalidatePath() } }
    }
    private var proxyHeartbeat: Task<Void, Never>?
    private(set) var waitingForNetwork = false {
        didSet { if oldValue != waitingForNetwork { model?.exitIP.invalidatePath() } }
    }
    var hasLease: Bool { active != nil || tunActive }
    var acquiring: Bool { requested && active == nil }
    private(set) var connected = false
    private(set) var needsApproval = false
    private(set) var lastFailure: HelperFailure?

    struct Replacement {
        let id: UUID
        let action: String

        init?(_ reason: HelperFailure?, id: UUID) {
            self.id = id
            switch reason {
            case .matchingProxy: action = String(localized: "重新接管", table: "Runtime")
            case .unusedProxy: action = String(localized: "清理并接管", table: "Runtime")
            case .otherProxy: action = String(localized: "临时切换", table: "Runtime")
            default: return nil
            }
        }
    }

    private(set) var replacement: Replacement?
    // Only the task created by this explicit start may carry the confirmation.
    // Port preflight can be asynchronous, cancelled or superseded by another start.
    @TaskLocal private static var confirmation: UUID?

    func confirm(_ item: Replacement) {
        guard replacement?.id == item.id, let model, model.canToggle(.system),
              !uncertain, !managing, !model.systemProxyEnabled else { return }
        Self.$confirmation.withValue(item.id) { model.settings.startCapture(.system) }
    }

    func dismiss(_ item: Replacement) {
        guard replacement?.id == item.id else { return }
        replacement = nil
        warning = nil
        lastFailure = nil
    }

    var notify: (() -> Void)?
    var hostingCore: Bool { model?.local?.managed == true }
    var canReinstall: Bool { lastFailure == .version && !uncertain && !hasLease && !requested && !hostingCore }
    var canActivate: Bool {
        guard !connected, !uncertain, let lastFailure else { return false }
        return [.publication, .unavailable, .timeout].contains(lastFailure)
    }

    func refreshApproval() async {
        guard replacement == nil, !managing, !requested, tunID == nil, let helper = client as? HelperClient else { return }
        if needsApproval, case .pending = helper.registration { return }
        guard !Task.isCancelled, !managing, !requested else { return }
        await manage(.check)
    }

    func unregisterForRemoval() async throws {
        guard !managing, !requested, tunID == nil else { throw HelperFailure.busy }
        await tail?.value
        guard !uncertain, active == nil else { throw HelperFailure.recovery }
        try await client.unregister()
        connected = false
        needsApproval = false
        lastFailure = nil
        warning = nil
        notice = String(localized: "未接管系统网络")
        service = await client.status
    }
    private var active: ProxyPlan? {
        didSet {
            // Capture can change while the overview is unmounted and the kernel revision stays the same.
            if (oldValue == nil) != (active == nil) { model?.exitIP.invalidatePath() }
        }
    }
    private var requested = false
    private var verified: ProxyPlan?
    private var restoredListeners: ProxySettings?
    @ObservationIgnored private var tail: Task<Void, Never>?

    init(client: any CaptureClient) { self.client = client }

    func connect(_ model: OverviewModel, logs: LogJournal) {
        self.model = model
        self.logs = logs
        Task { await manage(.check) }
    }

    private func log(_ text: StaticString, error: Bool = false) {
        guard let model else { return }
        logs?.append(text, .capture, source: .helper, level: error ? .error : .info,
                     preferences: model.settings.settings.advanced)
    }

    // Keep release behind an outstanding start, even when its caller was cancelled.
    private func serialized(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = tail
        let next = Task {
            await previous?.value
            await operation()
        }
        tail = next
        await next.value
    }

    func manage(_ action: Action) async {
        guard !managing else { return }
        management = action
        defer { management = nil }
        await serialized { [self] in
            guard active == nil, !requested, tunID == nil else { return }
            replacement = nil
            do {
                switch action {
                case .check: try await client.health()
                case .register:
                    log("请求注册特权服务")
                    try await client.register()
                case .activate:
                    log("请求启动特权服务")
                    try await client.activate()
                case .reinstall:
                    guard canReinstall else { return }
                    // Recheck before removing anything: the service may already have been updated.
                    do {
                        try await client.health()
                    }
                    catch HelperFailure.version {
                        try await client.unregister()
                        connected = false
                        lastFailure = nil
                        try Task.checkCancellation()
                        try await client.register()
                    }
                case .unregister: try await client.unregister()
                }
                if action != .unregister, action != .check || model?.installation?.presenting == true ||
                    model?.installation?.reauthorizing == true {
                    // A successful health probe alone cannot confirm background permission.
                    switch await client.registration {
                    case .eligible: break
                    case .pending: throw HelperFailure.approval
                    default: throw HelperFailure.permissionUnknown
                    }
                }
                let authorized = needsApproval || action == .register || action == .activate || action == .reinstall
                lastFailure = nil
                needsApproval = false
                connected = action != .unregister
                if authorized && connected { model?.installation?.verifiedSystemService() }
                service = action == .unregister ? await client.status : String(localized: "已连接 · 协议 v\(HelperIdentity.version)", table: "Runtime")
                log(action == .unregister ? "特权服务已注销" : "特权服务身份、协议与恢复状态核验通过")
                if !requested {
                    warning = nil
                    proxyUncertain = false
                    tunUncertain = false
                    notice = String(localized: "未接管系统网络")
                }
            } catch {
                if error is CancellationError {
                    service = await client.status
                    warning = String(localized: "已取消管理员授权。", table: "Runtime")
                    return
                }
                connected = false
                lastFailure = error is RetiredServiceError ? .identity : error as? HelperFailure
                needsApproval = lastFailure == .approval
                service = await client.status
                if needsApproval {
                    warning = nil
                    notice = String(localized: "等待 macOS 批准后台服务", table: "Runtime")
                } else if action == .check && lastFailure == .installation {
                    warning = nil
                    if !uncertain { notice = String(localized: "未接管系统网络") }
                } else {
                    warning = error.localizedDescription
                    log("特权服务未通过检查，请核对授权和恢复状态", error: true)
                    if lastFailure == .recovery { markUncertain() }
                    if lastFailure == .tunRecovery { tunUncertain = true; notice = HelperFailure.tunRecovery.localizedDescription }
                }
            }
        }
    }

    // A local-only instance may have started before the service was installed.
    // Check first so an unavailable service cannot disrupt a working listener.
    func requireManagedService() async throws {
        do {
            try await client.verifyTUNInstallation()
        } catch {
            lastFailure = error as? HelperFailure
            needsApproval = lastFailure == .approval
            connected = false
            warning = error.localizedDescription
            throw error
        }
    }

    func prepareTUN(_ id: UUID) async throws {
        await serialized { [self] in
            guard tunID == nil, !uncertain else { return }
            replacement = nil
            notice = String(localized: "正在启动 TUN", table: "Runtime")
            warning = nil
            do {
                try await client.tun(id, operation: .start)
                tunID = id
                connected = true
                lastFailure = nil
                needsApproval = false
            } catch {
                let failure = error as? HelperFailure
                lastFailure = failure
                connected = false
                needsApproval = failure == .approval
                warning = error.localizedDescription
                notice = String(localized: "TUN 启动失败", table: "Runtime")
                if failure == .timeout || failure == .unavailable {
                    tunID = id
                    await endTUN()
                } else if failure == .tunRecovery {
                    tunUncertain = true
                    notice = HelperFailure.tunRecovery.localizedDescription
                }
            }
        }
        guard tunID == id else { throw lastFailure ?? HelperFailure.busy }
    }

    func verifyTUN(_ id: UUID) async throws {
        guard id == tunID else { throw HelperFailure.expired }
        try await client.tun(id, operation: .renew)
        guard id == tunID else { throw HelperFailure.expired }
        tunActive = true
        notice = String(localized: "TUN 已接管", table: "Runtime")
        service = String(localized: "已连接 · 协议 v\(HelperIdentity.tunVersion)", table: "Runtime")
    }

    func endTUN() async {
        guard let id = tunID else { return }
        tunActive = false
        notice = String(localized: "正在恢复 TUN 路由", table: "Runtime")
        // Invalidate pending renewals before waiting for route recovery.
        tunID = nil
        do {
            // Only the supervisor can confirm recovery if the Core exited
            // before the controller returned its acknowledgement.
            try await client.tun(id, operation: .stop)
            notice = String(localized: "未接管系统网络")
        } catch {
            tunUncertain = true
            connected = false
            lastFailure = .tunRecovery
            notice = HelperFailure.tunRecovery.localizedDescription
            warning = notice
        }
    }

    func start(_ live: ProxySettings) async throws {
        let confirmation = Self.confirmation
        guard confirmation == nil || confirmation == replacement?.id else { throw HelperFailure.changed }
        if let replacement { dismiss(replacement) }
        verified = nil
        restoredListeners = nil
        requested = true
        log("请求开启系统代理")
        await reconcile(live, confirming: confirmation)
        guard active != nil else { throw HelperFailure.unavailable }
    }

    func reconcile(_ live: ProxySettings, rollback: Bool = false, confirming: UUID? = nil) async {
        await serialized { [self] in
            guard requested, let model else { return }
            do {
                let saved = model.settings.settings
                let plan: ProxyPlan
                if let verified, live.credentialID == nil, saved.proxy.credentialID == nil,
                   ListenerPorts(live).differsFrom(ListenerPorts(saved.proxy)),
                   rollback || restoredListeners == live {
                    // Only resume the previously verified endpoints after Runtime rolled back.
                    var previous = saved
                    previous.proxy = live
                    guard try ProxyPlan(settings: previous, live: live) == verified else { throw ProxyPlan.Issue.listeners }
                    restoredListeners = live
                    plan = verified
                } else {
                    restoredListeners = nil
                    plan = try ProxyPlan(settings: saved, live: live)
                }
                if active == plan { return }
                if waitingForNetwork && !plan.reapply {
                    requested = false
                    try await detach()
                    model.power.lostCapture()
                    return
                }
                if active != nil { try await detach() }
                guard requested else { return }
                notice = String(localized: "正在接管", table: "Runtime")
                log(plan.services == nil ? "本地监听就绪，自动选择网络服务" : "本地监听就绪，核验指定网络服务")
                let id = UUID()
                do {
                    try await client.start(plan, session: id, confirming: confirming)
                } catch {
                    replacement = Replacement(error as? HelperFailure, id: id)
                    throw error
                }
                connected = true
                verified = plan
                active = plan
                // Route recovery can exceed the 12-second proxy lease.
                // Keep its heartbeat independent of TUN and core sampling.
                proxyHeartbeat = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        guard self?.active != nil else { return }
                        await self?.verify()
                    }
                }
                proxyUncertain = false
                model.installation?.verifiedSystemService()
                warning = nil
                service = String(localized: "已连接 · 协议 v\(HelperIdentity.version)", table: "Runtime")
                notice = String(localized: "系统代理已接管", table: "Runtime")
                log("恢复快照已保存，代理配置已提交并通过读回核验")
            } catch { await fail(error) }
        }
    }

    func verify() async {
        await serialized { [self] in
            guard requested, active != nil else { return }
            do {
                try await client.verify()
                waitingForNetwork = false
            } catch HelperFailure.waitingForNetwork {
                waitingForNetwork = true
            } catch { await fail(error) }
        }
    }

    private func markUncertain() {
        proxyUncertain = true
        notice = String(localized: "系统代理待核实", table: "Runtime")
        log("无法确认恢复结果，请检查系统代理残留", error: true)
    }

    private func fail(_ error: Error) async {
        requested = false
        warning = error.localizedDescription
        service = await client.status
        notify?()
        let failure = error as? HelperFailure
        lastFailure = failure
        needsApproval = failure == .approval
        connected = replacement != nil
        if failure == .changed {
            log("网络或系统代理被外部修改，停止接管", error: true)
            if model?.settings.settings.systemProxy.conflictPolicy == .notify {
                model?.settings.errorMessage = warning
            }
        } else { log("系统代理未通过核验", error: true) }
        if active != nil {
            do { try await detach() }
            catch { warning = error.localizedDescription }
        } else if let failure, [.recovery, .timeout, .unavailable, .busy].contains(failure) {
            markUncertain()
        }
        if replacement != nil {
            notice = tunActive ? String(localized: "TUN 已接管", table: "Runtime") : String(localized: "未接管系统网络")
        } else if !uncertain { notice = failure == .changed ? String(localized: "外部设置已变更", table: "Runtime") : String(localized: "系统代理接管失败", table: "Runtime") }
        model?.power.lostCapture()
    }

    private func detach() async throws {
        guard active != nil else { return }
        notice = String(localized: "正在恢复系统代理", table: "Runtime")
        log("正在恢复原系统代理")
        proxyHeartbeat?.cancel()
        proxyHeartbeat = nil
        defer { active = nil; waitingForNetwork = false }
        do {
            try await client.stop()
            proxyUncertain = false
            notice = String(localized: "未接管系统网络")
            log("系统代理恢复完成")
        } catch {
            if error as? HelperFailure != .changed { markUncertain() }
            throw error
        }
    }

    func suspend() async {
        await serialized { [self] in
            do { try await detach() }
            catch { await fail(error) }
        }
    }

    // RuntimeSession only calls this for an actual process replacement.
    // Keep the user's intent in PowerSession until the new graph is ready.
    func suspendForCoreStop() async {
        await suspend()
        if tunID != nil { await model?.power.releaseTUN?() }
    }

    func stopProxy() async {
        requested = false
        await suspend()
    }

    func stop() async {
        if let replacement { dismiss(replacement) }
        await stopProxy()
        await endTUN()
    }
}
