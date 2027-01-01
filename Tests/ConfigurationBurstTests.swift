import WaylinePersistence

// Pause a real signed session at precise boundaries. The app and its observer
// keep running while the test delivers independent edits on the main actor.
@MainActor private final class BurstRuntime: RuntimeService {
    enum Boundary { case beforeInstall, afterInstall, comparison }
    nonisolated let base: any RuntimeService
    nonisolated var core: any CoreDefinition.Type { base.core }
    var status: RuntimeStatus? {
        get async {
            if let trafficSample { return trafficSample.status }
            return await base.status
        }
    }
    var trafficSample: RuntimeSample?
    var rejectStop = false
    var recordingChanges = [Bool]()
    func setTrafficRecording(_ enabled: Bool) async throws {
        guard trafficSample != nil else { return try await base.setTrafficRecording(enabled) }
        recordingChanges.append(enabled)
        if !enabled && rejectStop { throw CancellationError() }
    }
    var boundary: Boundary?
    var release: CheckedContinuation<Void, Never>?
    var submissions = 0
    var installs = 0
    var stops = 0
    var lastPlan: EffectiveConfiguration?

    init(_ base: any RuntimeService) { self.base = base }

    private func pause(_ here: Boundary) async {
        guard boundary == here else { return }
        boundary = nil
        await withCheckedContinuation { release = $0 }
    }

    func resume() {
        release?.resume()
        release = nil
    }

    func apply(_ input: RuntimeConfiguration, profile: String, labels: [String:String], restart: Bool,
               isCurrent: @escaping @Sendable () async -> Bool) async throws -> RuntimeStatus {
        submissions += 1
        let verified = try await base.apply(input, profile: profile, labels: labels, restart: restart) {
            await self.pause(.beforeInstall)
            return await isCurrent()
        }
        installs += 1
        lastPlan = input.configuration
        await pause(.afterInstall)
        return verified
    }

    func stop() async { await base.stop(); stops += 1 }
    func sample(eventsAfter id: UInt64, session: UUID?) async throws -> RuntimeSample {
        if let trafficSample { return trafficSample }
        return try await base.sample(eventsAfter: id, session: session)
    }
    func close(_ ids: Set<UUID>) async throws { try await base.close(ids) }
    var measured = [String]()
    var endpointChecks = 0
    func latencyMilliseconds(for node: ProxyNode) async throws -> Int? {
        measured.append(node.id)
        return try await base.latencyMilliseconds(for: node)
    }
    private func recordEndpoint() { endpointChecks += 1 }
    private func record(_ node: ProxyNode) { measured.append(node.id) }
    func measurement(extra: RuntimeConfiguration?, aliases: [String: String], test: KernelSettings.SpeedTest,
                     revision: UUID) async throws -> NodeMeasurement {
        let probe = try await base.measurement(extra: extra, aliases: aliases, test: test, revision: revision)
        return NodeMeasurement(latency: { node in
            await self.record(node)
            return try await probe.latency(node)
        }, connection: { endpoint in
            await self.recordEndpoint()
            return try await probe.connection(endpoint)
        }, custom: { node, address in
            guard let custom = probe.custom else { throw RuntimeFailure.unavailable }
            await self.record(node)
            return try await custom(node, address)
        }, chain: { node, address, kind in
            guard let chain = probe.chain else { throw RuntimeFailure.unavailable }
            await self.record(node)
            return try await chain(node, address, kind)
        }, close: probe.close)
    }
    func prepareComparison(_ target: ServiceTarget, input: RuntimeConfiguration?, revision: UUID) async throws -> ServiceProbe {
        let probe = try await base.prepareComparison(target, input: input, revision: revision)
        await pause(.comparison)
        return probe
    }
    func checkService(_ target: ServiceTarget, revision: UUID) async throws -> ServiceResult {
        try await base.checkService(target, revision: revision)
    }
}

