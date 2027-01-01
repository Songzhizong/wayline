import Foundation
import Observation
import WaylineApplication
import WaylineDomain
import WaylineSystemProxy

enum ProxyAvailability: Sendable {
    case offline, outsideScope, online(primary: String, occupied: Bool)

    var primary: String? {
        if case let .online(primary, _) = self { primary } else { nil }
    }
}

protocol CaptureClient: Sendable {
    var status: String { get async }
    var registration: ServiceRegistration { get async }
    func tun(_ id: UUID, operation: TUNOperation) async throws
    func verifyTUNInstallation(proxy: UUID?) async throws
    func health() async throws
    func start(_ plan: ProxyPlan, session: UUID, confirming: UUID?) async throws
    func stop(session: UUID) async throws -> ProxyRecoveryOutcome
    func proxyAvailability(_ plan: ProxyPlan) async throws -> ProxyAvailability
    func verify(session: UUID) async throws
    func register() async throws
    func activate() async throws
    func unregister() async throws
}

extension HelperClient: CaptureClient {
    func proxyAvailability(_ plan: ProxyPlan) throws -> ProxyAvailability {
        let state = try MacProxyBackend.inspect(manual: plan.services)
        guard let primary = state.primary else { return .offline }
        guard state.selected > 0 else { return .outsideScope }
        return .online(primary: primary, occupied: state.conflict)
    }
}

// Recovery decisions are independent of delivery order. An acknowledgement
// proves cleanup, while the retired lease determines eligibility to resume.
enum ProxyDecision: Equatable {
    case end, report(HelperFailure), wait, acquire, replace

    private static func conflict(_ policy: SystemProxySettings.ConflictPolicy) -> Self {
        policy == .relinquish ? .end : .wait
    }

    static func released(_ result: ProxyRecoveryOutcome, cause: HelperFailure?, wanted: Bool,
                         policy: SystemProxySettings.ConflictPolicy) -> Self {
        guard wanted, cause != .expired else { return .end }
        switch result {
        case .ended: return .end
        case .ownershipLost: return .report(.ownershipLost)
        case .bypassChanged: return .report(.bypassChanged)
        case .verificationFailed: return .report(.verificationFailed)
        case .external: return conflict(policy)
        case .retry:
            guard let cause else { return .acquire }
            switch try? ProxyRecoveryOutcome(retired: cause) {
            case .retry: return .acquire
            case .external: return conflict(policy)
            default: return .report(cause)
            }
        }
    }

    static func available(_ state: ProxyAvailability?, policy: SystemProxySettings.ConflictPolicy,
                          external: Bool, attempted: Bool, manual: Bool, reapply: Bool,
                          original: String?) -> Self {
        if external && conflict(policy) == .end { return .end }
        switch state {
        case nil: return .wait
        case .offline: return reapply ? .wait : .end
        case .outsideScope: return .end
        case let .online(primary, occupied):
            if !reapply, original != primary { return .end }
            if !occupied { return .acquire }
            if conflict(policy) == .end { return .end }
            return manual || (policy == .maintain && !attempted) ? .replace : .wait
        }
    }
}

@MainActor @Observable
final class SystemCapture {
    enum Action { case check, register, activate, unregister, reinstall }
    private let client: any CaptureClient
    private weak var model: OverviewModel?
    private weak var logs: LogJournal?
    private(set) var service = String(localized: "正在检查")
    private(set) var notice = String(localized: "未接管系统网络")
    private var recordedWarning: String?
    private(set) var warning: String? {
        get { tunUncertain ? HelperFailure.tunRecovery.localizedDescription : recordedWarning }
        set { recordedWarning = newValue }
    }

    private enum Publication { case verified, offline, unconfirmed }
    private enum WaitIssue { case inspection, replacement, offline, checking, occupied, retry }
    private struct Wait {
        var external: Bool
        var attempted: Bool
        var issue = WaitIssue.retry
    }
    private enum Release {
        case lease(HelperFailure?), initial(HelperFailure), reapply(Wait)
    }
    private enum ProxySession {
        case idle, starting, live(UUID, Publication), releasing(UUID, Release), waiting(Wait)

