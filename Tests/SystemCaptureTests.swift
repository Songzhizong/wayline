
import WaylineSystemProxy
import os

private actor IsolatedCaptureClient: CaptureClient {
    let status = "隔离测试"
    private(set) var registration: ServiceRegistration
    init(registration: ServiceRegistration = .eligible(UUID())) { self.registration = registration }
    var operations: [Int] = []
    nonisolated let network = OSAllocatedUnfairLock(initialState: 0)
    var changed = false
    var recovering = false
    func setRecovering(_ value: Bool) { recovering = value }
    var verifyFailure: HelperFailure?
    var stopFailure: HelperFailure?
    var tunStopFailure = false
    var tunStartFailure: HelperFailure?
    func failTUNStart(_ failure: HelperFailure?) { tunStartFailure = failure }
    func failTUNStop(_ enabled: Bool) { tunStopFailure = enabled }
    func interrupt(_ failure: HelperFailure?) { verifyFailure = failure }
    func failStop(_ failure: HelperFailure?) { stopFailure = failure }
    var healthFailure: HelperFailure?
    var tunOperations: [(UUID, TUNOperation)] = []
    func verifyTUNInstallation(proxy: UUID?) {}
    func tun(_ id: UUID, operation: TUNOperation) throws {
        tunOperations.append((id, operation))
        if operation == .start, let tunStartFailure { throw tunStartFailure }
        if operation == .stop, changed || tunStopFailure { throw HelperFailure.tunRecovery }
    }
    func failHealth(_ failure: HelperFailure?) { healthFailure = failure }
    func health() throws {
        if let healthFailure {
            if healthFailure == .changed { self.healthFailure = nil }
            throw healthFailure
        }
    }
    var maintenance: [String] = []
    var removalFailure: HelperFailure?
    var cancelInstall = false
    func setRemovalFailure(_ error: HelperFailure?) { removalFailure = error }
    func cancelNextInstall() { cancelInstall = true }
    func register() throws {
        maintenance.append("install")
        if cancelInstall { cancelInstall = false; throw CancellationError() }
        if healthFailure == .changed { try health() }
        healthFailure = nil
        if registration == .absent { registration = .eligible(UUID()) }
    }
    func activate() throws {
        maintenance.append("activate")
        if healthFailure == .changed { try health() }
        healthFailure = nil
    }
    func unregister() throws {
        maintenance.append("remove")
        if let removalFailure { throw removalFailure }
        healthFailure = .installation
    }
    var conflict: HelperFailure?
    private var confirmationFailure: HelperFailure?
    private var lostReply = false
    func rejectConfirmation(_ reason: HelperFailure?) { confirmationFailure = reason }
    func loseNextReply() { lostReply = true }
    var attempts: [(UUID, UUID?)] = []
    func simulateConflict(_ error: HelperFailure?) { conflict = error }
    private var current: UUID?
    private var paused = false
    private var pauseInspection = false
    private var reply: CheckedContinuation<Void, Never>?
    func pauseNextStart() { paused = true }
    func pauseNextInspection() { pauseInspection = true }
    func waitForReply() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while reply == nil {
            guard ContinuousClock.now < deadline else { throw HelperFailure.timeout }
            await Task.yield()
        }
    }
    func resumeReply() { reply?.resume(); reply = nil }

    func start(_ plan: ProxyPlan, session: UUID, confirming: UUID?) async throws {
        try plan.validate()
        attempts.append((session, confirming))
        if paused {
            paused = false
            await withCheckedContinuation { reply = $0 }
        }
        if let conflict, confirming == nil { throw conflict }
        if let confirmationFailure, confirming != nil { throw confirmationFailure }
        guard current == nil else { throw HelperFailure.busy }
        current = session
        changed = false
        operations.append(plan.http ?? -1)
        network.withLock { $0 = 1 }
        if lostReply { lostReply = false; throw HelperFailure.unavailable }
    }
    func stop(session: UUID) throws -> ProxyRecoveryOutcome {
        guard current == nil || current == session else { throw HelperFailure.busy }
        if let stopFailure, stopFailure != .expired { throw stopFailure }
        if recovering || conflict == .recovery { throw HelperFailure.recovery }
        current = nil
        operations.append(0)
        network.withLock { $0 = 0 }
        if stopFailure == .expired { return .ended }
        if changed { return .external }
        return .retry
    }
    func externalEdit() { changed = true }
    func releaseExternal(next: HelperFailure? = nil) { changed = false; conflict = next }
    var primary = "one"
    var inspectionFailed = false
    func inspect(_ name: String, failed: Bool = false) { primary = name; inspectionFailed = failed }
    func proxyAvailability(_ plan: ProxyPlan) async throws -> ProxyAvailability {
        if pauseInspection {
            pauseInspection = false
            await withCheckedContinuation { reply = $0 }
        }
        if inspectionFailed { throw HelperFailure.service }
        if offline { return .offline }
        return primary.isEmpty ? .outsideScope : .online(primary: primary, occupied: changed)
    }
    var offline = false
    func disconnect(_ value: Bool) { offline = value }
    func verify(session: UUID) throws {
        guard current == session else { throw HelperFailure.expired }
        if let verifyFailure { throw verifyFailure }
        if recovering { throw HelperFailure.recovery }
        if changed { throw HelperFailure.changed }
        if offline { throw HelperFailure.waitingForNetwork }
    }
}

private extension MenuSessionTests {
    static func serviceRequests() async throws {
        let client = IsolatedCaptureClient(registration: .absent)
        await client.failHealth(.installation)
        let capture = SystemCapture(client: client)
        var env = AppEnvironment.isolatedRuntime(capture: capture)
        env.runtime = RuntimeSession(bridge: MockBridge())
        env.portChecker = AppEnvironment.preview.portChecker
        let session = AppSession(environment: env)
        let model = session.overview, power = model.power
        let bar = WaylineMenu(session: session)
        guard let access = model.serviceAccess else { throw Failure("缺少服务授权入口") }
        var starts = [CaptureMode]()
        power.connectLocal {} stop: {}
        power.acquire = { starts.append(.system) }
        power.launchTUN = { starts.append(.tun) }
        power.release = {}
        power.releaseTUN = {}
        try await waitFor("未完成初始检查") { capture.lastFailure == .installation && !capture.managing }
        guard access.target == nil else { throw Failure("启动时意外弹出授权") }
        model.togglePower()
        try await waitFor("概览电源未请求系统代理授权") { access.showing && !access.busy }
        guard access.status.action == .install, access.target == .proxy(.system), power.phase == .stopped else {
            throw Failure("授权前启动代理或未选择系统代理")
        }
        access.cancel()
        access.dismissed()
        model.settings.startLocal()
        try await waitFor("本地代理依赖了服务授权") { power.phase == .localOnly }
        let started = power.started
        try bar.pressCapture(String(localized: "TUN 模式"))
        try await waitFor("菜单栏未请求 TUN 授权") { access.showing && !access.busy }
        model.systemProxyEnabled = true
        guard access.target == .proxy(.tun), await client.maintenance.isEmpty else { throw Failure("重复请求替换了操作") }
        await client.cancelNextInstall()
        access.check(.install)
        try await waitFor("取消授权未返回安装提示") { access.showing && !access.busy }
        guard power.phase == .localOnly, power.started == started, starts.isEmpty else { throw Failure("取消授权影响已有代理") }
        access.check(.install)
        try await waitFor("服务授权未完成") { !access.showing && !access.busy }
        access.dismissed()
        try await waitFor("未继续开启 TUN") { power.usingTUN }
        model.systemProxyEnabled = true
        try await waitFor("服务已就绪时未直接开启系统代理") { power.bothActive }
        guard starts == [.tun, .system], !access.showing, await client.maintenance == ["install", "install"] else {
            throw Failure("操作重复执行或重复授权")
        }
        power.stop()
        await power.waitUntilStopped()
        for (state, error, expected): (ServiceRegistration, HelperFailure, ServiceCardStatus.Action) in [
            (.incomplete, .incomplete, .diagnose), (.pending(UUID()), .approval, .settings),
            (.eligible(UUID()), .version, .reinstall), (.eligible(UUID()), .publication, .activate),
            (.eligible(UUID()), .unavailable, .activate)
        ] {
            let service = IsolatedCaptureClient(registration: state)
            await service.failHealth(error)
            env.capture = SystemCapture(client: service)
            let other = AppSession(environment: env)
            guard let request = other.overview.serviceAccess else { throw Failure("缺少检查服务入口") }
            try await waitFor("未核验服务状态") { request.capture.lastFailure == error && !request.busy }
            other.overview.systemProxyEnabled = true
            try await waitFor("未显示服务操作") { request.showing && !request.busy }
            guard request.action == expected, await service.maintenance.isEmpty else {
                throw Failure("服务异常被当成未安装")
            }
            if expected == .activate || expected == .reinstall {
                let otherPower = other.overview.power
                otherPower.connectLocal {} stop: {}
                otherPower.acquire = {}
                otherPower.release = {}
                request.check(expected)
                try await waitFor("服务修复后未结束授权") { !request.showing && !request.busy }
                request.dismissed()
                try await waitFor("修复后未继续开启系统代理") { otherPower.usingSystem }
                let operations = expected == .activate ? ["activate"] : ["remove", "install"]
                guard await service.maintenance == operations else { throw Failure("未按服务状态执行修复") }
                otherPower.stop()
                await otherPower.waitUntilStopped()
            } else {
                request.cancel()
                request.dismissed()
            }
        }
    }

