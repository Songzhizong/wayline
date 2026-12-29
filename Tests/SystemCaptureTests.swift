
import WaylineSystemProxy
import os

private actor IsolatedCaptureClient: CaptureClient {
    let status = "隔离测试"
    private(set) var registration: ServiceRegistration
    init(registration: ServiceRegistration = .eligible(UUID())) { self.registration = registration }
    var operations: [Int] = []
    nonisolated let network = OSAllocatedUnfairLock(initialState: 0)
    var changed = false
    var healthFailure: HelperFailure?
    var tunOperations: [(UUID, TUNOperation)] = []
    func verifyTUNInstallation() {}
    func tun(_ id: UUID, operation: TUNOperation) throws {
        tunOperations.append((id, operation))
        if operation == .stop, changed { throw HelperFailure.tunRecovery }
    }
    func failHealth(_ failure: HelperFailure?) { healthFailure = failure }
    func health() throws { if let healthFailure { throw healthFailure } }
    var maintenance: [String] = []
    var removalFailure: HelperFailure?
    var cancelInstall = false
    func setRemovalFailure(_ error: HelperFailure?) { removalFailure = error }
    func cancelNextInstall() { cancelInstall = true }
    func register() throws {
        maintenance.append("install")
        if cancelInstall { cancelInstall = false; throw CancellationError() }
        healthFailure = nil
        if registration == .absent { registration = .eligible(UUID()) }
    }
    func activate() { maintenance.append("activate"); healthFailure = nil }
    func unregister() throws {
        maintenance.append("remove")
        if let removalFailure { throw removalFailure }
        healthFailure = .installation
    }
    var conflict: HelperFailure?
    var attempts: [(UUID, UUID?)] = []
    func simulateConflict(_ error: HelperFailure?) { conflict = error }
    func start(_ plan: ProxyPlan, session: UUID, confirming: UUID?) throws {
        try plan.validate()
        attempts.append((session, confirming))
        if let conflict { throw conflict }
        operations.append(plan.http ?? -1)
        network.withLock { $0 = 1 }
    }
    func stop() {
        operations.append(0)
        network.withLock { $0 = 0 }
    }
    func externalEdit() { changed = true }
    var offline = false
    func disconnect(_ value: Bool) { offline = value }
    func verify() throws {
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
        guard !model.systemProxyEnabled, !model.waitingForNetwork, capture.lastFailure == .changed else {
            throw Failure("等待期间外部修改未结束接管")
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
              await client.tunOperations.map({ $0.1 }) == Array(repeating: [TUNOperation.start, .renew, .stop], count: 3).flatMap({ $0 }) else {
            throw Failure("停止后错误恢复了 TUN")
        }
    }

    static func tunMenuControls() async throws {
        let client = IsolatedCaptureClient()
        let capture = SystemCapture(client: client)
        var environment = AppEnvironment.isolatedRuntime(capture: capture)
        environment.portChecker = AppEnvironment.preview.portChecker
        let session = AppSession(environment: environment)
        let model = session.overview
        let menu = WaylineMenu(session: session)
        model.settings.update { $0.proxy.keepRunningWhenDisabled = false }
        let proxy = model.settings.settings.proxy
        model.power.acquire = { try await capture.start(proxy) }
        model.power.launchTUN = {
            let id = UUID()
            try await capture.prepareTUN(id)
            try await capture.verifyTUN(id)
        }
        // TUN support changes the bypass input. Finish composition before mocking a running core.
        try await waitFor("TUN 菜单测试配置未就绪") {
            model.effective != nil && model.isCurrent(model.generation, store: session.subscriptions)
        }
        try menu.pressCapture("TUN 模式")
        try await waitFor("菜单未独立启动 TUN") { model.power.usingTUN && model.tunEnabled }
        guard !model.systemProxyEnabled, model.canToggle(.system), model.canToggle(.tun),
              capture.tunActive, model.runtimeNotice == capture.notice else {
            throw Failure("TUN 运行状态未同步")
        }
        model.systemProxyEnabled = true
        try await waitFor("系统代理未与 TUN 同时开启") { model.systemProxyEnabled && model.tunEnabled }
        model.systemProxyEnabled = false
        await model.power.waitUntilStopped()
        guard model.tunEnabled && !model.power.stopping else { throw Failure("系统代理开关干扰了 TUN") }
        try menu.pressCapture("TUN 模式")
        await model.power.waitUntilStopped()
        guard model.power.phase == .stopped, !model.tunEnabled, !model.systemProxyEnabled,
              model.canToggle(.system), model.canToggle(.tun), !capture.hasLease,
              await client.operations == [proxy.mixedPort.port, 0], await client.tunOperations.map({ $0.1 }) == [.start, .renew, .stop] else {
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
        await client.externalEdit()
        await capture.verify()
        try menu.verifyCaptureNotice(warning: capture.warning)
        guard model.power.phase == .localOnly, capture.warning != nil,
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
    }
}