        var publication: Publication? {
            if case .live(_, let state) = self { state } else { nil }
        }
    }
    private struct Verified {
        let plan: ProxyPlan
        var primary: String?
        var rollback: ProxySettings?
    }
    private var verified: Verified?
    private var proxy = ProxySession.idle {
        didSet {
            if oldValue.publication != proxy.publication { model?.exitIP.invalidatePath() }
        }
    }
    private var liveID: UUID? {
        if case let .live(id, _) = proxy { id } else { nil }
    }
    private var wait: Wait? {
        if case let .waiting(value) = proxy { value } else { nil }
    }
    private var wantsProxy: Bool { model?.power.usingSystem == true }
    private var healthPending: HelperFailure?
    @ObservationIgnored private var proxyCheck: Task<Void, Never>?
    @ObservationIgnored private var tunCheck: Task<Void, Never>?
    var proxyUncertain: Bool {
        switch proxy {
        case .live(_, .unconfirmed), .releasing: true
        default: healthPending == .recovery
        }
    }
    var tunUncertain: Bool {
        if case .releasing = tun { return true }
        return healthPending == .tunRecovery
    }
    var uncertain: Bool { proxyUncertain || tunUncertain }
    // Keep the release barrier until the Helper confirms cleanup. The first
    // acknowledgement of an external edit is normal progress, not a failure.
    var proxyNeedsAttention: Bool {
        if case let .releasing(_, .lease(cause)) = proxy,
           cause == .changed || cause == .conflict, recordedWarning == nil { return false }
        return proxyUncertain
    }
    var recoveryNeedsAttention: Bool { proxyNeedsAttention || tunUncertain }
    var activeNotice: String {
        if tunUncertain { return HelperFailure.tunRecovery.localizedDescription }
        if proxyNeedsAttention { return String(localized: "系统代理待核实", table: "Runtime") }
        if acquiring { return String(localized: "正在接管", table: "Runtime") }
        if waitingForProxy { return waitingMessage }
        if waitingForNetwork { return String(localized: "系统代理等待网络", table: "Runtime") }
        if tunActive && liveID != nil { return String(localized: "系统代理 + TUN", table: "Overview") }
        if tunActive { return String(localized: "TUN 已接管", table: "Runtime") }
        if liveID != nil { return String(localized: "系统代理已接管", table: "Runtime") }
        return notice
    }
    private(set) var management: Action?
    var managing: Bool { management != nil }
    var registration: ServiceRegistration { get async { await client.registration } }
    private enum TUNGrant: Equatable { case granted(UUID), verified(UUID), releasing(UUID) }
    private var tun: TUNGrant? {
        didSet { if oldValue != tun { model?.exitIP.invalidatePath() } }
    }
    private var tunID: UUID? {
        switch tun {
        case .granted(let id), .verified(let id): id
        default: nil
        }
    }
    var tunActive: Bool {
        if case .verified = tun { true } else { false }
    }
    var waitingForNetwork: Bool {
        if case .live(_, .offline) = proxy { true } else { wait?.issue == .offline }
    }
    var waitingForProxy: Bool { wait.map { $0.issue != .checking } ?? false }
    var waitingMessage: String {
        switch wait?.issue {
        case .inspection: String(localized: "无法读取系统代理设置，将自动重试。", table: "Runtime")
        case .replacement: String(localized: "无法替换当前代理，请先关闭其他代理。", table: "Runtime")
        case .offline: String(localized: "系统代理等待网络", table: "Runtime")
        case .occupied: String(localized: "系统代理释放后将自动恢复。", table: "Runtime")
        case .checking, .retry, nil: String(localized: "正在重新接管系统代理", table: "Runtime")
        }
    }
    private var lastReclaim: ContinuousClock.Instant?
    private func newWait() -> Wait {
        let recent = lastReclaim.map { $0.duration(to: .now) < .seconds(30) } ?? false
        return Wait(external: false, attempted: recent)
    }

    func reclaim() async {
        guard waitingForProxy, let model, model.canToggle(.system),
              let live = model.local?.status?.listeners else { return }
        await reconcile(live, reclaimNow: true)
    }