    static func serviceCardStates() async throws {
        let client = IsolatedCaptureClient()
        let capture = SystemCapture(client: client)
        let id = UUID()
        for (registration, error, action): (ServiceRegistration, HelperFailure?, ServiceCardStatus.Action) in [
            (.absent, .installation, .install), (.pending(id), .approval, .settings),
            (.incomplete, .incomplete, .diagnose), (.eligible(id), .version, .reinstall),
            (.eligible(id), .incompatibleProtocol, .diagnose), (.eligible(id), .identity, .diagnose),
            (.eligible(id), .publication, .activate), (.eligible(id), .unavailable, .retry),
            (.eligible(id), .timeout, .retry), (.unconfirmed(id), nil, .retry),
            (.eligible(id), nil, .check), (.eligible(id), .recovery, .diagnose)
        ] {
            await client.failHealth(error)
            await capture.manage(.check)
            let status = ServiceCardStatus.resolve(capture, registration: registration, stopping: false)
            guard status.action == action else { throw Failure("系统服务操作不匹配：\(status.title)") }
        }
        let recovery = ServiceCardStatus.resolve(capture, registration: .pending(id), stopping: false)
        guard recovery.tone == .error, recovery.action == .diagnose,
              ServiceCardStatus.resolve(nil, registration: nil, stopping: false).action == nil else {
            throw Failure("恢复警告被权限状态覆盖，或隔离界面意外开放服务操作")
        }

        try await tunMenuControls()
        try await tunConfigurationBurst()

        let tunClient = IsolatedCaptureClient()
        let tunCapture = SystemCapture(client: tunClient)
        try await tunCapture.prepareTUN(id)
        guard !tunCapture.hasLease else { throw Failure("内核未就绪就显示 TUN 已生效") }
        do {
            try await tunCapture.verifyTUN(UUID())
            throw Failure("接受了错误的 TUN 会话")
        } catch HelperFailure.expired {}
        try await tunCapture.verifyTUN(id)
        guard tunCapture.tunActive, tunCapture.hasLease else { throw Failure("未发布已核验的会话") }
        await tunCapture.stop()
        guard !tunCapture.hasLease, !tunCapture.uncertain, await tunClient.operations.isEmpty,
              await tunClient.tunOperations.map({ $0.1 }) == [.start, .renew, .stop] else {
            throw Failure("TUN 未独立启停")
        }
        let another = UUID()
        try await tunCapture.prepareTUN(another)
        try await tunCapture.verifyTUN(another)
        await tunClient.externalEdit()
        await tunCapture.stop()
        guard tunCapture.uncertain, !tunCapture.hasLease else { throw Failure("恢复失败未提示") }

        let repairClient = IsolatedCaptureClient()
        let repair = SystemCapture(client: repairClient)
        await repairClient.failHealth(.version)
        await repair.manage(.check)
        await repairClient.setRemovalFailure(.incompatibleProtocol)
        await repair.manage(.reinstall)
        guard await repairClient.maintenance == ["remove"], !repair.canReinstall,
              repair.lastFailure == .incompatibleProtocol else { throw Failure("旧服务无法移除时仍继续安装") }

        await repairClient.setRemovalFailure(nil)
        await repair.manage(.check)
        await repairClient.cancelNextInstall()
        await repair.manage(.reinstall)
        guard !repair.connected, !repair.canReinstall, repair.warning != nil,
              await repairClient.maintenance == ["remove", "remove", "install"] else {
            throw Failure("移除后取消授权，仍显示旧服务可重装")
        }
        await repair.manage(.register)
        guard repair.connected else { throw Failure("取消后无法继续安装服务") }

        await repairClient.failHealth(.version)
        await repair.manage(.check)
        await repair.manage(.reinstall)
        guard repair.connected, !repair.canReinstall,
              await repairClient.maintenance.suffix(2) == ["remove", "install"] else {
            throw Failure("重装服务没有完成移除、安装和连接检查")
        }
        await repairClient.failHealth(.version)
        await repair.manage(.check)
        let previous = await repairClient.maintenance
        await repairClient.failHealth(nil)
        await repair.manage(.reinstall)
        guard repair.connected, await repairClient.maintenance == previous else {
            throw Failure("服务已经恢复后仍触发重装")
        }
    }

