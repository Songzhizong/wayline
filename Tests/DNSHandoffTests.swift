
// Compiled into the isolated menu test executable only.
@MainActor final class DNSFixture {
    static var events = [String]()
    static var failRelease = false
    static var registrationChanged = false
    static var failStart = false
    static var failRequest = false
    static var healthy = true
    static var rejectTUN = false
    static var conflictOnStop = false
    var pid: Int32 { get async { 1234 } }
    private var active = false

    func send(_ request: DNSRequest) async throws -> DNSResponse {
        let payload = try JSONEncoder().encode(request)
        if let fields = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
           let op = fields["op"] as? String, op == "erase" || op == "clear" {
            Self.events.append(op)
        }
        if Self.failRequest {
            Self.failRequest = false
            throw DNSIssue("fixture")
        }
        if !active {
            Self.events.append("start-" + request.config.scope)
            if Self.failStart { throw DNSIssue("fixture") }
            active = true
        }
        if !Self.healthy {
            return try JSONDecoder().decode(DNSResponse.self, from: Data(
                #"{"OK":false,"Port":1053,"Count":0,"Hits":0,"Size":0}"#.utf8))
        }
        return try JSONDecoder().decode(DNSResponse.self, from: Data(
            #"{"OK":true,"Port":1053,"Count":0,"Hits":0,"Size":0}"#.utf8))
    }
    func dns(_ id: UUID, pid: Int32, port: Int) async throws {
        Self.events.append(port == 0 ? "release" : "publish")
        if port == 0 && Self.failRelease { throw HelperFailure.timeout }
        if port != 0 && Self.registrationChanged { throw HelperFailure.changed }
    }
    func verify(_ name: String) async -> Bool { true }
    func stop() async {
        active = false
        Self.events.append("stop")
        if Self.conflictOnStop { DNSModel.fixtureNetwork?.conflict = true }
    }
}

private extension WaylineMenu {
    func trackDNSMenu(_ open: Bool) {
        if open { menuNeedsUpdate(menu); menuWillOpen(menu) }
        else { menuDidClose(menu) }
    }

    func checkDNS(_ state: NSControl.StateValue, enabled: Bool, detail: String) throws {
        let name = String(localized: "DNS 保护", table: "DNS")
        guard let row = menu.item(withTitle: name), let tun = menu.item(withTitle: String(localized: "TUN 模式")),
              menu.index(of: row) == menu.index(of: tun) + 1,
              row.state == state, row.isEnabled == enabled, let view = row.view as? MenuCommandView,
              view.accessibilityLabel() == name + "，" + detail else {
            throw MenuSessionTests.Failure("DNS 菜单状态与页面不一致 · " + detail)
        }
        view.layoutSubtreeIfNeeded()
        guard view.subviews.compactMap({ $0 as? NSTextField }).allSatisfy({
            $0.frame.width >= $0.intrinsicContentSize.width && view.bounds.contains($0.frame)
        }) else { throw MenuSessionTests.Failure("DNS 菜单内容被截断 · " + detail) }
        if !enabled && view.accessibilityPerformPress() { throw MenuSessionTests.Failure("只读菜单仍可切换") }
    }
}

private extension MenuSessionTests {
    static func dnsAutoRecovery() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            DNSModel.fixtureNetwork = nil
            DNSFixture.events = []
        }
        let files = SettingsFiles(directory: root)
        var env = AppEnvironment.preview
        env.settingsRepository = files
        env.dnsFiles = DNSFiles(root: root)
        env.dnsHelper = HelperClient { _ in preconditionFailure() }
        var online = DNSNetwork()
        online.service = "en0"
        func connect(_ session: AppSession, _ network: DNSNetwork) {
            DNSModel.fixtureNetwork = network
            session.dns.observeNetwork(network)
        }
        for scope in ["core", "system"] {
            DNSModel.fixtureNetwork = online
            let first = AppSession(environment: env)
            first.dns.change { $0.scope = scope }
            guard first.dns.protection == .off else { throw Failure("仅保存配置就开启了保护") }
            first.dns.toggle()
            try await waitFor("未开启独立保护") { first.dns.running }
            if scope == "core" {
                for eraseFirst in [true, false] {
                    DNSFixture.events = []
                    if eraseFirst { first.dns.erase(); first.dns.clear() }
                    else { first.dns.clear(); first.dns.erase() }
                    try await waitFor("清空缓存和记录不能互相覆盖") { DNSFixture.events.count >= 2 }
                    guard DNSFixture.events.sorted() == ["clear", "erase"] else {
                        throw Failure("清理操作重复执行或遗漏")
                    }
                }
            }
            await first.dns.stop()
            guard try files.loadState().dnsProtectionScope == scope else { throw Failure("退出丢失保护范围") }

            DNSFixture.events = []
            DNSModel.fixtureNetwork = DNSNetwork()
            let next = AppSession(environment: env)
            let dns = next.dns
            try await waitFor("离线启动未等待网络") { dns.protection == .waitingForNetwork }
            let bar = WaylineMenu(session: next)
            bar.trackDNSMenu(true)
            try bar.checkDNS(.mixed, enabled: true, detail: DNSPage.protectionStatus(.waitingForNetwork).title)
            bar.trackDNSMenu(false)
            guard DNSFixture.events.isEmpty else { throw Failure("离线启动提前接管") }
            DNSFixture.healthy = scope != "system"
            connect(next, online)
            if scope == "system" {
                try await waitFor("未等待上游恢复") { dns.protectionError != nil }
                guard !DNSFixture.events.contains("publish") else { throw Failure("预检失败仍接管") }
                DNSFixture.healthy = true
                DNSChannel.wake()
            }
            try await waitFor("重启后未恢复保护") { dns.running && !dns.busy }
            guard DNSFixture.events == (scope == "system" ? ["start-system", "publish"] : ["start-core"])
                else { throw Failure("重复启动或扩大接管范围") }

            DNSFixture.failRequest = true
            connect(next, DNSNetwork())
            try await waitFor("离线进程退出后未等待网络") { !dns.running && dns.protection == .waitingForNetwork }
            var conflict = online
            conflict.conflict = true
            DNSFixture.events = []
            connect(next, conflict)
            try await waitFor("未报告外部接管冲突") { !dns.busy && dns.protectionError != nil }
            guard !DNSFixture.events.contains("publish") else { throw Failure("覆盖了外部 DNS") }
            connect(next, online)
            try await waitFor("冲突消失后未自动恢复") { dns.running }
            connect(next, DNSNetwork())
            try await waitFor("未显示等待网络") { dns.protection == .waitingForNetwork }
            dns.toggle()
            try await waitFor("未关闭等待中的保护") { !dns.busy && !dns.switchedOn }
            connect(next, online)
            guard try files.loadState().dnsProtectionScope == nil, dns.protection == .off,
                  AppSession(environment: env).dns.protection == .off else { throw Failure("主动关闭后再次开启") }
        }
        // A saved core-only request must never expand to the whole system.
        var state = try files.loadState()
        state.dnsProtectionScope = "core"
        try files.saveState(state)
        DNSFixture.events = []
        let mismatched = AppSession(environment: env)
        guard mismatched.dns.protection == .off else { throw Failure("自动扩大了接管范围") }

        var settings = try files.loadSettings()
        settings.general.proxyStartup = .restorePrevious
        try files.saveSettings(settings, login: nil)
        state.dnsProtectionScope = "system"
        state.lastProxyState = .tun
        state.cleanExit = true
        try files.saveState(state)
        // A remembered system resolver must wait for the initial TUN check.
        var cold = env
        let client = IsolatedCaptureClient()
        await client.failHealth(.tunRecovery)
        let capture = SystemCapture(client: client)
        cold.capture = capture
        cold.runtime = RuntimeSession(bridge: MockBridge())
        state.cleanExit = false
        try files.saveState(state)
        let interrupted = AppSession(environment: cold)
        interrupted.dns.observeNetwork(online, pathChanged: true)
        try await waitFor("未检查旧 TUN") { capture.tunUncertain }
        guard DNSFixture.events.isEmpty, !interrupted.dns.busy else { throw Failure("冷启动时抢先发布系统 DNS") }
        await client.failHealth(nil)
        await capture.manage(.check)
        try await waitFor("清理后未恢复系统 DNS") { interrupted.dns.running }
        await interrupted.dns.stop()
        DNSFixture.events = []
        state.cleanExit = true
        try files.saveState(state)
        env.makePowerSession = {
            let power = PowerSession(step: .zero) {}
            power.connectLocal(start: {}, stop: {})
            power.acquire = {}
            power.launchTUN = { DNSFixture.events.append("attach") }
            power.releaseTUN = { DNSFixture.events.append("detach") }
            return power
        }
        let restored = AppSession(environment: env)
        let power = restored.overview.power
        try await waitFor("启动未优先恢复 TUN") { power.usingTUN && restored.dns.resumeHint != nil }
        guard DNSFixture.events == ["attach"], restored.dns.protection == .managedByTUN else {
            throw Failure("启动时重复接管 DNS")
        }
        power.stop()
        await power.waitUntilStopped()
        try await waitFor("重启后关闭 TUN 未恢复独立保护") { restored.dns.running }
        guard DNSFixture.events == ["attach", "detach", "start-system", "publish"] else {
            throw Failure("启动后恢复顺序错误")
        }
        DNSFixture.registrationChanged = true
        DNSChannel.wake()
        try await waitFor("未发现外部修改") { restored.dns.protectionError != nil && !restored.dns.busy }
        DNSFixture.registrationChanged = false
        DNSFixture.events = []
        connect(restored, DNSNetwork())
        connect(restored, online)
        guard restored.dns.protection == .off, DNSFixture.events.isEmpty else {
            throw Failure("重新接管已被外部修改的登记")
        }
        restored.dns.cancelRecovery()
        guard try files.loadState().dnsProtectionScope == nil else { throw Failure("未取消下次启动恢复") }
        await restored.dns.stop()
        print("PASS DNS cold start, offline recovery, preflight, conflict, cancellation and TUN priority")
    }

    static func dnsServiceRequest() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); DNSModel.fixtureNetwork = nil; DNSFixture.events = [] }
        let client = IsolatedCaptureClient(registration: .absent)
        await client.failHealth(.installation)
        var env = AppEnvironment.preview
        env.runtime = RuntimeSession(bridge: MockBridge())
        env.capture = SystemCapture(client: client)
        env.dnsFiles = DNSFiles(root: root)
        env.dnsHelper = HelperClient { _ in preconditionFailure() }
        DNSModel.fixtureNetwork = DNSNetwork()
        DNSModel.fixtureNetwork?.service = "en0"
        let session = AppSession(environment: env)
        guard let access = session.overview.serviceAccess else { throw Failure("DNS 缺少服务入口") }
        let dns = session.dns
        dns.change { $0.scope = "core" }
        dns.toggle()
        try await waitFor("内核 DNS 未直接开启") { dns.running && !dns.busy }
        guard access.target == nil else { throw Failure("内核 DNS 请求了安装服务") }
        await dns.stop()
        DNSFixture.events = []
        dns.change { $0.scope = "system" }
        let bar = WaylineMenu(session: session)
        try bar.pressCapture(String(localized: "DNS 保护", table: "DNS"))
        try await waitFor("菜单栏未请求系统 DNS 授权") { access.showing && !access.busy }
        guard access.target == .dns, DNSFixture.events.isEmpty else { throw Failure("系统 DNS 提前发布") }
        access.cancel()
        access.dismissed()
        dns.toggle()
        try await waitFor("DNS 页面未请求授权") { access.showing && !access.busy }
        access.check(.install)
        try await waitFor("系统 DNS 授权未完成") { !access.showing && !access.busy }
        access.dismissed()
        try await waitFor("授权后未开启系统 DNS") { dns.running && !dns.busy }
        guard DNSFixture.events == ["start-system", "publish"], await client.maintenance == ["install"] else {
            throw Failure("系统 DNS 重复安装或启动")
        }
        dns.toggle()
        try await waitFor("系统 DNS 未关闭") { !dns.switchedOn && !dns.busy }
        guard access.target == nil else { throw Failure("关闭 DNS 时触发了授权") }
        dns.enable()
        try await waitFor("无法重启系统 DNS") { dns.running && !dns.busy }
        _ = try await dns.prepareForTUN()
        await client.failHealth(.recovery)
        await access.capture.manage(.check)
        guard access.capture.proxyUncertain, !access.capture.tunUncertain else { throw Failure("系统代理状态未隔离") }
        dns.finishTUN(resume: true)
        try await waitFor("无关的系统代理清理吞掉 DNS 恢复") { dns.running && !dns.busy }
        await client.failHealth(nil)
        await access.capture.manage(.check)
        DNSFixture.failRelease = true
        _ = await session.stopNetworking()
        guard !session.networkReleased else { throw Failure("DNS 撤销超时却允许正常退出或维护") }
        DNSFixture.failRelease = false
        _ = await session.stopNetworking()
        guard session.networkReleased else { throw Failure("未复核旧 DNS 登记") }
    }

    static func dnsAddressRepair() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let files = DNSFiles(root: root)
        var env = AppEnvironment.preview
        env.dnsFiles = files
        env.dnsHelper = HelperClient { _ in preconditionFailure() }
        DNSModel.fixtureNetwork = DNSNetwork()
        DNSModel.fixtureNetwork?.service = "en0"
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 750, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "DNS · 模拟模式未接管网络"
        defer {
            window.orderOut(nil)
            DNSModel.fixtureNetwork = nil
            DNSFixture.events = []
            try? FileManager.default.removeItem(at: root)
        }
        var old = DNSSettings()
        old.scope = "core"
        old.bootstrap = "127.000.0.1"
        old.servers[0].bootstrap = "127.000.0.2"
        try FileManager.default.createDirectory(at: root.appending(path: "DNS"), withIntermediateDirectories: true)
        try JSONEncoder().encode(old).write(to: root.appending(path: "DNS/settings.json"))
        let session = AppSession(environment: env)
        let dns = session.dns
        func save(_ editor: DNSEditor) async throws {
            let host = NSHostingView(rootView: editor.waylineTheme(.standard))
            window.contentView = host
            window.setContentSize(host.fittingSize)
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(200))
            let before = dns.settings
            guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1),
                host.performKeyEquivalent(with: key) else { throw Failure("无法保存 DNS 编辑") }
            try await waitFor("分步修正 DNS 未生效") { dns.settings != before }
            guard try files.read() == dns.settings else { throw Failure("DNS 修正未写入磁盘") }
        }
        var server = dns.settings.servers[0]
        server.bootstrap = "127.0.0.2"
        try await save(DNSEditor(model: dns, panel: .server(server)))
        dns.enable()
        guard dns.settings.servers[0].bootstrap == "127.0.0.2", !dns.busy, !dns.switchedOn,
              case .settings = dns.notice, DNSFixture.events.isEmpty else { throw Failure("未修完的 DNS 已启动") }
        try await save(DNSEditor(model: dns, testBootstrap: "127.0.0.1"))
        dns.enable()
        try await waitFor("修正后无法恢复 DNS") { dns.running }
        await dns.stop()
        guard dns.settings.bootstrap == "127.0.0.1", DNSFixture.events == ["start-core", "stop"] else {
            throw Failure("DNS 恢复次数不符")
        }
        print("PASS DNS editor incremental repair, withheld activation and recovery")
    }

    static func dnsHandoff() async throws {
        try await dnsAddressRepair()
        try await dnsServiceRequest()
        try await dnsAutoRecovery()
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); DNSModel.fixtureNetwork = nil }
        var env = AppEnvironment.preview
        env.dnsFiles = DNSFiles(root: root)
        env.dnsHelper = HelperClient { _ in preconditionFailure() }
        env.runtime = RuntimeSession(bridge: MockBridge())
        DNSModel.fixtureNetwork = DNSNetwork()
        DNSModel.fixtureNetwork?.service = "en0"
        let session = AppSession(environment: env)
        let dns = session.dns, model = session.overview, power = model.power
        let bar = WaylineMenu(session: session)
        guard let local = model.local else { throw Failure("缺少隔离会话") }
        let name = String(localized: "DNS 保护", table: "DNS")
        let tun = String(localized: "TUN 模式")
        power.acquire = {}
        power.launchTUN = {
            let (_, network) = try await dns.prepareForTUN()
            DNSFixture.events.append("attach")
            if DNSFixture.rejectTUN { throw TUNStartupFailure.stack }
            local.simulateTUN(.managedByTUN, network: network)
        }
        power.releaseTUN = {
            DNSFixture.events.append("detach")
            local.simulateTUN(.off)
        }
        model.settings.update { $0.proxy.keepRunningWhenDisabled = false }
        try await waitFor("配置未就绪") { model.effective != nil }
        bar.trackDNSMenu(true)
        defer { bar.trackDNSMenu(false) }
        func settled(_ message: String, _ ready: () -> Bool) async throws {
            try await waitFor(message, until: ready)
            try await Task.sleep(for: .milliseconds(30))
        }
        try bar.checkDNS(.off, enabled: true, detail: DNSPage.protectionStatus(.off).title)
        try bar.pressCapture(tun)
        try await settled("无保护时未挂载") { power.usingTUN }
        guard dns.resumeHint == nil else { throw Failure("无故承诺恢复") }
        try bar.pressCapture(tun)
        await power.waitUntilStopped()
        guard !dns.running, !dns.busy else { throw Failure("无故开启独立保护") }
        for scope in ["system", "core"] {
            NSApp.appearance = NSAppearance(named: scope == "system" ? .aqua : .darkAqua)
            dns.change { $0.scope = scope }
            try bar.pressCapture(name)
            try await settled("菜单未开启保护") { dns.running }
            if scope == "core" {
                try bar.checkDNS(.mixed, enabled: true, detail: DNSPage.protectionStatus(.waiting).title)
            } else {
                try bar.checkDNS(.on, enabled: true, detail: dnsScopes[scope]!)
            }
            DNSFixture.events = []
            try bar.pressCapture(tun)
            try await settled("未接管 DNS") { power.usingTUN }
            try bar.checkDNS(.on, enabled: false, detail: DNSPage.protectionStatus(.managedByTUN).title)
            guard dns.resumeHint?.contains(dnsScopes[scope]!) == true, !dns.running,
                  DNSFixture.events == (scope == "system" ? ["release","stop","attach"] : ["stop","attach"]) else {
                throw Failure("未先释放独立保护或恢复提示错误")
            }
            try bar.pressCapture(tun)
            try await settled("未恢复原有范围") { dns.running && !power.usingTUN }
            guard dns.settings.scope == scope, DNSFixture.events.contains("detach"),
                  DNSFixture.events.filter({ $0.hasPrefix("start-") }) == ["start-" + scope] else {
                throw Failure("恢复范围或次数错误")
            }
            try bar.pressCapture(name)
            try await settled("无法独立关闭保护") { !dns.busy }
        }
        NSApp.appearance = nil
        dns.change { $0.scope = "system" }
        dns.toggle()
        try await settled("无法开启系统保护") { dns.running }
        DNSFixture.events = []
        dns.change { $0.fake = true }
        try bar.pressCapture(tun)
        try await settled("预检未失败") { power.phase == .failed }
        guard dns.running, DNSFixture.events.isEmpty else { throw Failure("预检失败中断了保护") }
        dns.change { $0.fake = false }
        DNSFixture.failRelease = true
        try bar.pressCapture(tun)
        try await settled("未报告撤销失败") { power.phase == .failed && dns.protectionError != nil }
        guard DNSFixture.events == ["release","stop"] else { throw Failure("释放失败后仍然接管") }
        DNSFixture.failRelease = false
        dns.change { $0.scope = "core" }
        dns.toggle()
        try await settled("无法重启") { dns.running }
        DNSFixture.rejectTUN = true
        DNSFixture.events = []
        try bar.pressCapture(tun)
        try await settled("挂载失败后未恢复") { power.phase == .failed && dns.running && !DNSFixture.events.isEmpty }
        guard DNSFixture.events == ["stop","attach","start-core"] else { throw Failure("挂载失败后重复恢复") }
        DNSFixture.rejectTUN = false
        try bar.pressCapture(tun)
        try await settled("重试 TUN 失败") { power.usingTUN }
        DNSFixture.failStart = true
        try bar.pressCapture(tun)
        try await settled("未报告恢复失败") { dns.restoreFailed && !dns.busy }
        try bar.checkDNS(.off, enabled: true, detail: String(localized: "恢复失败 · 重试", table: "MenuBar"))
        DNSFixture.failStart = false
        try bar.pressCapture(name)
        try await settled("手动重试失败") { dns.running }
        DNSFixture.conflictOnStop = true
        DNSFixture.events = []
        try bar.pressCapture(tun)
        try await settled("未在释放后重新检查网络") { power.phase == .failed && !dns.busy }
        guard !dns.running, DNSFixture.events == ["stop"], dns.resumeHint == nil else {
            throw Failure("网络冲突后仍接管或恢复")
        }
        DNSFixture.conflictOnStop = false
        DNSModel.fixtureNetwork = DNSNetwork()
        DNSModel.fixtureNetwork?.service = "en0"
        dns.toggle()
        try await settled("冲突消失后无法开启保护") { dns.running }
        try bar.pressCapture(tun)
        try await settled("退出前无法挂载") { power.usingTUN }
        await power.releaseTUN?()
        guard dns.protection == .restoringTUN, !dns.running, !dns.busy else {
            throw Failure("内部卸载提前恢复了独立保护")
        }
        try await power.launchTUN?()
        guard dns.resumeHint != nil, !dns.running else { throw Failure("内部重挂丢失了恢复范围") }
        power.lostTUN()
        local.simulateTUN(.off)
        guard !dns.running, !dns.busy, dns.resumeHint == nil else { throw Failure("中断后自动恢复") }
        power.stop()
        await power.waitUntilStopped()
        dns.toggle()
        try await settled("中断后无法开启保护") { dns.running }
        try bar.pressCapture(tun)
        try await settled("无法重新挂载") { power.usingTUN }
        await dns.stop()
        power.stop()
        await power.waitUntilStopped()
        guard !dns.running, !dns.busy else { throw Failure("退出后恢复了保护") }
        print("PASS DNS menu, live state, handoff, release failure, rollback, retry and quit · " + name)
    }
}