    var hasLease: Bool { liveID != nil || tunActive }
    var acquiring: Bool {
        if case .starting = proxy { return true }
        return wantsProxy && liveID == nil && !waitingForProxy
    }
    private(set) var connected = false
    var needsApproval: Bool { recordedFailure == .approval }
    private var recordedFailure: HelperFailure?
    private(set) var lastFailure: HelperFailure? {
        get { tunUncertain ? .tunRecovery : recordedFailure }
        set { recordedFailure = newValue }
    }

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
    var canReinstall: Bool { lastFailure == .version && !uncertain && !hasLease && !wantsProxy && !hostingCore }
    var canActivate: Bool {
        guard !connected, !uncertain, let lastFailure else { return false }
        return [.publication, .unavailable, .timeout].contains(lastFailure)
    }

    func refreshApproval() async {
        guard replacement == nil, !managing, !wantsProxy, tunID == nil, let helper = client as? HelperClient else { return }
        if needsApproval, case .pending = helper.registration { return }
        guard !Task.isCancelled, !managing, !wantsProxy else { return }
        await manage(.check)
    }

    func unregisterForRemoval() async throws {
        guard !managing, !wantsProxy, tunID == nil else { throw HelperFailure.busy }
        await tail?.value
        guard !uncertain, liveID == nil else { throw HelperFailure.recovery }
        try await client.unregister()
        connected = false
        lastFailure = nil
        warning = nil
        notice = String(localized: "未接管系统网络")
        service = await client.status
    }
    @ObservationIgnored private var tail: Task<Void, Never>?

    init(client: any CaptureClient) { self.client = client }

    func connect(_ model: OverviewModel, logs: LogJournal) {
        self.model = model
        self.logs = logs
        // DNS restoration observes this synchronously, before the first
        // health reply can identify an outstanding TUN cleanup.
        management = .check
        Task { await performManagement(.check) }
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

    private func checkHealth(_ request: () async throws -> Void) async throws {
        do { try await request() }
        catch let error as HelperFailure where error == .changed || error == .bypassChanged {
            // Activation and registration also end with a health probe.
            // Confirm the journal is clear without repeating privileged work.
            try await client.health()
        }
    }

    func manage(_ action: Action) async {
        guard !managing else { return }
        management = action
        await performManagement(action)
    }

    private func performManagement(_ action: Action) async {
        defer { management = nil }
        await serialized { [self] in
            guard liveID == nil, !wantsProxy, tun == nil else { return }
            if case .releasing = proxy { return }
            replacement = nil
            do {
                switch action {
                case .check: try await checkHealth(client.health)
                case .register:
                    log("请求注册特权服务")
                    try await checkHealth(client.register)
                case .activate:
                    log("请求启动特权服务")
                    try await checkHealth(client.activate)
                case .reinstall:
                    guard canReinstall else { return }
                    // Recheck before removing anything: the service may already have been updated.
                    do {
                        try await checkHealth(client.health)
                    }
                    catch HelperFailure.version {
                        try await client.unregister()
                        connected = false
                        lastFailure = nil
                        try Task.checkCancellation()
                        try await checkHealth(client.register)
                    }
                case .unregister: try await client.unregister()
                }
                if action == .unregister {
                    connected = false
                    service = await client.status
                    log("特权服务已注销")
                    clearFailure()
                } else {
                    try await finishHealth(authorizing: action != .check)
                }
            } catch {
                if error is CancellationError {
                    service = await client.status
                    warning = String(localized: "已取消管理员授权。", table: "Runtime")
                    return
                }
                connected = false
                lastFailure = error is RetiredServiceError ? .identity : error as? HelperFailure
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
                    if let failure = recordedFailure, failure == .recovery || failure == .tunRecovery {
                        followHealth(failure)
                    }
                }
            }
        }
    }

    private func clearFailure() {
        warning = nil
        lastFailure = nil
        notice = String(localized: "未接管系统网络")
    }

    private func finishHealth(authorizing: Bool) async throws {
        if authorizing || healthPending != nil || needsApproval || model?.installation?.presenting == true ||
            model?.installation?.reauthorizing == true {
            switch await client.registration {
            case .eligible: break
            case .pending: throw HelperFailure.approval
            default: throw HelperFailure.permissionUnknown
            }
        }
        if needsApproval || authorizing { model?.installation?.verifiedSystemService() }
        healthPending = nil
        proxyCheck?.cancel()
        connected = true
        clearFailure()
        service = String(localized: "已连接 · 协议 v\(HelperIdentity.version)", table: "Runtime")
        log("特权服务身份、协议与恢复状态核验通过")
    }