    static func networkRecovery() async throws {
        try await recoveryBoundaries()
        try await leaseRecovery()
        try await pendingProxyChanges()
        // On launch there is no grant or proxy session to poll. The daemon
        // verifies TUN first and only then exposes pending proxy cleanup.
        let idleClient = IsolatedCaptureClient()
        let idle = SystemCapture(client: idleClient)
        for action in [SystemCapture.Action.check, .register, .activate] {
            await idleClient.failHealth(.changed)
            await idle.manage(action)
            guard idle.connected, idle.warning == nil, idle.lastFailure == nil else {
                throw Failure("首次核验已保留外部修改却遗留错误")
            }
        }
        guard await idleClient.maintenance == ["install", "activate"] else {
            throw Failure("复核时重复执行服务管理操作")
        }
        let grant = UUID()
        await idleClient.failTUNStart(.timeout)
        do {
            try await idle.prepareTUN(grant)
            throw Failure("超时的 TUN 授权被视为成功")
        } catch HelperFailure.timeout {}
        let requests = await idleClient.tunOperations
        guard requests.map({ $0.1 }) == [.start, .stop], requests.allSatisfy({ $0.0 == grant }),
              !idle.tunUncertain, !idle.hasLease else { throw Failure("未核销超时的 TUN 申请") }
        await idleClient.failHealth(.tunRecovery)
        await idle.manage(.check)
        guard idle.tunUncertain, !idle.proxyUncertain else { throw Failure("启动时误报代理残留") }
        await idleClient.failHealth(.recovery)
        try await waitFor("启动检查未转入代理恢复") { !idle.tunUncertain && idle.proxyUncertain }
        await idleClient.failHealth(nil)
        try await waitFor("启动检查遗留恢复警告") {
            idle.connected && !idle.uncertain && idle.warning == nil && idle.lastFailure == nil
        }

        let client = IsolatedCaptureClient()
        let capture = SystemCapture(client: client)
        var environment = AppEnvironment.isolatedRuntime(capture: capture)
        let probe = BurstRuntime(RuntimeSession(bridge: MockBridge()))
        environment.runtime = probe
        environment.portChecker = AppEnvironment.preview.portChecker
        let session = AppSession(environment: environment)
        let model = session.overview
        let menu = WaylineMenu(session: session)
        guard let local = model.local else { throw Failure("缺少测试内核") }
        defer { LocalProxy.testConnected = false; model.power.stop() }
        model.power.launchTUN = {
            let id = UUID()
            try await capture.prepareTUN(id)
            try await capture.verifyTUN(id)
        }
        try await waitFor("重连测试配置未就绪") {
            model.effective != nil && model.isCurrent(model.generation, store: session.subscriptions)
        }
        await client.simulateConflict(.matchingProxy)
        model.systemProxyEnabled = true
        try await waitFor("接管冲突未保留本地代理") { model.power.phase == .localOnly && capture.replacement != nil }
        guard let cancelled = capture.replacement, let original = local.status?.session,
              !model.systemProxyEnabled, await client.operations.isEmpty else { throw Failure("未确认就改变了系统代理") }
        capture.dismiss(cancelled)
        capture.confirm(cancelled)
        guard capture.warning == nil, model.power.phase == .localOnly else { throw Failure("取消后仍接受了旧确认") }
        model.systemProxyEnabled = true
        try await waitFor("未能再次请求接管") { model.power.phase == .localOnly && capture.replacement != nil }
        guard let current = capture.replacement, current.id != cancelled.id else { throw Failure("重复使用了旧请求") }
        await client.simulateConflict(nil)
        try menu.invoke(current.action)
        try await waitFor("系统代理未就绪") { model.systemProxyEnabled && model.canToggle(.tun) }
        let attempts = await client.attempts
        guard attempts.count == 3, attempts[0].1 == nil, attempts[1].1 == nil, attempts[2].1 == current.id,
              local.status?.session == original, capture.warning == nil, capture.replacement == nil else {
            throw Failure("确认未绑定到本次接管，或重启了本地代理")
        }
        model.tunEnabled = true
        try await waitFor("双开未就绪") { model.power.bothActive && capture.tunActive }
        let revision = local.status?.revision
        await client.disconnect(true)
        await capture.verify()
        await local.testInterruptNetwork()
        guard model.systemProxyEnabled, model.tunEnabled, model.waitingForNetwork,
              model.runtimeStatus.tone == .warning, model.exitLookupPath == nil,
              !capture.tunActive, capture.warning == nil, session.dns.protection == .waitingForTUN else {
            throw Failure("离线期间未保留双开意图，或仍在显示接管成功")
        }
        menu.trackDNSMenu(true)
        try menu.checkDNS(.off, enabled: false, detail: String(localized: "等待网络连接", table: "Runtime"))
        menu.trackDNSMenu(false)
        await client.disconnect(false)
        await capture.verify()
        LocalProxy.testConnected = true
        try await waitFor("重新联网后未自动恢复双开") { !model.waitingForNetwork && capture.tunActive }
        let grants = await client.tunOperations
        guard local.status?.revision == revision, probe.stops == 0, model.power.bothActive,
              await client.operations.count == 1, grants.map({ $0.1 }) == [.start, .renew, .stop, .start, .renew],
              grants[0].0 != grants[3].0 else { throw Failure("自动恢复替换了内核、重写了代理或复用了旧授权") }
        let listeners = model.settings.settings.proxy
        // An external write can turn every proxy off. Pause the first read
        // after retirement so even a transient conflict notice is observable.
        var alerts = 0
        let previousNotify = capture.notify
        capture.notify = { alerts += 1 }
        let beforeClear = await client.attempts.count
        await client.interrupt(.changed)
        await client.pauseNextInspection()
        let cleared = Task { await capture.verify() }
        try await client.waitForReply()
        let checking = !capture.waitingForProxy && !capture.recoveryNeedsAttention &&
            capture.acquiring && model.runtimeStatus.tone == .progress
        await client.interrupt(nil)
        await client.resumeReply()
        await cleared.value
        guard checking, alerts == 0, !capture.waitingForProxy, !capture.acquiring, capture.warning == nil,
              await client.attempts.count == beforeClear + 1, capture.tunActive,
              await client.tunOperations.count == grants.count, local.status?.session == original else {
            throw Failure("外部关闭代理后未在本轮静默恢复，或干扰了 TUN")
        }
        await client.externalEdit()
        await capture.verify()
        await capture.verify()
        guard alerts == 1, capture.waitingForProxy, model.runtimeStatus.tone == .warning,
              capture.waitingMessage == String(localized: "系统代理释放后将自动恢复。", table: "Runtime"),
              await client.attempts.count == beforeClear + 1 else { throw Failure("占用提醒重复或覆盖了外部代理") }
        await client.releaseExternal()
        await capture.verify()
        guard alerts == 1, !capture.waitingForProxy, await client.attempts.count == beforeClear + 2 else {
            throw Failure("外部代理释放通知未立即恢复")
        }
        capture.notify = previousNotify
        print("PASS immediate proxy recovery, occupied warning and TUN continuity")
        for failure in [HelperFailure.timeout, .unavailable] {
            let count = await client.attempts.count
            let writes = await client.operations.count
            await client.interrupt(failure)
            await capture.verify()
            await capture.reconcile(listeners)
            guard capture.proxyUncertain, capture.hasLease, model.power.bothActive else {
                throw Failure("通信中断丢失原会话")
            }
            await client.interrupt(nil)
            await capture.verify()
            guard !capture.uncertain, capture.warning == nil, capture.hasLease,
                  await client.operations.count == writes, await client.attempts.count == count else { throw Failure("通信恢复后重复接管或遗留错误") }
        }
        for failure in [HelperFailure.busy, .conflict] {
            let starts = await client.attempts.count
            if failure == .conflict { await client.externalEdit() }
            await client.interrupt(failure)
            await capture.verify()
            await client.interrupt(nil)
            if failure == .conflict {
                let count = await client.attempts.count
                await capture.reconcile(listeners)
                guard capture.waitingForProxy, await client.attempts.count == count else {
                    throw Failure("换网冲突时覆盖外部设置")
                }
                await client.releaseExternal()
            }
            await capture.reconcile(listeners)
            guard await client.attempts.count == starts + 1, !capture.waitingForProxy, model.power.bothActive, capture.warning == nil else {
                throw Failure("临时锁忙或换网冲突后未恢复")
            }
        }
        // Reproduce a delayed recovery followed by a confirmed external edit.
        await client.externalEdit()
        await client.setRecovering(true)
        await capture.verify()
        let beforeRecovery = await client.attempts.count
        await capture.reconcile(model.settings.settings.proxy)
        guard capture.uncertain, capture.warning != nil, capture.lastFailure == .recovery,
              model.power.bothActive, capture.tunActive, model.runtimeStatus.tone == .warning,
              await client.attempts.count == beforeRecovery else { throw Failure("恢复未核实就重新接管或丢失双开意愿") }
        await client.setRecovering(false)
        try await waitFor("Helper 恢复后未自动清除错误") { capture.waitingForProxy && !capture.uncertain }
        guard capture.warning == nil, capture.lastFailure == nil, await client.attempts.count == beforeRecovery,
              capture.tunActive, model.power.bothActive else {
            throw Failure("外部代理修改干扰了 TUN")
        }
        await client.releaseExternal()
        await capture.reconcile(model.settings.settings.proxy)
        guard !capture.waitingForProxy, capture.tunActive, await client.tunOperations.count == grants.count else {
            throw Failure("恢复系统代理时重启了 TUN")
        }
        LocalProxy.testConnected = false
        await client.setRecovering(true)
        await capture.verify()
        await client.failTUNStop(true)
        await local.testInterruptNetwork()
        guard capture.proxyUncertain, capture.tunUncertain, model.power.waitingForTUN,
              model.power.bothActive else { throw Failure("并发恢复丢失接管意图") }
        await client.setRecovering(false)
        try await waitFor("代理恢复误清 TUN 错误或被阻塞") {
            !capture.proxyUncertain && capture.tunUncertain && capture.waitingForProxy && capture.warning != nil
        }
        await client.failTUNStop(false)
        LocalProxy.testConnected = true
        try await waitFor("并发恢复未重新双开") {
            capture.tunActive && !capture.waitingForProxy && !capture.acquiring && !capture.uncertain && model.power.bothActive
                && !model.waitingForNetwork && model.canToggle(.tun) && capture.warning == nil
        }
        LocalProxy.testConnected = false
        await local.testInterruptNetwork()
        try menu.pressCapture(String(localized: "TUN 模式"))
        await model.power.waitUntilStopped()
        guard !model.tunEnabled, !model.waitingForNetwork, model.systemProxyEnabled else {
            throw Failure("等待期间关闭 TUN 干扰了系统代理")
        }
        await client.disconnect(true)
        await capture.verify()
        await client.externalEdit()
        await capture.verify()
        guard model.systemProxyEnabled, model.waitingForNetwork, capture.waitingForProxy,
              capture.waitingMessage == String(localized: "系统代理等待网络", table: "Runtime"),
              capture.connected, !capture.hasLease, capture.warning == nil, capture.lastFailure == nil,
              model.settings.errorMessage == nil else { throw Failure("外部修改被误报为服务故障") }
        await client.disconnect(false)
        guard let live = local.status?.listeners else { throw Failure("本地监听已丢失") }
        await client.inspect("one", failed: true)
        await capture.reconcile(live)
        guard capture.waitingForProxy, capture.waitingMessage == String(localized: "无法读取系统代理设置，将自动重试。", table: "Runtime") else {
            throw Failure("检查失败仍显示普通等待")
        }
        await client.inspect("one")
        await client.simulateConflict(.conflict)
        await capture.reclaim()
        guard capture.waitingForProxy, capture.waitingMessage == String(localized: "无法替换当前代理，请先关闭其他代理。", table: "Runtime") else {
            throw Failure("手动接管失败缺少反馈")
        }
        let attemptsBefore = await client.attempts.count
        await capture.reconcile(live)
        guard await client.attempts.count == attemptsBefore else { throw Failure("默认策略争抢代理") }
        await client.releaseExternal()
        try await waitFor("代理释放后未自动恢复") { capture.hasLease && !capture.waitingForProxy }
        guard capture.warning == nil, local.status?.session == original else { throw Failure("恢复留下警告或重启内核") }

        model.settings.update { $0.systemProxy.conflictPolicy = .maintain }
        await client.externalEdit()
        await client.simulateConflict(.otherProxy)
        await capture.verify()
        await capture.reconcile(live)
        let retries = await client.attempts
        guard capture.hasLease, retries.last?.1 == retries.dropLast().last?.0 else { throw Failure("未确认本次本机代理替换") }
        await client.externalEdit()
        await capture.verify()
        await capture.reconcile(live)
        guard capture.waitingForProxy, await client.attempts.count == retries.count else { throw Failure("持续争抢未暂停") }
        try await waitFor("无法立即接管") { model.canToggle(.system) }
        await capture.reclaim()
        guard capture.hasLease, !capture.waitingForProxy else { throw Failure("手动接管无效") }
        await client.externalEdit()
        await capture.verify()
        let manualAttempts = await client.attempts.count
        try await waitFor("无法停止等待") { model.canToggle(.system) }
        model.systemProxyEnabled = false
        await model.power.waitUntilStopped()
        await client.releaseExternal()
        await capture.reconcile(live)
        guard !capture.hasLease, !capture.waitingForProxy, !model.systemProxyEnabled,
              await client.attempts.count == manualAttempts else { throw Failure("手动停止后仍恢复") }

        for policy in [SystemProxySettings.ConflictPolicy.relinquish, .resume] {
            model.settings.update { $0.systemProxy.conflictPolicy = policy }
            try await waitFor("不能重新开启系统代理") { model.canToggle(.system) }
            model.systemProxyEnabled = true
            try await waitFor("重新开启失败") { capture.hasLease && model.power.usingSystem }
            await client.externalEdit()
            await capture.verify()
            await client.releaseExternal(next: policy == .relinquish ? nil : .recovery)
            if policy == .relinquish {
                await capture.reconcile(live)
                guard !capture.hasLease, !capture.waitingForProxy, capture.connected, capture.warning == nil,
                      !model.systemProxyEnabled else { throw Failure("停止接管策略仍在等待或误报服务故障") }
            } else {
                await capture.reconcile(live)
                guard capture.uncertain, capture.lastFailure == .recovery, capture.warning != nil,
                      !capture.waitingForProxy else { throw Failure("真实恢复失败被当作普通冲突") }
                await client.simulateConflict(nil)
                try await waitFor("恢复成功后没有自动接管") { capture.hasLease && !capture.uncertain }
                guard capture.warning == nil, capture.lastFailure == nil, model.systemProxyEnabled else {
                    throw Failure("恢复后仍有错误")
                }
                await client.setRecovering(true)
                await capture.verify()
                let attempts = await client.attempts.count
                try await waitFor("恢复期间无法手动关闭") { model.canToggle(.system) }
                model.systemProxyEnabled = false
                await model.power.waitUntilStopped()
                await client.setRecovering(false)
                try await waitFor("手动关闭后错误未清除") { !capture.uncertain && capture.warning == nil }
                await capture.reconcile(live)
                guard !model.systemProxyEnabled, !capture.hasLease, await client.attempts.count == attempts else {
                    throw Failure("恢复成功覆盖了用户的停止操作")
                }
            }
        }

        for delayed in [false, true] {
            try await waitFor("不能开启到期测试") { model.canToggle(.system) }
            model.systemProxyEnabled = true
            try await waitFor("到期测试未就绪") { capture.hasLease && model.power.usingSystem }
            let count = await client.attempts.count
            await client.interrupt(delayed ? .recovery : .expired)
            await client.failStop(delayed ? .recovery : .expired)
            await capture.verify()
            await client.interrupt(nil)
            if delayed {
                guard capture.proxyUncertain, model.systemProxyEnabled else { throw Failure("心跳提前认定已恢复") }
                await client.failStop(.expired)
            }
            try await waitFor("原租约到期后仍等待重试") { !capture.uncertain && !model.systemProxyEnabled }
            await client.failStop(nil)
            await capture.reconcile(live)
            guard capture.warning == nil, !capture.hasLease, await client.attempts.count == count else {
                throw Failure("原租约结束后错误重连")
            }
        }
        try await waitFor("不能开启停止超时测试") { model.canToggle(.system) }
        model.systemProxyEnabled = true
        try await waitFor("停止超时测试未就绪") { capture.hasLease && model.canToggle(.system) }
        await client.failStop(.timeout)
        model.systemProxyEnabled = false
        await model.power.waitUntilStopped()
        guard capture.proxyUncertain else { throw Failure("停止超时误报恢复完成") }
        await client.failStop(nil)
        try await waitFor("停止确认后遗留错误") { !capture.uncertain && capture.warning == nil }
        await capture.reconcile(live)
        guard !model.systemProxyEnabled, !capture.hasLease else { throw Failure("停止超时后重启代理") }

        model.settings.update { $0.systemProxy.reapplyOnChange = false }
        for event in ["pause", "same", "expired", "delayed", "offline", "switch", "edit", "scope",
                      "permission", "identity", "tun", "cancelTUN"] {
            await client.inspect("one")
            try await waitFor("组合场景无法启动 " + event) { model.canToggle(.system) }
            model.systemProxyEnabled = true
            try await waitFor("组合场景未就绪 " + event) { capture.hasLease && model.power.usingSystem && model.canToggle(.system) }
            let count = await client.attempts.count
            switch event {
            case "pause", "same":
                if event == "pause" {
                    await client.failStop(.recovery)
                    await capture.suspendForCoreStop()
                    await client.failStop(nil)
                    try await waitFor("主动暂停清理后没有继续") { !capture.uncertain }
                } else {
                    await client.interrupt(.busy)
                    await capture.verify()
                    await client.interrupt(nil)
                }
                await capture.reconcile(live)
                guard capture.hasLease, await client.attempts.count == count + 1 else {
                    throw Failure("未换网时错误取消接管 " + event)
                }
                model.systemProxyEnabled = false
                await model.power.waitUntilStopped()
                continue
            case "expired", "delayed":
                await client.failStop(event == "expired" ? .expired : .recovery)
                await capture.suspendForCoreStop()
                if event == "delayed" {
                    guard capture.proxyUncertain else { throw Failure("清理未完成时提前重连") }
                    await client.failStop(.expired)
                }
                try await waitFor("暂停丢失结束原因") { !capture.uncertain && !model.systemProxyEnabled }
                await client.failStop(nil)
            case "permission", "identity":
                let rejection: HelperFailure = event == "permission" ? .approval : .identity
                await client.failStop(rejection)
                model.systemProxyEnabled = false
                await model.power.waitUntilStopped()
                guard capture.proxyUncertain, capture.needsApproval == (rejection == .approval), capture.lastFailure == rejection else {
                    throw Failure("停止被拒绝后误报恢复完成")
                }
                await client.failStop(nil)
                try await waitFor("授权恢复后未清除警告") { !capture.uncertain && !capture.needsApproval && capture.warning == nil }
            case "tun", "cancelTUN":
                await client.externalEdit()
                await capture.verify()
                await client.failHealth(.tunRecovery)
                await client.releaseExternal(next: .tunRecovery)
                await capture.reconcile(live)
                guard capture.tunUncertain, model.systemProxyEnabled else { throw Failure("TUN 清理中丢失代理意愿") }
                if event == "cancelTUN" {
                    model.systemProxyEnabled = false
                    await model.power.waitUntilStopped()
                }
                await client.simulateConflict(nil)
                await client.failHealth(nil)
                try await waitFor("TUN 清理后未重新核验") { !capture.uncertain && capture.warning == nil }
                await capture.reconcile(live)
                guard capture.hasLease == (event == "tun"), await client.attempts.count == count + (event == "tun" ? 2 : 1) else {
                    throw Failure("TUN 清理结果覆盖用户选择")
                }
                model.systemProxyEnabled = false
                await model.power.waitUntilStopped()
                continue
            default:
                // The network must already have changed when the heartbeat
                // retires the lease. Live Core samples can retry immediately.
                if event == "offline" { await client.disconnect(true) }
                else { await client.inspect(event == "scope" ? "" : "two") }
                await client.interrupt(event == "edit" ? .changed : .busy)
                await capture.verify()
                await client.interrupt(nil)
                await capture.reconcile(live)
                await client.disconnect(false)
            }
            await capture.reconcile(live)
            guard !model.systemProxyEnabled, !capture.hasLease, !capture.waitingForProxy,
                  await client.attempts.count == count else { throw Failure("错误重连 " + event) }
        }
    }