private extension MenuSessionTests {
    static func configurationBurst(port: Int, web: Int) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        var environment = AppEnvironment.localTest
        let engine = AppEnvironment.bundledRuntime(root: root)
        let probe = BurstRuntime(engine)
        environment.runtime = probe
        environment.repository = SubscriptionFiles(data: root, subscriptions: root.appending(path: "sources"))
        environment.settingsRepository = SettingsFiles(directory: root, legacyRates: false)
        let session = AppSession(environment: environment)
        let model = session.overview
        let yaml = """
        proxy-groups:
          - {name: One, type: select, proxies: [DIRECT, REJECT]}
          - {name: Two, type: select, proxies: [DIRECT, REJECT]}
        rules: ['DOMAIN,one.invalid,One', 'MATCH,Two']
        """
        for name in ["Alpha", "Beta"] {
            let url = root.appending(path: name + ".yaml")
            try Data(yaml.utf8).write(to: url)
            await session.subscriptions.importFiles([url])
        }
        try await waitFor("两份测试配置未就绪") { model.configurations.count == 2 && model.effective != nil }
        let a = model.configurations[0].key, b = model.configurations[1].key
        model.profile = a
        model.mode = .rule
        model.settings.update { $0.proxy.mixedPort.port = port }
        try await waitFor("初始配置未组合") { model.effective != nil && model.isCurrent(model.generation, store: session.subscriptions) }
        let nodes = model.nodes
        let sample = ProxyNode(id: "sample", name: "示例节点 01", region: "", source: "", transport: "")
        nodes.prepare = { _, _ in NodeMeasurement(latency: { _ in 42 }) }
        _ = try await nodes.measure([sample], concurrency: 1)
        guard let group = model.proxies.groups.first(where: { $0.name == "One" }) else { throw Failure("缺少示例组") }
        let previous = model.generation
        model.select(.reject, in: group, using: model.proxies)
        try await waitFor("停止状态下未应用节点切换") { model.generation != previous && model.effective != nil }
        guard nodes.delays[sample.id] == 42 else { throw Failure("停止状态下选组清除了测速结果") }
        guard model.proxies.recentChoices(in: group.id).map(\.id) == [ProxyMember.reject.id] else {
            throw Failure("未记录停机时的手动选择")
        }
        // Start an independent resolver with no network upstream. Hold the
        // verified core before LocalProxy has received any display labels.
        let resolver = DNSProcess()
        var settings = DNSSettings()
        settings.servers = []
        settings.primary = []
        settings.bootstrap = ""
        func publish(_ op: String) async throws {
            var request = DNSRequest(op, config: settings, network: .init(), routes: session.dns.routeSnapshot)
            request.canary = "canary.example.org"
            guard try await resolver.send(request).ok else { throw Failure("隔离 DNS 未接纳配置") }
        }
        try await publish("start")
        probe.boundary = .afterInstall
        model.settings.startLocal()
        try await waitFor("未到达冷启动核验边界") { probe.release != nil }
        let paths = session.dns.routes
        guard let primary = model.current?.defaultOutlet, let main = paths[primary],
              paths["main"] == main, paths["builtin:DIRECT"] == nil,
              model.local?.status == nil, model.local?.outlets.isEmpty == true else {
            throw Failure("冷启动出口版本、授权名称与主出口不同步")
        }
        try await publish("update")
        await resolver.stop()
        probe.resume()
        try await waitFor("连续变更测试启动失败") { model.power.phase == .localOnly && model.local?.status?.profile == a }
        let initialRevision = model.local?.status?.revision
        model.select(.direct, in: group, using: model.proxies)
        try await waitFor("运行中未应用节点切换") {
            model.local?.status?.revision != initialRevision && model.local?.applying == false
        }
        guard nodes.delays[sample.id] == 42 else { throw Failure("运行中选组清除了测速结果") }
        guard model.proxies.recentChoices(in: group.id).map(\.id) == [ProxyMember.direct.id, ProxyMember.reject.id] else {
            throw Failure("未记录核验通过的手动切换")
        }
        guard let local = model.local else { throw Failure("缺少本地代理") }
        for boundary in [BurstRuntime.Boundary.beforeInstall, .afterInstall] {
            probe.boundary = boundary
            let baseline = probe.submissions
            let previous = local.status?.session
            let update = local.schedule(restart: boundary == .afterInstall)
            try await waitFor("未到达换网边界") { probe.release != nil }
            let stale = await engine.status
            local.networkChanged()
            probe.resume()
            await update?.value
            let accepted = await engine.status
            guard probe.submissions == baseline + 2, accepted?.session == stale?.session,
                  (previous != stale?.session) == (boundary == .afterInstall),
                  accepted?.revision != stale?.revision, local.status?.revision == accepted?.revision,
                  local.measurementReady, local.message == nil else { throw Failure("换网后未重新核验运行资格") }
        }
        print("PASS cold DNS authorization and network changes before/after install")
        let firstSession = local.status?.session
        let computed = OverviewModel.testCompositionCount
        let submitted = probe.submissions, installed = probe.installs
        probe.boundary = .beforeInstall
        model.profile = b
        try await waitFor("未到达编译后写入前") { probe.release != nil }
        model.profile = a
        await Task.yield()
        model.profile = b
        guard let one = model.proxies.groups.first(where: { $0.name == "One" }),
              let two = model.proxies.groups.first(where: { $0.name == "Two" }) else { throw Failure("缺少策略组") }
        for i in 0..<1000 {
            model.select(i.isMultiple(of: 2) ? .direct : .reject, in: one, using: model.proxies)
            await Task.yield()
        }
        model.select(.reject, in: two, using: model.proxies)
        var rule = PersonalRule()
        rule.name = "Loopback"
        rule.addresses = ["127.0.0.1"]
        rule.exit = .direct
        let catalogID = model.personal.catalog?.snapshotID
        let previousRules = model.personal.value.ruleSet.revision
        try await model.personal.saveRules([rule], revision: model.personal.value.ruleSet.revision)
        guard catalogID != nil, catalogID == model.personal.catalog?.snapshotID,
              previousRules != model.personal.value.ruleSet.revision else { throw Failure("规则保存错误地刷新了个人代理目录") }
        try await waitFor("分流规则目录未就绪") { model.personal.catalog?.revision == model.personal.value.revision && !model.personal.busy }
        guard OverviewModel.testCompositionCount == computed + 1, probe.submissions == submitted + 1,
              probe.installs == installed else { throw Failure("刷新中重复组合或提交了过期配置") }
        guard [one, two].allSatisfy({ model.proxies.recentChoices(in: $0.id).isEmpty }) else {
            throw Failure("核验前写入了切换记录")
        }
        probe.resume()
        try await waitFor("最终配置未生效") {
            model.local?.status?.profile == b && model.local?.applying == false &&
                model.proxies.selected(one)?.id == ProxyMember.reject.id
        }
        guard OverviewModel.testCompositionCount == computed + 2, probe.submissions == submitted + 2,
              probe.installs == installed + 1, model.local?.status?.session == firstSession,
              let plan = probe.lastPlan, plan.personal.map(\.id) == [rule.id],
              [one, two].allSatisfy({ plan.selections["group:" + $0.id] == ProxyMember.reject.id }),
              let revision = model.local?.status?.revision else { throw Failure("最终组合次数、配置或两个选组不正确") }
        guard [one, two].allSatisfy({ model.proxies.recentChoices(in: $0.id).map(\.id) == [ProxyMember.reject.id] }) else {
            throw Failure("连续切换应只记录最终核验的成员")
        }
        let result = try await engine.checkService(ServiceTarget("loopback", "http://127.0.0.1:\(web)/"), revision: revision)
        guard result.code == 204, result.exit == "直连" else { throw Failure("个人直连规则未覆盖拒绝兜底") }
        print("PASS burst: 1000 selections plus profile/rule edits; 2 compositions, 2 preparations, 1 verified install")