    // A local-only instance may have started before the service was installed.
    // Check first so an unavailable service cannot disrupt a working listener.
    func requireManagedService() async throws {
        do {
            try await client.verifyTUNInstallation(proxy: liveID)
        } catch {
            lastFailure = error as? HelperFailure
            connected = false
            warning = error.localizedDescription
            throw error
        }
    }

    // No request was sent when a previous cleanup won the admission race.
    // Preserve that distinction from an actual failed grant.
    struct PendingCleanup: Error {}
    func prepareTUN(_ id: UUID) async throws {
        var rejection: Error?
        await serialized { [self] in
            guard !uncertain else { rejection = PendingCleanup(); return }
            guard tun == nil else { return }
            notice = String(localized: "正在启动 TUN", table: "Runtime")
            if replacement == nil { warning = nil }
            do {
                try await client.tun(id, operation: .start)
                tun = .granted(id)
                connected = true
                if replacement == nil { lastFailure = nil }
            } catch {
                let failure = error as? HelperFailure
                lastFailure = failure
                connected = false
                warning = error.localizedDescription
                notice = String(localized: "TUN 启动失败", table: "Runtime")
                rejection = error
                if failure == .timeout || failure == .unavailable || failure == .tunRecovery {
                    tun = .releasing(id)
                }
            }
        }
        if let rejection {
            // A TUN stop may take 26s. Leave the proxy renewal queue free.
            if tun == .releasing(id) {
                if rejection as? HelperFailure == .tunRecovery { followTUNStop(id) }
                else { await stopTUN(id) }
            }
            throw rejection
        }
        guard tunID == id else { throw lastFailure ?? HelperFailure.busy }
    }

    func verifyTUN(_ id: UUID) async throws {
        guard id == tunID else { throw HelperFailure.expired }
        try await client.tun(id, operation: .renew)
        guard id == tunID else { throw HelperFailure.expired }
        tun = .verified(id)
        notice = String(localized: "TUN 已接管", table: "Runtime")
        service = String(localized: "已连接 · 协议 v\(HelperIdentity.tunVersion)", table: "Runtime")
    }

    func endTUN() async {
        guard let id = tunID else { return }
        tun = .releasing(id)
        await stopTUN(id)
    }

    private func stopTUN(_ id: UUID) async {
        notice = String(localized: "正在恢复 TUN 路由", table: "Runtime")
        do {
            // Only the supervisor can confirm recovery if the Core exited
            // before the controller returned its acknowledgement.
            try await client.tun(id, operation: .stop)
            tun = nil
            notice = String(localized: "未接管系统网络")
        } catch { followTUNStop(id) }
    }