    static func tunConfigurationBurst() async throws {
        let client = IsolatedCaptureClient()
        let capture = SystemCapture(client: client)
        var environment = AppEnvironment.isolatedRuntime(capture: capture)
        let probe = BurstRuntime(RuntimeSession(bridge: MockBridge()))
        environment.runtime = probe
        environment.portChecker = AppEnvironment.preview.portChecker
        let session = AppSession(environment: environment)
        let model = session.overview
        model.power.launchTUN = {
            let id = UUID()
            try await capture.prepareTUN(id)
            try await capture.verifyTUN(id)
        }
        model.settings.update { $0.proxy.keepRunningWhenDisabled = false }
        try await waitFor("双开测试配置未就绪") {
            model.effective != nil && model.isCurrent(model.generation, store: session.subscriptions)
        }
        model.systemProxyEnabled = true
        try await waitFor("模拟系统代理未就绪") { model.systemProxyEnabled && model.canToggle(.tun) }
        model.tunEnabled = true
        try await waitFor("模拟 TUN 未就绪") { model.tunEnabled && capture.tunActive }
        guard let local = model.local else { throw Failure("缺少测试内核") }
        local.testTUNSampleRecovery()
        let installed = probe.installs
        probe.boundary = .beforeInstall
        defer { probe.resume(); model.power.stop() }
        model.settings.update { $0.kernel.tcpConcurrent.toggle() }
        try await waitFor("首次配置未到达安装前检查") { probe.release != nil }
        let generation = model.generation
        let preserved = capture.tunActive
        model.settings.update { $0.kernel.unifiedDelay.toggle() }
        try await waitFor("第二次配置未取代第一次") { model.generation != generation }
        probe.resume()
        try await waitFor("最终配置未应用") { probe.installs > installed && model.local?.applying == false }
        let operations = await client.tunOperations
        guard preserved, model.power.bothActive, capture.tunActive, probe.installs == installed + 1,
              operations.map({ $0.1 }) == [.start, .renew], await client.operations.count == 1 else {
            throw Failure("未替换内核的配置更新不应切换 TUN 或系统代理")
        }

        // The mock bridge has no real process. Exercise the production
        // listener-stop callback inside a forced replacement.
        probe.boundary = .afterInstall
        model.power.restart()
        try await waitFor("重启未进入替换流程") { probe.release != nil }
        await capture.suspendForCoreStop()
        guard !capture.hasLease else { throw Failure("替换前未撤销依赖旧进程的接管") }
        probe.resume()
        try await waitFor("重启后未重新接管") { capture.tunActive && model.local?.applying == false }
        let replacement = await client.tunOperations
        guard model.power.bothActive,
              replacement.map({ $0.1 }) == [.start, .renew, .stop, .start, .renew],
              replacement[0].0 != replacement[3].0, await client.operations.count == 3 else {
            throw Failure("内核重启未保留双开意图或复用了旧会话")
        }

        // A delayed TUN stop blocks admission, not the remount intent. No
        // uplink event is needed when replacing the Core on the same network.
        await client.failTUNStop(true)
        probe.boundary = .afterInstall
        model.power.restart()
        try await waitFor("未到达延迟撤销边界") { probe.release != nil }
        await capture.suspendForCoreStop()
        probe.resume()
        try await waitFor("双开重启误丢 TUN 目标") {
            capture.tunUncertain && model.power.tunWait == .remount && model.power.bothActive
        }
        await client.failTUNStop(false)
        try await waitFor("延迟清理未恢复双开") {
            !capture.uncertain && capture.tunActive && model.power.bothActive && !model.power.waitingForTUN && !capture.waitingForProxy
        }

        // The new graph is already committed when a replacement listener
        // is mounted. A failed remount must not be reported as a rollback.
        let activate = model.power.launchTUN
        model.power.launchTUN = { throw HelperFailure.tunConflict }
        probe.boundary = .afterInstall
        model.power.restart()
        try await waitFor("未进入重新挂载失败测试") { probe.release != nil }
        await capture.suspendForCoreStop()
        let committed = await probe.status
        probe.resume()
        try await waitFor("重新挂载失败未结束") { model.local?.applying == false }
        guard let committed, model.local?.status?.revision == committed.revision, model.local?.measurementReady == true,
              model.local?.message?.contains("配置已生效") == true, model.power.usingSystem,
              !model.power.usingTUN, !capture.tunActive else {
            throw Failure("重新挂载失败不应回退已生效的配置或停止系统代理")
        }
        model.power.launchTUN = activate
        model.tunEnabled = true
        try await waitFor("重新挂载失败后无法再次开启") { capture.tunActive && model.power.bothActive }

        // An explicit stop during the next update must win over remount.
        probe.boundary = .beforeInstall
        model.settings.update { $0.kernel.tcpConcurrent.toggle() }
        try await waitFor("停止测试未到达安装前检查") { probe.release != nil }
        model.power.stop()
        probe.resume()
        await model.power.waitUntilStopped()
        guard !capture.hasLease, model.power.phase == .stopped,
              await client.tunOperations.map({ $0.1 }) == [.start, .renew, .stop, .start, .renew, .stop, .stop,
                                                           .start, .renew, .stop, .start, .renew, .stop] else {
            throw Failure("停止后错误恢复了 TUN")
        }
    }