        // Hold an already acknowledged write, then rotate credentials. The old
        // listener must disappear while ordinary refresh work is still blocked.
        probe.boundary = .afterInstall
        model.select(.direct, in: two, using: model.proxies)
        try await waitFor("未到达写入后") { probe.release != nil }
        let stops = probe.stops
        let login = try ProxyLogin(username: "local-test", password: UUID().uuidString)
        var shared = model.settings.settings.proxy
        shared.allowLan = true
        guard model.settings.saveProxy(shared, newLogin: login) else { throw Failure("未保存测试认证") }
        try await waitFor("认证撤销排在刷新之后") { probe.stops > stops }
        guard await engine.status == nil else { throw Failure("旧监听仍在运行") }
        probe.resume()
        try await waitFor("新认证未生效") {
            model.local?.status?.listeners.credentialID == model.settings.settings.proxy.credentialID &&
            model.local?.applying == false
        }

        let history = model.settings.state.recentChoices
        probe.boundary = .afterInstall
        model.select(.reject, in: two, using: model.proxies)
        try await waitFor("未开始停止竞态检查") { probe.release != nil }
        model.profile = a
        model.settings.stopPower()
        await model.power.waitUntilStopped()
        guard await engine.status == nil else { throw Failure("停止未及时关闭监听") }
        let writes = probe.installs
        probe.resume()
        try await waitFor("停止后的静态预览未就绪") { model.effective != nil && model.current?.key == a }
        guard model.power.phase == .stopped, await engine.status == nil,
              probe.installs == writes else { throw Failure("刷新在停止后重启了内核") }
        guard model.settings.state.recentChoices == history else { throw Failure("中断的切换写入了历史") }
        print("PASS priority: credential revocation and stop completed with the refresh still suspended")
    }
}