    // Repeating stop for this grant is idempotent. The supervisor verifies
    // cleanup even if the first reply was lost. Never stop a newer grant.
    private func followTUNStop(_ id: UUID) {
        tun = .releasing(id)
        tunCheck?.cancel()
        tunCheck = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, tun == .releasing(id) else { return }
                do { try await client.tun(id, operation: .stop) }
                catch { continue }
                guard !Task.isCancelled, tun == .releasing(id) else { return }
                tun = nil
                if recordedFailure == .tunRecovery {
                    lastFailure = nil
                    warning = nil
                }
                connected = true
                if !proxyUncertain && liveID == nil { notice = String(localized: "未接管系统网络") }
                return
            }
        }
    }

    // A single worker follows the current proxy ID or an ID-less health
    // check. Never enqueue a heartbeat for a later lease.
    private func observeProxy() {
        proxyCheck?.cancel()
        proxyCheck = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self else { return }
                let id = liveID
                await serialized { [self] in
                    if healthPending != nil {
                        do {
                            try await checkHealth(client.health)
                            try await finishHealth(authorizing: false)
                        } catch {
                            followHealth(error as? HelperFailure ?? .service)
                        }
                    } else if case .releasing = proxy {
                        await confirmRelease()
                    } else if let id, id == liveID {
                        await renew(id)
                    }
                }
            }
        }
    }

    private func followHealth(_ failure: HelperFailure) {
        let first = healthPending == nil
        if failure == .recovery || failure == .tunRecovery { healthPending = failure }
        connected = false
        lastFailure = failure
        warning = failure.localizedDescription
        if first { observeProxy() }
    }

    func start(_ live: ProxySettings) async throws {
        let confirmation = Self.confirmation
        await serialized { [self] in
            guard !uncertain, !wantsProxy, liveID == nil, model?.power.stopping == false,
                  confirmation == nil || confirmation == replacement?.id else { return }
            if let replacement { dismiss(replacement) }
            verified = nil
            lastReclaim = nil
            log("请求开启系统代理")
            await apply(live, initial: true, confirming: confirmation)
        }
        if liveID != nil { return }
        if !uncertain, replacement != nil || lastFailure == .conflict { throw PowerSession.ProxyConflict() }
        throw lastFailure ?? HelperFailure.unavailable
    }

    func reconcile(_ live: ProxySettings, rollback: Bool = false, reclaimNow: Bool = false) async {
        await serialized { [self] in
            guard wantsProxy, !proxyUncertain, !reclaimNow || waitingForProxy else { return }
            await apply(live, rollback: rollback, manual: reclaimNow)
        }
    }

    private func plan(_ saved: AppSettings, live: ProxySettings, rollback: Bool) throws -> ProxyPlan {
        if let verified,
           ListenerPorts(live).differsFrom(ListenerPorts(saved.proxy)), rollback || verified.rollback == live {
            var previous = saved
            previous.proxy = live
            guard try ProxyPlan(settings: previous, live: live) == verified.plan else { throw ProxyPlan.Issue.listeners }
            self.verified?.rollback = live
            return verified.plan
        }
        verified?.rollback = nil
        return try ProxyPlan(settings: saved, live: live)
    }

    private func apply(_ live: ProxySettings, initial: Bool = false, rollback: Bool = false,
                       manual: Bool = false, confirming: UUID? = nil) async {
        guard let model, !model.power.stopping else { return }
        let saved = model.settings.runtimeSettings
        let revision = model.local?.status?.revision
        func current() -> Bool {
            let now = model.settings.runtimeSettings
            return !model.power.stopping && (initial || wantsProxy) && saved.systemProxy == now.systemProxy &&
                saved.proxy == now.proxy && saved.bypass == now.bypass && model.local?.status?.revision == revision &&
                model.local?.status?.listeners == live
        }
        guard current() else { return }
        let target: ProxyPlan
        do { target = try plan(saved, live: live, rollback: rollback) }
        catch {
            model.power.lostCapture()
            await detach()
            if !proxyUncertain { await fail(error) }
            return
        }
        if liveID != nil && verified?.plan == target { return }
        // Turning off network reapplication on a live, online lease establishes
        // a pin now. A retired lease cannot invent a missing original primary.
        if waitingForNetwork && !target.reapply {
            model.power.lostCapture()
            await detach()
            if !proxyUncertain { proxy = .idle }
            return
        }
        if liveID != nil {
            if verified?.plan.reapply == true && !target.reapply {
                // Bind the intent before releasing the lease. Retry a failed read
                // while the old lease is still valid, never pin a later network.
                let state: ProxyAvailability
                do { state = try await client.proxyAvailability(target) }
                catch { return }
                guard current() else { return }
                verified?.primary = state.primary
            }
            await detach()
            guard wait != nil, current() else { return }
        }
        guard !uncertain else { return }
        var wire = target
        var conflict = wait ?? newWait()
        var replace = false
        let policy = saved.systemProxy.conflictPolicy
        if !initial || !target.reapply {
            let state = try? await client.proxyAvailability(target)
            guard current(), !uncertain else { return }
            if !initial {
                let decision = ProxyDecision.available(state, policy: policy, external: conflict.external,
                    attempted: conflict.attempted, manual: manual, reapply: target.reapply,
                    original: verified?.primary)
                switch decision {
                case .end, .report:
                    endProxy()
                    if case .outsideScope = state { warning = HelperFailure.changed.localizedDescription }
                    return
                case .wait:
                    switch state {
                    case nil:
                        if conflict.issue != .inspection { log("无法读取系统代理设置，将自动重试。", error: true) }
                        conflict.issue = .inspection
                    case .offline: conflict.issue = .offline
                    case .online(_, true):
                        waitForOccupiedProxy(conflict)
                        return
                    case .online(_, false), .outsideScope: return
                    }
                    proxy = .waiting(conflict)
                    return
                case .replace:
                    replace = true
                    conflict.external = true
                case .acquire:
                    if conflict.external { conflict.issue = .checking }
                }
            }
            guard let primary = state?.primary else { await fail(HelperFailure.service); return }
            if !target.reapply { wire.requiredPrimary = primary }
        }

        notice = String(localized: "正在接管", table: "Runtime")
        log(target.services == nil ? "本地监听就绪，自动选择网络服务" : "本地监听就绪，核验指定网络服务")
        let request = UUID()
        var id = request
        proxy = .starting
        do {
            do {
                try await client.start(wire, session: id, confirming: confirming)
            } catch let failure as HelperFailure where replace && Replacement(failure, id: id) != nil {
                // The offer is bound to this plan. A policy change or stop
                // invalidates it before the second, mutating request.
                guard current(), !uncertain else {
                    waitForOccupiedProxy(conflict)
                    return
                }
                id = UUID()
                try await client.start(wire, session: id, confirming: request)
            }
        } catch {
            proxy = .idle
            let failure = error as? HelperFailure
            if let failure, failure == .timeout || failure == .unavailable || failure == .recovery {
                // The request may have reached the daemon. Confirm this ID,
                // including the second request of a replacement.
                if id != request { conflict.attempted = true }
                proxy = .releasing(id, initial ? .initial(failure) : .reapply(conflict))
                await confirmRelease()
            } else if failure == .tunRecovery || (!initial && failure == .busy) {
                if !initial { proxy = .waiting(conflict) }
                if failure == .tunRecovery { followHealth(.tunRecovery) }
            } else if !initial, failure == .expired {
                resume(after: .ended)
            } else if !initial, failure == .conflict || failure == .changed || Replacement(failure, id: id) != nil {
                if replace { conflict.attempted = true }
                if replace && failure != .changed {
                    if manual { conflict.issue = .replacement }
                    waitForOccupiedProxy(conflict)
                } else {
                    resume(after: .external, prior: conflict)
                }
            } else {
                replacement = Replacement(failure, id: id)
                await fail(error)
            }
            return
        }
        guard current(), !tunUncertain else {
            if replace { conflict.attempted = true }
            proxy = .releasing(id, .reapply(conflict))
            await confirmRelease()
            return
        }
        proxy = .live(id, .verified)
        connected = true
        if replace { lastReclaim = .now }
        verified = Verified(plan: target, primary: wire.requiredPrimary, rollback: verified?.rollback)
        observeProxy()
        model.installation?.verifiedSystemService()
        clearFailure()
        service = String(localized: "已连接 · 协议 v\(HelperIdentity.version)", table: "Runtime")
        notice = String(localized: "系统代理已接管", table: "Runtime")
        log("恢复快照已保存，代理配置已提交并通过读回核验")
    }

    func verify() async {
        let id = liveID
        guard id != nil || wait?.external == true else { return }
        await serialized { [self] in
            if let id {
                if liveID == id { await renew(id) }
            } else {
                await checkExternalChange()
            }
        }
    }

    private func checkExternalChange() async {
        guard wait?.external == true, wantsProxy, !uncertain, let local = model?.local,
              !local.applying, let live = local.status?.listeners else { return }
        await apply(live)
    }

    private func waitForOccupiedProxy(_ conflict: Wait) {
        guard wantsProxy, model?.power.stopping == false else { proxy = .idle; return }
        var next = conflict
        next.external = true
        if next.issue != .replacement { next.issue = .occupied }
        proxy = .waiting(next)
        if conflict.issue != .occupied && conflict.issue != .replacement {
            log("系统代理已被占用，等待释放")
            notify?()
        }
    }

    private func renew(_ id: UUID) async {
        // Stopping only TUN may take longer than the proxy lease.
        guard wantsProxy else { return }
        let status: Publication
        do { try await client.verify(session: id); status = .verified }
        catch HelperFailure.waitingForNetwork { status = .offline }
        catch let failure as HelperFailure where failure == .timeout || failure == .unavailable {
            if !proxyUncertain { notify?() }
            proxy = .live(id, .unconfirmed)
            lastFailure = failure
            warning = failure.localizedDescription
            return
        } catch {
            await detach(after: error as? HelperFailure ?? .service)
            return
        }
        if proxyUncertain {
            clearFailure()
            connected = true
            notice = String(localized: "系统代理已接管", table: "Runtime")
        }
        if proxy.publication != status { proxy = .live(id, status) }
    }

    private func endProxy() {
        proxy = .idle
        model?.power.lostCapture()
        notice = String(localized: "未接管系统网络")
    }

    private func fail(_ error: Error) async {
        endProxy()
        warning = error.localizedDescription
        service = await client.status
        notify?()
        lastFailure = error as? HelperFailure
        connected = replacement != nil || lastFailure == .conflict
        log("系统代理未通过核验", error: true)
        if !connected { notice = String(localized: "系统代理接管失败", table: "Runtime") }
    }

    private func detach(after cause: HelperFailure? = nil) async {
        guard let id = liveID else { return }
        notice = String(localized: "正在恢复系统代理", table: "Runtime")
        log("正在恢复原系统代理")
        proxyCheck?.cancel()
        proxy = .releasing(id, .lease(cause))
        await confirmRelease()
    }

    private func confirmRelease() async {
        guard case let .releasing(id, release) = proxy else { return }
        let following = proxyCheck?.isCancelled == false
        let outcome: ProxyRecoveryOutcome
        do { outcome = try await client.stop(session: id) }
        catch {
            lastFailure = error as? HelperFailure ?? .service
            warning = error.localizedDescription
            if !following {
                log("无法确认恢复结果，请检查系统代理残留", error: true)
                notify?()
                observeProxy()
            }
            return
        }
        proxyCheck?.cancel()
        proxy = .idle
        clearFailure()
        connected = true
        log("系统代理恢复完成")
        guard let model else { return }
        // Entering release invalidated the old lookup before the Helper wrote
        // the new path. A late notification for that same write is redundant.
        model.exitIP.invalidatePath(onlyIfChanged: true)
        switch release {
        case .initial(let failure):
            guard !model.power.stopping else { return }
            lastFailure = failure
            warning = String(localized: "未能开启系统代理，已确认撤销本次申请。请重试。", table: "Runtime")
            if !following { notify?() }
        case .lease(let cause):
            resume(after: outcome, cause: cause)
            // A deliberate suspension must leave the listeners free to stop.
            if cause != nil { await checkExternalChange() }
        case .reapply(let prior): resume(after: outcome, prior: prior)
        }
    }

    private func resume(after outcome: ProxyRecoveryOutcome, cause: HelperFailure? = nil, prior: Wait? = nil) {
        guard let model else { return }
        let wanted = wantsProxy
        let decision = ProxyDecision.released(outcome, cause: cause, wanted: wanted,
                                              policy: model.settings.settings.systemProxy.conflictPolicy)
        switch decision {
        case .end:
            endProxy()
            if wanted && !model.power.stopping { notify?() }
        case .report(let failure):
            endProxy()
            warning = failure.localizedDescription
            lastFailure = failure
            notify?()
        case .wait, .acquire, .replace:
            var next = prior ?? newWait()
            if decision == .wait {
                next.external = true
                next.issue = .checking
            }
            proxy = .waiting(next)
        }
    }

    func suspend() async {
        await serialized { [self] in await detach() }
    }

    @discardableResult
    func suspendForCoreStop() async -> Bool {
        await suspend()
        guard !proxyUncertain else { return false }
        if tunID != nil { await model?.power.releaseTUN?() }
        return true
    }

    func stopProxy() async {
        model?.power.lostCapture()
        await serialized { [self] in
            if wait != nil { endProxy() }
            await detach()
        }
    }

    func stop() async {
        if let replacement { dismiss(replacement) }
        await stopProxy()
        await endTUN()
    }
}