    static func tunMenuControls() async throws {
        let client = IsolatedCaptureClient()
        let capture = SystemCapture(client: client)
        var environment = AppEnvironment.isolatedRuntime(capture: capture)
        environment.runtime = RuntimeSession(bridge: MockBridge())
        environment.portChecker = AppEnvironment.preview.portChecker
        let session = AppSession(environment: environment)
        let model = session.overview
        let menu = WaylineMenu(session: session)
        model.settings.update { $0.proxy.keepRunningWhenDisabled = false }
        let proxy = model.settings.settings.proxy
        model.power.launchTUN = {
            let id = UUID()
            try await capture.prepareTUN(id)
            try await capture.verifyTUN(id)
        }
        // Both modes use a real RuntimeStatus from the isolated bridge.
        try await waitFor("TUN 菜单测试配置未就绪") {
            model.effective != nil && model.isCurrent(model.generation, store: session.subscriptions)
        }
        model.settings.startLocal()
        try await waitFor("隔离监听未就绪") { model.power.phase == .localOnly && model.local?.status != nil }
        try menu.pressCapture("TUN 模式")
        try await waitFor("菜单未独立启动 TUN") { model.power.usingTUN && model.tunEnabled }
        guard !model.systemProxyEnabled, model.canToggle(.system), model.canToggle(.tun),
              capture.tunActive, model.runtimeNotice == capture.notice else {
            throw Failure("TUN 运行状态未同步")
        }
        model.systemProxyEnabled = true
        try await waitFor("系统代理未与 TUN 同时开启") { model.systemProxyEnabled && model.tunEnabled }
        // A TUN-only revoke can last longer than the proxy lease.
        let release = model.power.releaseTUN
        var renewed = false
        model.power.releaseTUN = {
            await client.disconnect(true)
            await capture.verify()
            renewed = capture.waitingForNetwork
            await client.disconnect(false)
            await capture.verify()
            await release?()
        }
        model.tunEnabled = false
        await model.power.waitUntilStopped()
        guard renewed, model.systemProxyEnabled, !capture.waitingForNetwork else {
            throw Failure("单独停止 TUN 阻塞了系统代理续租")
        }
        model.power.releaseTUN = release
        model.tunEnabled = true
        try await waitFor("菜单无法再次启动 TUN") { model.power.bothActive }
        model.systemProxyEnabled = false
        await model.power.waitUntilStopped()
        guard model.tunEnabled && !model.power.stopping else { throw Failure("系统代理开关干扰了 TUN") }
        try menu.pressCapture("TUN 模式")
        await model.power.waitUntilStopped()
        guard model.power.phase == .stopped, !model.tunEnabled, !model.systemProxyEnabled,
              model.canToggle(.system), model.canToggle(.tun), !capture.hasLease,
              await client.operations == [proxy.mixedPort.port, 0],
              await client.tunOperations.map({ $0.1 }) == [.start, .renew, .stop, .start, .renew, .stop] else {
            throw Failure("菜单关闭 TUN 未恢复或触发了系统代理")
        }
        model.power.launchTUN = { throw HelperFailure.tunConflict }
        model.tunEnabled = true
        try await waitFor("未报告 TUN 启动失败") { model.power.phase == .failed }
        guard !model.tunEnabled, !model.systemProxyEnabled, model.canToggle(.system), model.canToggle(.tun),
              await client.operations.count == 2 else { throw Failure("TUN 失败后开关状态错误") }
    }

    static func systemCapture(port: Int) async throws {
        let client = IsolatedCaptureClient()
        let capture = SystemCapture(client: client)
        var environment = AppEnvironment.isolatedRuntime(capture: capture)
        environment.exitPath = { client.network.withLock { $0 } }
        let installation = AppInstallation(preview: true)
        try installation.remember(.local)
        installation.presenting = false
        environment.installation = installation
        let session = AppSession(environment: environment)
        let model = session.overview
        let menu = WaylineMenu(session: session)
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                             styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = NSHostingView(rootView: AdvancedSettingsView(session: session).environment(session.feedback))
        panel.orderBack(nil)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: name)
            panel.setContentSize(name == .aqua ? NSSize(width: 1100, height: 720) : NSSize(width: 780, height: 520))
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.selectNextKeyView(nil)
            try await Task.sleep(for: .milliseconds(100))
        }
        try await waitFor("测试配置未就绪") { model.effective != nil }
        model.settings.update { $0.proxy.mixedPort.port = port }
        model.tunEnabled = true
        guard !model.tunEnabled, !model.canToggle(.tun) else { throw Failure("未注入 TUN 工厂的环境不应启用 TUN") }
        model.settings.update { $0.captureMode = CaptureMode.tun.rawValue }
        guard !model.tunEnabled, !model.canToggle(.tun), model.canToggle(.system), !model.systemProxyEnabled else {
            throw Failure("旧 TUN 偏好不能标记接管中或阻止独立开启系统代理")
        }
        try menu.invoke("系统代理")
        try await waitFor("接管未通过") { model.power.capturing }
        guard installation.mode == .system else { throw Failure("菜单接管后仍保留仅本地记录") }
        try menu.verifyCaptureNotice()
        let active = ServiceCardStatus.resolve(capture, registration: await client.registration, stopping: false)
        guard active.title == "使用中", active.action == nil else { throw Failure("接管中仍显示服务操作") }
        guard let initial = model.local?.status else { throw Failure("缺少监听证据") }
        model.settings.restartPower()
        try await waitFor("重启后未重新核验") {
            model.local?.status?.session != initial.session && model.local?.applying == false
        }
        guard let second = Int(CommandLine.arguments[3]), second != port else { throw Failure("缺少备用端口") }
        model.settings.update { $0.proxy.mixedPort.port = second }
        try await waitFor("新端口未生效") {
            model.local?.status?.listeners.mixedPort.port == second && model.local?.applying == false
        }
        guard let local = model.local, let revision = local.status?.revision else { throw Failure("缺少当前内核版本") }
        let probe = model.exitIP
        let kernel = ExitSamples()
        let system = ExitSamples()
        system.otherIP = true
        // Exercise the real system dispatch with an active runtime but no public requests.
        let systemFetch = AppEnvironment.exitFetch(local.engine) { try await system.reply($0, path: .system) }
        probe.fetch = { query, path in
            switch path {
            case .system: return try await systemFetch(query, path)
            case .kernel(let current):
                guard current == revision else { throw Failure("检测使用了错误的内核版本") }
                return try await kernel.reply(query, path: path)
            }
        }
        model.settings.updateState { $0.detectExitIP = true }
        panel.contentView = NSHostingView(rootView: StatusView(model: model, compact: false)
            .frame(width: 420, height: 186).waylineTheme(.standard))
        try await waitFor("接管时未用内核查询 IP 和信誉") {
            probe.address?.country == "JP" && probe.quality?.score == 93 && !probe.loading
        }
        guard kernel.addresses == 1, kernel.reports == 3, system.addresses == 0 else {
            throw Failure("接管时混用了系统查询")
        }
        kernel.pause = true
        probe.refresh += 1
        try await waitFor("未开始刷新内核地址") { kernel.pending != nil }
        try menu.invoke("系统代理")
        try await waitFor("未保留本地代理") { model.power.phase == .localOnly }
        try await waitFor("保留本地代理时未切回系统网络") {
            probe.address?.country == "DE" && !probe.loading
        }
        let released = probe.network
        probe.invalidatePath(onlyIfChanged: true)
        guard probe.network == released, probe.address?.country == "DE" else {
            throw Failure("关闭接管后的系统通知清除了刚返回的公网 IP")
        }
        kernel.pending?.resume()
        kernel.pending = nil
        await Task.yield()
        guard local.status?.revision == revision, model.exitLookupPath == .system,
              system.addresses == 1, system.reports == 4, probe.address?.country == "DE",
              probe.quality?.score == nil else { throw Failure("系统出口被旧内核结果覆盖或复用了错误的信誉") }
        let ready = ServiceCardStatus.resolve(capture, registration: await client.registration, stopping: false)
        guard ready.title == "已就绪", ready.action == .check else { throw Failure("本地代理被误判为已接管") }
        kernel.pause = true
        try menu.invoke("系统代理")
        try await waitFor("仅本地转接管失败") { model.power.capturing }
        try await waitFor("重新接管时未开始查询") { kernel.pending != nil }
        let captured = probe.network
        probe.invalidatePath(onlyIfChanged: true)
        kernel.pending?.resume()
        kernel.pending = nil
        guard captured == probe.network, probe.loading else { throw Failure("延迟通知打断了内核出口查询") }
        try await waitFor("重新接管后未立即重查内核出口") {
            probe.address?.country == "JP" && probe.quality?.score == 93 && !probe.loading
        }
        guard kernel.addresses == 3, kernel.reports == 3, local.status?.revision == revision else {
            throw Failure("重新接管时未按相同 IP 复用信誉，或内核版本意外变化")
        }
        client.network.withLock { $0 = 2 }
        probe.invalidatePath(onlyIfChanged: true)
        probe.invalidatePath(onlyIfChanged: true)
        try await waitFor("接管后真正换网未触发新查询") { kernel.addresses == 4 && !probe.loading }
        guard probe.network == captured + 1 else { throw Failure("同一网络变化重复检测") }
        model.settings.update { $0.systemProxy.conflictPolicy = .relinquish }
        await client.externalEdit()
        await capture.verify()
        try menu.verifyCaptureNotice(warning: capture.warning)
        guard model.power.phase == .localOnly, capture.warning == nil, !capture.waitingForProxy, capture.connected,
              await client.operations == [port, 0, port, 0, second, 0, second, 0] else {
            throw Failure("恢复顺序或外部冲突状态不正确")
        }
        try await waitFor("外部修改导致接管结束后仍显示内核出口") {
            probe.address?.country == "DE" && !probe.loading
        }
        model.power.stop()
        await model.power.waitUntilStopped()
        try await waitFor("完全停止后未走系统网络") {
            model.exitLookupPath == .system && probe.address?.country == "DE" && !probe.loading
        }
    }
}

private extension MenuSessionTests {
    static func firstRunSheets() async throws {
        let client = IsolatedCaptureClient()
        await client.failHealth(.version)
        let capture = SystemCapture(client: client)
        var environment = AppEnvironment.isolatedRuntime(capture: capture)
        let installation = AppInstallation(preview: true)
        environment.installation = installation
        let session = AppSession(environment: environment)
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 640),
                             styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = NSHostingView(rootView: MainWindow(session: session))
        panel.orderBack(nil)
        try await waitFor("版本不符的首次设置未展示") { panel.attachedSheet != nil && capture.canReinstall }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: name)
            panel.setContentSize(name == .aqua ? NSSize(width: 1100, height: 720) : NSSize(width: 900, height: 560))
            panel.attachedSheet?.selectNextKeyView(nil)
            try await Task.sleep(for: .milliseconds(150))
            guard let sheet = panel.attachedSheet, sheet.frame.width <= panel.frame.width,
                  sheet.frame.height <= panel.frame.height, session.overview.power.phase == .stopped else {
                throw Failure("首次设置布局或启动行为异常")
            }
        }
        installation.presenting = false
        try await waitFor("引导未关闭") { panel.attachedSheet == nil }
        installation.presenting = true
        try await waitFor("无法重新打开系统服务设置") { panel.attachedSheet != nil }
        try installation.remember(.local)
        installation.presenting = false
        try await waitFor("完成后引导未关闭") { panel.attachedSheet == nil }
        guard installation.mode == .local else { throw Failure("未保存模式") }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 350),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.contentView = NSHostingView(rootView: RemovalDialog(session: session, installation: installation))
        panel.beginSheet(sheet, completionHandler: nil)
        defer { panel.endSheet(sheet) }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: name)
            sheet.appearance = panel.appearance
            panel.setContentSize(name == .aqua ? NSSize(width: 1100, height: 720) : NSSize(width: 900, height: 560))
            sheet.selectNextKeyView(nil)
            try await Task.sleep(for: .milliseconds(160))
            guard sheet.frame.width <= panel.frame.width, sheet.frame.height <= panel.frame.height else {
                throw Failure("卸载弹窗溢出")
            }
        }
        for (job, process, expected): (Int32, Int32, Bool?) in [
            (113, 1, true), (0, 1, false), (113, 0, false), (0, 0, false), (1, 1, nil), (113, 2, nil)
        ] {
            guard (try? RemovalChecks.stopped(job: job, process: process)) == expected else {
                throw Failure("服务退出状态判定错误")
            }
        }
        await installation.maintain(session, uninstall: true, deleteData: true)
        guard !installation.removed, panel.attachedSheet === sheet else { throw Failure("隔离环境卸载保护失效") }
    }
}

private extension WaylineMenu {
    func verifyCaptureNotice(warning: String? = nil) throws {
        menuNeedsUpdate(menu)
        guard menu.item(withTitle: "关闭接管") == nil,
              menu.item(withTitle: "系统代理")?.state == (model.power.capturing ? .on : .off),
              menu.item(withTitle: "TUN 模式")?.isEnabled == false else {
            throw MenuSessionTests.Failure("系统代理开关或 TUN 可用性有误")
        }
        let titles = menu.items.filter { !$0.isHidden }.map(\.title)
        guard !titles.contains(model.statusTitle + " · " + model.runtimeNotice),
              warning.map(titles.contains) ?? true else {
            throw MenuSessionTests.Failure("接管状态重复或缺少异常提示")
        }
    }
}

private extension MenuSessionTests {
    static func proxyRecoveryNotices(_ window: NSWindow, folder: String) async throws {
        let client = IsolatedCaptureClient()
        let capture = SystemCapture(client: client)
        var environment = AppEnvironment.isolatedRuntime(capture: capture)
        environment.runtime = RuntimeSession(bridge: MockBridge())
        environment.portChecker = AppEnvironment.preview.portChecker
        let session = AppSession(environment: environment)
        let model = session.overview
        defer { model.power.stop() }
        try await waitFor("隔离配置未就绪") { model.effective != nil && model.isCurrent(model.generation, store: session.subscriptions) }
        for (index, reason) in [HelperFailure.matchingProxy, .unusedProxy, .otherProxy].enumerated() {
            await client.simulateConflict(reason)
            model.systemProxyEnabled = true
            try await waitFor("未显示接管选项") { model.power.phase == .localOnly && capture.replacement != nil }
            guard let item = capture.replacement, let text = capture.warning else { throw Failure("缺少接管提示") }
            let content = ProxyRecoveryNotice(message: text, action: item.action, enabled: model.canToggle(.system),
                                              confirm: { capture.confirm(item) }, dismiss: { capture.dismiss(item) })
                .padding().waylineTheme(.standard).background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: content)
            host.sizingOptions = []
            window.contentView = host
            for (appearance, width) in [(NSAppearance.Name.aqua, 800), (.darkAqua, 460)] {
                window.appearance = NSAppearance(named: appearance)
                window.setContentSize(.init(width: width, height: 190))
                try await Task.sleep(for: .milliseconds(100))
                window.selectNextKeyView(nil)
                host.layoutSubtreeIfNeeded()
                guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("无法捕获接管提示") }
                host.cacheDisplay(in: host.bounds, to: image)
                try image.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("recovery-\(index)-\(width).png"))
            }
            capture.dismiss(item)
        }
        await client.releaseExternal()
        model.systemProxyEnabled = true
        try await waitFor("未进入模拟接管") { capture.hasLease && model.canToggle(.system) }
        let service = NSHostingView(rootView: VStack {
            Text(String(localized: "模拟 · 未接管网络", table: "Overview"))
            SystemServiceCard(session: session, diagnose: {})
        }.padding().waylineTheme(.standard).background(Color(nsColor: .windowBackgroundColor)))
        service.sizingOptions = []
        window.contentView = service
        window.setContentSize(.init(width: 640, height: 240))
        await client.setRecovering(true)
        await capture.verify()
        for state in ["pending", "resumed"] {
            if state == "resumed" {
                await client.setRecovering(false)
                try await waitFor("系统服务卡片未恢复") { capture.hasLease && capture.warning == nil && !capture.uncertain }
            } else if !capture.uncertain || capture.warning == nil { throw Failure("恢复期间缺少警告") }
            window.appearance = NSAppearance(named: state == "pending" ? .aqua : .darkAqua)
            try await Task.sleep(for: .milliseconds(200))
            service.layoutSubtreeIfNeeded()
            guard let image = service.bitmapImageRepForCachingDisplay(in: service.bounds) else { throw Failure("无法捕获恢复状态") }
            service.cacheDisplay(in: service.bounds, to: image)
            try image.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("service-\(state).png"))
        }
        await client.externalEdit()
        await capture.verify()
        guard capture.waitingForProxy else { throw Failure("缺少等待提示") }
        await client.pauseNextStart()
        await client.releaseExternal()
        let acquiring = Task { await capture.reconcile(model.settings.settings.proxy) }
        try await client.waitForReply()
        let progress = NSHostingView(rootView: VStack {
            Text(String(localized: "模拟 · 未接管网络", table: "Overview"))
            NetworkCaptureView(model: model, editor: session.captureEditor, openPorts: {})
        }.padding().environment(session.feedback).waylineTheme(.standard)
            .background(Color(nsColor: .windowBackgroundColor)))
        progress.sizingOptions = []
        window.contentView = progress
        window.setContentSize(.init(width: 760, height: 960))
        try await Task.sleep(for: .milliseconds(200))
        progress.layoutSubtreeIfNeeded()
        guard let shot = progress.bitmapImageRepForCachingDisplay(in: progress.bounds) else { throw Failure("无法捕获恢复进度") }
        progress.cacheDisplay(in: progress.bounds, to: shot)
        try shot.representation(using: .png, properties: [:])?.write(
            to: URL(fileURLWithPath: folder).appendingPathComponent("acquiring.png"))
        await client.resumeReply()
        await acquiring.value
        await client.externalEdit()
        await capture.verify()
        let editor = session.captureEditor.system
        let installation = AppInstallation(preview: true)
        let host = NSHostingView(rootView: VStack {
            Text(String(localized: "模拟 · 未接管网络", table: "Overview"))
            ProxyWaitingNotice(model: model, capture: capture)
            SystemProxySettingsView(editor: editor, installation: installation, openPorts: {})
        }.padding().environment(session.feedback).waylineTheme(.standard)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.sizingOptions = []
        window.contentView = host
        for policy in [SystemProxySettings.ConflictPolicy.resume, .maintain, .relinquish] {
            if policy == .resume {
                guard capture.waitingForProxy else { throw Failure("外部代理占用未显示等待提示") }
            } else if policy == .relinquish {
                await client.inspect("one", failed: true)
                await capture.reconcile(model.settings.settings.proxy)
            } else if policy == .maintain {
                await client.inspect("one")
                await client.simulateConflict(.conflict)
                await capture.reclaim()
            }
            editor.draft.conflictPolicy = policy
            window.appearance = NSAppearance(named: policy == .maintain ? .darkAqua : .aqua)
            window.setContentSize(.init(width: policy == .maintain ? 780 : 540, height: 680))
            try await Task.sleep(for: .milliseconds(200))
            window.selectNextKeyView(nil)
            host.layoutSubtreeIfNeeded()
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("无法捕获冲突策略") }
            host.cacheDisplay(in: host.bounds, to: image)
            try image.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("policy-\(policy.rawValue).png"))
        }

    }
}

// Use the production lease, transaction, journal and stop-code contract.
// Only replace the OS preference store and XPC transport.
private final class CapturePreferences: ProxyBackend {
    var saved = ProxySnapshot(present: false, enabled: false, configuration: nil)
    var visible = true
    var released = true
    var time = ContinuousClock.now
    var owned = true
    var readable = true
    func lock() {}
    func unlock() {}
    func preflight() -> [String: Any] { [:] }
    func targets(_ plan: ProxyPlan) throws -> [String] {
        guard readable else { throw HelperFailure.service }
        return ["test"]
    }
    func read(_ service: String) -> ProxySnapshot? { saved }
    func write(_ snapshot: ProxySnapshot, service: String) { saved = snapshot }
    func commit() {}
    func effective(_ plan: ProxyPlan) -> Bool { visible }
    func restored(_ plan: ProxyPlan, services: [String]) -> Bool { released }
}

private actor LeaseCaptureClient: CaptureClient {
    let status = "隔离测试"
    let registration = ServiceRegistration.eligible(UUID())
    private let backend = CapturePreferences()
    private let lease: HelperLease
    private(set) var starts: [UUID] = []
    private(set) var stops: [UUID] = []
    init(_ directory: URL) {
        lease = HelperLease(transaction: ProxyTransaction(backend: backend, directory: directory),
                            now: { [backend] in backend.time }, owns: { [backend] _ in backend.owned })
    }
    func health() throws { try check(lease.health(drain: false)) }
    func register() { preconditionFailure() }
    func activate() { preconditionFailure() }
    func unregister() { preconditionFailure() }
    func verifyTUNInstallation(proxy: UUID?) { preconditionFailure() }
    func tun(_ id: UUID, operation: TUNOperation) { preconditionFailure() }
    func proxyAvailability(_ plan: ProxyPlan) -> ProxyAvailability { .online(primary: "test", occupied: !backend.visible) }
    private func check(_ code: Int) throws {
        if code != 0 { throw HelperFailure(rawValue: code) ?? .invalid }
    }
    func start(_ plan: ProxyPlan, session: UUID, confirming: UUID?) throws {
        precondition(confirming == nil)
        starts.append(session)
        try check(lease.start(session, plan: plan))
    }
    func verify(session: UUID) throws { try check(lease.verify(session)) }
    func stop(session: UUID) throws -> ProxyRecoveryOutcome {
        stops.append(session)
        let code = lease.stop(session)
        if code == 0 { return .retry }
        return try ProxyRecoveryOutcome(stopFailure: HelperFailure(rawValue: code) ?? .invalid)
    }
    func interrupt(_ event: String) {
        backend.released = event == "cleared"
        switch event {
        case "cleared": backend.saved = ProxySnapshot(present: false, enabled: false, configuration: nil)
        case "dynamic": backend.visible = false
        case "owner": backend.owned = false
        case "service": backend.readable = false
        default: backend.saved.configuration?["ExceptionsList"] = ["external.test"]
        }
        lease.tick(network: true)
    }
    func finish() {
        backend.released = true
        backend.readable = true
        backend.owned = true
        backend.time += .seconds(31)
        lease.tick()
    }
    func free() { backend.visible = true }
}

private extension MenuSessionTests {
    static func recoveryDecisions() throws {
        for policy in [SystemProxySettings.ConflictPolicy.resume, .maintain, .relinquish] {
            // An early stop, an immediate verify and a delayed journal cleanup
            // must converge on the same policy for the same retired lease.
            let external: ProxyDecision = policy == .relinquish ? .end : .wait
            let cases: [(ProxyRecoveryOutcome, HelperFailure?, ProxyDecision)] = [
                (.retry, nil, .acquire), (.retry, .busy, .acquire), (.retry, .recovery, .acquire),
                (.external, nil, external), (.external, .changed, external), (.external, .recovery, external),
                (.external, .conflict, external), (.retry, .changed, external),
                (.ended, nil, .end), (.ended, .recovery, .end),
                (.ownershipLost, .identity, .report(.ownershipLost)),
                (.ownershipLost, .recovery, .report(.ownershipLost)),
                (.bypassChanged, .changed, .report(.bypassChanged)),
                (.bypassChanged, .recovery, .report(.bypassChanged)),
                (.verificationFailed, .recovery, .report(.verificationFailed)),
                (.verificationFailed, .service, .report(.verificationFailed)),
                (.retry, .approval, .report(.approval))
            ]
            for (outcome, cause, expected) in cases {
                guard ProxyDecision.released(outcome, cause: cause, wanted: true, policy: policy) == expected else {
                    throw Failure("原会话结果与恢复策略不一致：\(outcome) / \(String(describing: cause)) / \(policy)")
                }
            }
            for result in [ProxyRecoveryOutcome.retry, .ended, .external, .ownershipLost, .bypassChanged, .verificationFailed] {
                guard ProxyDecision.released(result, cause: .busy, wanted: false, policy: policy) == .end,
                      ProxyDecision.released(result, cause: .expired, wanted: true, policy: policy) == .end else {
                    throw Failure("旧回调覆盖停止或过期")
                }
            }
            guard ProxyDecision.available(nil, policy: policy, external: true, attempted: false,
                manual: false, reapply: true, original: nil) == external else { throw Failure("读取失败时忽略冲突策略") }
            for occupied in [true, false] {
                for attempted in [true, false] {
                    let state = ProxyAvailability.online(primary: "one", occupied: occupied)
                    let expected: ProxyDecision = policy == .relinquish ? .end : !occupied ? .acquire :
                        policy == .maintain && !attempted ? .replace : .wait
                    guard ProxyDecision.available(state, policy: policy, external: true, attempted: attempted,
                        manual: false, reapply: false, original: "one") == expected,
                          ProxyDecision.available(state, policy: policy, external: true, attempted: attempted,
                        manual: true, reapply: false, original: "two") == .end else { throw Failure("冲突决策表不一致") }
                }
            }
        }
        guard LocalProxy.tunWait(after: HelperFailure.approval, previous: .network, reapply: true) == nil,
              LocalProxy.tunWait(after: DNSIssue("fixture"), previous: .network, reapply: true) == nil,
              LocalProxy.tunWait(after: TUNStartupFailure.network, previous: .remount, reapply: false) == nil,
              LocalProxy.tunWait(after: SystemCapture.PendingCleanup(), previous: .remount, reapply: false) == .remount,
              LocalProxy.tunWait(after: TUNStartupFailure.network, previous: .remount, reapply: true) == .network else { throw Failure("TUN 原因分类错误") }
    }

    static func recoveryBoundaries() async throws {
        var failures = [String]()
        for event in ["timeout", "unavailable", "revoked", "busy", "tun", "confirmBusy", "confirmTUN",
                      "same", "switch", "inspect", "notification", "expired", "manual", "remount", "remountSame"] {
            let client = IsolatedCaptureClient()
            let capture = SystemCapture(client: client)
            var env = AppEnvironment.isolatedRuntime(capture: capture)
            env.runtime = RuntimeSession(bridge: MockBridge())
            env.portChecker = AppEnvironment.preview.portChecker
            let session = AppSession(environment: env)
            let model = session.overview
            try await waitFor("恢复组合配置未就绪") { capture.connected && model.effective != nil }
            var notifications = 0
            capture.notify = { notifications += 1 }
            let initial = ["timeout", "unavailable", "revoked"].contains(event)
            if event == "revoked" {
                await client.loseNextReply()
                await client.failStop(.approval)
            } else if initial {
                await client.simulateConflict(event == "timeout" ? .timeout : .unavailable)
                if event == "unavailable" { await client.failStop(.expired) }
            }
            model.settings.update {
                $0.systemProxy.conflictPolicy = event == "notification" ? .relinquish : .maintain
                $0.systemProxy.reapplyOnChange = !event.hasPrefix("remount")
            }
            model.settings.startCapture(.system)
            try await waitFor("恢复组合监听未就绪") {
                initial ? model.power.phase == .localOnly : model.power.usingSystem
            }
            let live = model.settings.settings.proxy
            switch event {
            case "timeout", "unavailable":
                if capture.warning == nil || capture.uncertain || notifications != 1 { failures.append(event) }
            case "revoked":
                guard capture.proxyUncertain, capture.needsApproval, !session.networkReleased,
                      await client.operations == [live.mixedPort.port] else { throw Failure("撤权后丢弃未确认的申请") }
                await client.failStop(nil)
                try await waitFor("授权恢复后未完成补偿") { !capture.proxyUncertain }
                guard capture.warning != nil, capture.lastFailure == .unavailable, notifications == 1,
                      await client.operations == [live.mixedPort.port, 0] else { throw Failure("补偿结果或提醒错误") }
            case "busy", "tun", "confirmBusy", "confirmTUN":
                await client.externalEdit()
                let denial: HelperFailure = event.lowercased().contains("busy") ? .busy : .tunRecovery
                if event.hasPrefix("confirm") {
                    await client.simulateConflict(.otherProxy)
                    await client.rejectConfirmation(denial)
                } else { await client.simulateConflict(denial) }
                await capture.verify()
                await client.rejectConfirmation(nil)
                await client.simulateConflict(.otherProxy)
                try await waitFor("TUN 清理未完成") { !capture.uncertain }
                await capture.reconcile(live)
                let attempts = await client.attempts
                if !capture.hasLease || attempts.last?.1 == nil { failures.append(event) }
            case "same", "switch", "inspect":
                await client.failStop(.recovery)
                model.settings.update { $0.systemProxy.reapplyOnChange = false }
                await capture.reconcile(live)
                guard capture.proxyUncertain else { throw Failure("未进入延迟撤销") }
                if event == "switch" { await client.inspect("two") }
                if event == "inspect" { await client.inspect("one", failed: true) }
                await client.failStop(nil)
                try await waitFor("未完成延迟撤销") { !capture.proxyUncertain }
                await capture.reconcile(live)
                if event == "inspect" {
                    guard capture.waitingForProxy && model.power.usingSystem else { throw Failure("读取失败丢失原服务") }
                    await client.inspect("one")
                    await capture.reconcile(live)
                }
                if capture.hasLease != (event != "switch") { failures.append(event) }
            case "manual":
                await capture.stopProxy()
                if notifications != 0 || model.power.usingSystem { failures.append(event) }
            case "expired":
                await client.interrupt(.expired)
                await capture.verify()
                if notifications != 1 || model.power.usingSystem { failures.append(event) }
            case "notification":
                await client.externalEdit()
                await capture.verify()
                if notifications != 1 || model.power.usingSystem { failures.append(event) }
            default:
                guard let local = model.local else { throw Failure("缺少本地运行时") }
                var old = DNSNetwork()
                old.service = "en0"
                DNSModel.fixtureNetwork = old
                defer { DNSModel.fixtureNetwork = nil }
                model.power.launchTUN = {
                    guard let network = DNSModel.fixtureNetwork else { throw Failure("缺少测试网络") }
                    try local.testRemount(network)
                    let id = UUID()
                    try await capture.prepareTUN(id)
                    try await capture.verifyTUN(id)
                    local.simulateTUN(.managedByTUN, network: network)
                }
                model.settings.startCapture(.tun)
                try await waitFor("未能建立双开") { model.power.bothActive }
                await capture.suspendForCoreStop()
                model.power.waitForTUN(.remount)
                if event == "remount" { DNSModel.fixtureNetwork?.service = "en1" }
                DNSModel.fixtureNetwork?.tunnels = ["utun1"]
                session.dns.observeNetwork(DNSModel.fixtureNetwork!)
                try await waitFor("未处理重新挂载") { !model.power.waitingForTUN }
                let same = event == "remountSame"
                if model.power.usingTUN != same || capture.tunActive != same { failures.append(event) }
            }
            _ = await session.stopNetworking()
        }
        if !failures.isEmpty { throw Failure("恢复组合未通过 " + failures.joined(separator: ", ")) }
        print("PASS initial compensation, transient admission, primary pin, notification and remount")
    }

    static func pendingProxyChanges() async throws {
        let client = IsolatedCaptureClient()
        let capture = SystemCapture(client: client)
        var env = AppEnvironment.isolatedRuntime(capture: capture)
        env.runtime = RuntimeSession(bridge: MockBridge())
        env.portChecker = AppEnvironment.preview.portChecker
        let session = AppSession(environment: env)
        let model = session.overview
        try await waitFor("等待异步测试配置") { capture.connected && model.effective != nil }
        model.settings.update { $0.systemProxy.conflictPolicy = .maintain }
        model.settings.startCapture(.system)
        try await waitFor("等待异步接管") { capture.hasLease && model.power.usingSystem }
        let live = model.settings.settings.proxy
        await client.externalEdit()
        await client.simulateConflict(.otherProxy)
        await client.pauseNextStart()
        let replace = Task { await capture.verify() }
        try await client.waitForReply()
        let showingProgress = model.runtimeStatus.tone == .progress && capture.acquiring
        model.settings.update { $0.systemProxy.conflictPolicy = .resume }
        await client.resumeReply()
        await replace.value
        guard showingProgress else { throw Failure("替换未核验就显示成功") }
        guard capture.waitingForProxy, await client.attempts.count == 2 else { throw Failure("策略变更后仍确认替换") }
        await client.releaseExternal()
        await client.pauseNextStart()
        let resume = Task { await capture.reconcile(live) }
        try await client.waitForReply()
        model.power.stop()
        await client.resumeReply()
        await resume.value
        await model.power.waitUntilStopped()
        guard session.networkReleased, !model.power.capturing, await client.attempts.count == 3,
              await client.operations.suffix(2) == [live.mixedPort.port, 0] else { throw Failure("延迟启动覆盖主动停止") }
        print("PASS changed policy during offer and stopped during delayed start")
    }

    static func leaseRecovery() async throws {
        try recoveryDecisions()
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = LeaseCaptureClient(root)
        let capture = SystemCapture(client: client)
        var env = AppEnvironment.isolatedRuntime(capture: capture)
        env.runtime = RuntimeSession(bridge: MockBridge())
        env.portChecker = AppEnvironment.preview.portChecker
        let session = AppSession(environment: env)
        let model = session.overview
        try await waitFor("跨层测试配置未就绪") { model.effective != nil && capture.connected }
        for event in ["cleared", "dynamic", "bypass", "owner", "service"] {
            if !model.power.usingSystem { model.settings.startCapture(.system) }
            try await waitFor("跨层接管未开始 " + event) { capture.hasLease && model.power.usingSystem }
            let attempts = await client.starts
            await client.interrupt(event)
            if event == "cleared" {
                await capture.verify()
                guard capture.hasLease, !capture.waitingForProxy, capture.warning == nil,
                      await client.stops.last == attempts.last, await client.starts.count == attempts.count + 1 else {
                    throw Failure("外部还原原值后未立即核销旧租约并重新接管")
                }
                continue
            }
            if event == "bypass" {
                guard await !capture.suspendForCoreStop() else { throw Failure("发布未确认却允许关停监听") }
            } else { await capture.verify() }
            guard capture.proxyUncertain, model.power.usingSystem else { throw Failure("跨层过早结束恢复") }
            await client.finish()
            try await waitFor("跨层恢复未结束") { !capture.proxyUncertain }
            let stopped = await client.stops
            guard stopped.suffix(2).allSatisfy({ $0 == attempts.last }), stopped.count >= 2,
                  let live = model.local?.status?.listeners else { throw Failure("核验未绑定原会话") }
            await capture.reconcile(live)
            if event == "dynamic" {
                guard capture.waitingForProxy, await client.starts == attempts else { throw Failure("覆盖动态代理") }
                await client.free()
                await capture.reconcile(live)
                guard capture.hasLease, await client.starts.count == attempts.count + 1 else { throw Failure("动态代理释放后未恢复") }
            } else {
                let failure: HelperFailure = event == "owner" ? .ownershipLost : event == "service" ? .verificationFailed : .bypassChanged
                guard !model.power.usingSystem, !capture.hasLease, await client.starts == attempts,
                      capture.lastFailure == failure, capture.warning != nil else {
                    throw Failure("跨层恢复丢失终止原因 " + event)
                }
            }
        }
        _ = await session.stopNetworking()
        guard session.networkReleased else { throw Failure("隔离会话未清理") }
        print("PASS recovery decisions, real lease, journal, dynamic publication, bypass and ownership")
    }
}
