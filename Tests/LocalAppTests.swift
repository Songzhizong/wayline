
import WaylineBridgeMihomo
import WaylinePersistence
import WaylineRuntime

// Optional real-engine session in a disposable, locally signed app bundle.
private extension MenuSessionTests {
    static func ruleDiagnostic() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        var environment = AppEnvironment.localTest
        environment.runtime = AppEnvironment.bundledRuntime(root: root)
        environment.repository = SubscriptionFiles(data: root, subscriptions: root.appending(path: "sources"))
        let session = AppSession(environment: environment)
        let model = session.overview
        let url = root.appending(path: "sample.yaml")
        try Data("rules: ['NETWORK,UDP,REJECT', 'DOMAIN-REGEX,[marker,REJECT', 'MATCH,DIRECT']".utf8).write(to: url)
        await session.subscriptions.importFiles([url])
        try await waitFor("未读取示例配置") { model.configurations.count == 1 }
        model.profile = model.configurations[0].key
        model.mode = .rule
        guard let port = Int(CommandLine.arguments[2]) else { throw Failure("缺少测试端口") }
        model.settings.update { $0.proxy.mixedPort.port = port }
        try await waitFor("规则未排入候选") {
            model.effective?.rules?.rows.count == 2 && model.isCurrent(model.generation, store: session.subscriptions)
        }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1100, height: 720),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: MainWindow(session: session))
        window.contentView = host
        window.orderBack(nil)
        model.settings.startLocal()
        try await waitFor("未收到内核诊断") { model.local?.message != nil || model.local?.status != nil }
        let english = CommandLine.arguments[3] == "en"
        let expected = english ? "Original rule 2 failed core validation." : "原始规则第 2 条未通过内核校验。"
        guard model.local?.status == nil, model.local?.message == expected else {
            await model.local?.stop()
            throw Failure("规则来源、区段序号或本地化错误")
        }
        for (appearance, width) in [(NSAppearance.Name.aqua, 1100.0), (.darkAqua, 900.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 620))
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1 else { throw Failure("规则错误提示超出窗口") }
        }
        window.selectNextKeyView(nil)
        guard window.firstResponder !== window else { throw Failure("键盘焦点未进入窗口") }
        print("PASS localized rule diagnostic, no listener, light and dark window")
        let invalid = model.profile
        let valid = root.appending(path: "valid.yaml")
        try Data("""
        proxy-groups:
          - {name: Sample, type: select, proxies: [REJECT, DIRECT]}
          - {name: Spare, type: select, proxies: [DIRECT, REJECT]}
        rules: ['MATCH,Sample']
        """.utf8).write(to: valid)
        await session.subscriptions.importFiles([valid])
        try await waitFor("未读取第二份配置") { model.configurations.count == 2 }
        guard let good = model.configurations.first(where: { $0.key != invalid }) else { throw Failure("配置缺失") }
        model.profile = good.key
        try await waitFor("未准备可用配置") {
            model.current?.defaultOutlet != nil && model.effective != nil && model.configuredGroups.count == 2 &&
            model.isCurrent(model.generation, store: session.subscriptions)
        }
        let groups = model.configuredGroups
        model.settings.updateState { state in
            state.mockSelections[good.key] = [groups[0].id: "removed", groups[1].id: "removed"]
        }
        try await waitFor("未提示当前手选失效") { model.compositionIssue == .group("Sample") }
        model.settings.startLocal()
        try await waitFor("失效手选未阻止启动") { model.power.phase == .failed && model.local?.status == nil }
        let proxies = NSHostingView(rootView: ProxiesView(model: model, layout: ProxyLayout(width: 1040))
            .background(Color(nsColor: .windowBackgroundColor)).waylineTheme(.standard))
        proxies.sizingOptions = []
        window.contentView = proxies
        window.setContentSize(.init(width: 1040, height: 620))
        let bar = WaylineMenu(session: session)
        func repair(_ group: ProxyGroup) async throws {
            model.browsing[good.key] = group.id
            try await Task.sleep(for: .milliseconds(250))
            proxies.layoutSubtreeIfNeeded()
            let snapshot = model.proxies
            let label = String(localized: "请重新选择", table: "Proxies")
            guard snapshot.selectionLabel(group) == label else { throw Failure("代理页误用了默认成员") }
            if let folder = ProcessInfo.processInfo.environment["WAYLINE_OVERVIEW_PREVIEW"],
               let rep = proxies.bitmapImageRepForCachingDisplay(in: proxies.bounds) {
                proxies.cacheDisplay(in: proxies.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder)
                    .appendingPathComponent("pin-\(group.name)-\(english).png"))
            }
            try bar.reselect(group, label: label)
            try await waitFor("未保存重新选择的成员") {
                model.settings.state.mockSelections[good.key]?[group.id] == ProxyMember.reject.id && model.effective != nil
            }
        }
        try await repair(groups[0])
        model.settings.startLocal()
        try await waitFor("未启动可用配置") { model.power.phase == .localOnly && session.dns.routes["main"] != nil }
        try await repair(groups[1])
        guard model.local?.status != nil else { throw Failure("重选备用成员后服务停止") }
        print("PASS missing active pin, proxy window, menu repair, startup and spare re-selection")
        window.contentView = host
        let previous = session.dns.routeSnapshot
        let revision = model.local?.status?.revision
        model.profile = invalid
        try await waitFor("未拒绝错误候选") {
            model.local?.applying == false && model.local?.message != nil && model.current?.key == invalid
        }
        guard case .failed(let reason) = model.ruleApplyStatus, reason == model.local?.message else {
            await model.local?.stop()
            throw Failure("旧版本仍在运行时不应把失败的配置显示为已应用")
        }
        let retained = session.dns.routeSnapshot == previous && model.local?.status?.revision == revision
        await model.local?.stop()
        guard retained, session.dns.routes.isEmpty else { throw Failure("拒绝候选或停止后主要出口映射错误") }
        print("PASS rejected profile retains verified DNS primary, stop withdraws it")
    }

    static func serviceCandidate(_ port: Int) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let services = root.appending(path: "Services")
        try FileManager.default.createDirectory(at: services, withIntermediateDirectories: true)
        let app = Bundle.main.bundleURL
        try FileManager.default.copyItem(at: app.deletingLastPathComponent().appending(path: "pending.json"),
                                         to: services.appending(path: "pending.json"))
        // Never contact the upstream endpoint with a test key.
        try JSONEncoder().encode(Date()).write(to: services.appending(path: "checked"))
        let files = PersonalFiles(directory: root.appending(path: "Data"))
        var row = PersonalRule()
        row.name = "示例规则"
        row.serviceIDs = ["openai"]
        row.exit = .reject
        let user = try files.load().0.replacingRules([row])
        let digest = try files.save(user, expected: nil)
        let bridge = MihomoBridge(executable: app.appending(path: "Contents/Helpers/WaylineCore"),
                                  expectedSHA256: try Data(contentsOf: app.appending(path: "Contents/Resources/Core.sha256")),
                                  lockDirectory: root)
        var environment = AppEnvironment.localTest
        environment.personalFiles = files
        environment.tunBridge = bridge
        let session = AppSession(environment: environment)
        let model = session.overview
        try await waitFor("候选读取或初始组合失败") { model.effective != nil && model.serviceLibrary?.pending == true }
        let stamp = model.generation
        guard let local = model.local, model.settings.update({
            $0.kernel.automaticServices = false
            $0.kernel.serviceIntervalDays = .daily
        }), model.isCurrent(stamp, store: session.subscriptions) else { throw Failure("检查间隔改变了当前配置") }
        let missing = try JSONDecoder().decode(RoutingServices.self, from: Data(#"{"version":1,"entries":{}}"#.utf8))
        do {
            try await local.preflight(user.binding(missing), generation: stamp, using: bridge)
            throw Failure("缺失服务的候选通过了预检")
        } catch ConfigurationComposer.Issue.personal(let failure)
            where failure.id == row.id && failure.reason == .services(["openai"]) {}
        guard model.personal.value.services.official == user.services.official,
              model.settings.update({ $0.proxy.mixedPort.port = port }) else { throw Failure("预检失败后有效版本已变化") }
        model.settings.startLocal()
        try await waitFor("服务候选启动超时") { model.power.phase == .localOnly || model.power.phase == .failed }
        let active = local.status != nil && model.settings.activeCapture == nil
        model.settings.stopPower()
        await model.power.waitUntilStopped()
        let (saved, unchanged) = try files.load()
        guard active, unchanged == digest, saved.ruleSet.revision == user.ruleSet.revision,
              saved.services.official != user.services.official, model.serviceLibrary?.pending == false,
              model.effective?.serviceRevision == saved.services.revision,
              saved.rules.first?.serviceAddresses == ["+.example.org"] else { throw Failure("候选生效或版本绑定失败") }
        print("PASS signed service candidate, preflight rejection, local-only startup and persisted effective revision")
    }

    static func choiceRecovery() async throws {
        let args = CommandLine.arguments
        guard let port = Int(args[3]), let a = Int(args[4]), let b = Int(args[5]) else { throw Failure("缺少回环端口") }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let sources = root.appending(path: "Sources")
        let state = root.appending(path: "State")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = SettingsFiles(directory: state)
        var environment = AppEnvironment.localTest
        environment.settingsRepository = settings
        environment.repository = SubscriptionFiles(data: root, subscriptions: sources)
        let contents = Bundle.main.bundleURL.appending(path: "Contents")
        var bridge = MihomoBridge(executable: contents.appending(path: "Helpers/WaylineCore"),
                                  expectedSHA256: try Data(contentsOf: contents.appending(path: "Resources/Core.sha256")),
                                  lockDirectory: root)
        let armed = root.appending(path: "restore.yaml")
        bridge.beforeListenerStop = {
            guard FileManager.default.fileExists(atPath: armed.path),
                  let entries = try? FileManager.default.contentsOfDirectory(atPath: sources.path),
                  let owner = entries.first(where: { UUID(uuidString: $0) != nil }) else { return }
            let file = sources.appending(path: owner + "/Providers/members.yaml")
            // The candidate has no usable data. Only restoration sees the deletion.
            if FileManager.default.fileExists(atPath: file.path) {
                precondition(rename(file.path, root.appending(path: "previous.yaml").path) == 0)
            } else {
                precondition(rename(armed.path, file.path) == 0)
            }
        }
        environment.runtime = RuntimeSession(bridge: bridge)
        let session = AppSession(environment: environment)
        let model = session.overview
        let url = root.appending(path: "sample.yaml")
        try Data("""
        proxy-providers: {Pool: {type: file, path: members.yaml}}
        proxy-groups: [{name: Pick, type: select, use: [Pool], default-selected: A}]
        rules: ['MATCH,Pick']
        """.utf8).write(to: url)
        await session.subscriptions.importFiles([url])
        try await waitFor("未读入本地配置") { model.configurations.count == 1 }
        let key = model.configurations[0].key
        let directory = sources.appending(path: key + "/Providers")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func publish(_ both: Bool) throws {
            var yaml = "proxies:\n"
            if both { yaml += " - {name: B, type: socks5, server: 127.0.0.1, port: \(b)}\n" }
            yaml += " - {name: A, type: socks5, server: 127.0.0.1, port: \(a)}\n"
            try Data(yaml.utf8).write(to: directory.appending(path: "members.yaml"), options: .atomic)
        }
        func check(_ path: String) throws {
            FileHandle.standardOutput.write(Data((path + "\n").utf8))
            guard readLine() == "ok" else { throw Failure("未确认实际出口") }
        }
        try publish(true)
        model.profile = key
        model.mode = .rule
        model.settings.update { $0.proxy.mixedPort.port = port }
        try await waitFor("未准备候选") { model.effective != nil && model.configuredGroups.count == 1 }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1060, height: 680),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: MainWindow(session: session))
        window.contentView = host
        window.orderBack(nil)
        session.navigation.destination = .proxies
        model.settings.startLocal()
        let id = model.configuredGroups[0].id
        guard let local = model.local else { throw Failure("缺少测试内核") }
        try await waitFor("未加载实际成员") { local.verifiedRevision != nil && model.providerGroups[id]?.liveSelection == true }
        let bar = WaylineMenu(session: session)
        let snapshot = model.proxies
        let group = model.providerGroups[id]!
        guard let choice = group.members.first(where: { $0.name == "B" }) else { throw Failure("缺少成员") }
        try check("A")
        try bar.pickMember("B", current: "A")
        try await waitFor("未保存手选") { local.verifiedRevision != nil && model.settings.state.mockSelections[key]?[id] == choice.id }
        try check("B")
        try publish(false)
        try await waitFor("删除未恢复默认") { local.verifiedRevision != nil && model.selectionNotice != nil && model.settings.state.mockSelections[key]?[id] == nil }
        let disk = try settings.loadState()
        guard disk.mockSelections[key]?[id] == nil, disk.recentChoices?[key]?[id]?.first?.id == choice.id,
              model.selectionNotice?.contains(args[6] == "en" ? "using its default" : "已恢复默认选择") == true,
              model.selectionNotice?.contains("Pick · A") == true else { throw Failure("默认提示或持久化不一致") }
        for (appearance, width) in [(NSAppearance.Name.aqua, 1060.0), (.darkAqua, 900.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 620))
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1 else { throw Failure("手选提示超出窗口") }
            if let folder = ProcessInfo.processInfo.environment["WAYLINE_OVERVIEW_PREVIEW"],
               let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder)
                    .appendingPathComponent("default-\(args[6])-\(Int(width)).png"))
            }
        }
        // The already-open menu still references B. Its action must fail,
        // even though the group now has a working default.
        model.select(choice, in: group, using: snapshot)
        guard model.choiceFailure == RuntimeFailure.providerSelection.localizedDescription,
              model.requestedGroups.isEmpty, try settings.loadState().mockSelections[key]?[id] == nil else {
            throw Failure("迟到的切换被误报为成功")
        }
        try check("A")
        try publish(true)
        let old = local.status?.session
        await local.schedule(restart: true)?.value
        try await waitFor("重启未读取默认") {
            local.verifiedRevision != nil && local.status?.session != old && model.providerGroups[id]?.members.count == 2
        }
        try check("A")
        // Force only state.json persistence to fail. The previous graph must win.
        let backup = state.appending(path: "state.json.bak")
        if FileManager.default.fileExists(atPath: backup.path) {
            try FileManager.default.moveItem(at: backup, to: root.appending(path: "previous.bak"))
        }
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        let previous = local.status?.revision
        try bar.pickMember("B", current: "A")
        try await waitFor("未回滚手选") {
            model.settings.errorMessage != nil && local.verifiedRevision != nil && local.status?.revision != previous &&
            model.requestedGroups.isEmpty && model.settings.state.mockSelections[key]?[id] == nil
        }
        guard try settings.loadState().mockSelections[key]?[id] == nil else { throw Failure("保存失败后状态错误") }
        try check("A")
        try FileManager.default.removeItem(at: backup)
        try await waitFor("未重新加载成员") { model.providerGroups[id]?.members.count == 2 }
        try bar.pickMember("B", current: "A")
        try await waitFor("重选未持久化") { local.verifiedRevision != nil && model.settings.state.mockSelections[key]?[id] == choice.id }
        guard try settings.loadState().mockSelections[key]?[id] == choice.id, model.selectionNotice == nil else { throw Failure("重选未生效") }
        try check("B")
        let prior = local.status?.session
        try Data("proxies: [{name: A, type: socks5, server: 127.0.0.1, port: \(a)}]".utf8).write(to: armed)
        await local.schedule(restart: true)?.value
        guard let restored = local.status, restored.session != prior, restored.removedChoices[id] == choice.id else {
            throw Failure("恢复旧图未确认删除")
        }
        try check("A")
        try await waitFor("恢复后仍保存旧手选") {
            model.settings.state.mockSelections[key]?[id] == nil && model.selectionNotice?.contains("Pick · A") == true
        }
        guard try settings.loadState().mockSelections[key]?[id] == nil else { throw Failure("恢复后未清除磁盘手选") }
        try publish(true)
        await local.schedule(restart: true)?.value
        try await waitFor("恢复后未完成冷启") {
            local.verifiedRevision != nil && local.status?.session != restored.session && model.providerGroups[id]?.members.count == 2
        }
        try check("A")
        await local.stop()
        print("PASS signed app selection recovery", args[6])
    }

    static func localApp() async throws {
        if CommandLine.arguments.contains("--choice-recovery") { return try await choiceRecovery() }
        if CommandLine.arguments.contains("--service-candidate"), let port = Int(CommandLine.arguments.last ?? "") {
            return try await serviceCandidate(port)
        }
        if CommandLine.arguments.contains("--check-bind") {
            let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
            var environment = AppEnvironment.localTest
            let sharing = CommandLine.arguments.contains("--share-lan")
            if sharing {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                environment.settingsRepository = SettingsFiles(directory: root, legacyRates: false)
            }
            defer { if sharing { try? FileManager.default.removeItem(at: root) } }
            let session = AppSession(environment: environment)
            let model = session.overview
            try await waitFor("等待本地代理配置") { model.effective != nil }
            guard let port = Int(CommandLine.arguments[3]),
                  model.settings.update({ $0.proxy.mixedPort.port = port }) else { throw Failure("预览设置无效") }
            if sharing {
                let login = try ProxyLogin(username: "test", password: UUID().uuidString)
                guard model.settings.saveProxy(model.settings.settings.proxy, newLogin: login) else {
                    throw Failure("未保存临时认证")
                }
            }
            model.settings.startLocal()
            try await waitFor("本地启动超时") { model.power.phase == .localOnly || model.power.phase == .failed }
            if CommandLine.arguments.contains("--occupied") {
                guard model.power.phase == .failed, model.local?.status == nil,
                      model.settings.portBlock?.target == .local,
                      model.settings.portBlock?.report.results == [.mixed: .occupied] else {
                    throw Failure("未报告混合端口冲突")
                }
            } else {
                guard model.local?.status?.listeners.mixedPort.port == port,
                      model.settings.portBlock == nil else { throw Failure("立即重开失败") }
            }
            if sharing {
                let editor = session.proxyEditor
                let view = ProxySettingsView(editor: editor, networks: session.lanNetworks).environment(session.feedback)
                let window = NSWindow(contentViewController: NSHostingController(rootView: view))
                window.isReleasedWhenClosed = false
                window.setContentSize(NSSize(width: 720, height: 650))
                window.orderBack(nil)
                defer { window.close() }
                for enabled in [true, false] {
                    editor.allowLan = enabled
                    window.contentView?.layoutSubtreeIfNeeded()
                    guard let plan = editor.listeners, await editor.saveWarnings(for: plan).isEmpty else {
                        throw Failure("切换局域网共享时误报本机端口占用")
                    }
                    session.feedback.saveCurrent(.proxy)
                    try await waitFor("局域网监听未按保存的范围生效") {
                        model.local?.status?.listeners.allowLan == enabled && !editor.changed
                    }
                    guard let listeners = model.local?.status?.listeners, listeners.mixedPort.port == port,
                          model.settings.settings.proxy.credentialID != nil,
                          listeners.credentialID == model.settings.settings.proxy.lanCredentialID,
                          model.local?.status?.udp == true, await model.settings.inspectPorts(plan)?.issues.isEmpty == true
                    else { throw Failure("局域网共享改变端口、认证或误报冲突") }
                    if enabled, let id = listeners.credentialID {
                        let file = root.appending(path: "Credentials/\(id.uuidString).json")
                        let backup = root.appending(path: "saved-login")
                        try FileManager.default.moveItem(at: file, to: backup)
                        await model.settings.refreshCredentials()
                        try await waitFor("认证异常时本机代理未恢复") {
                            model.settings.lanState == .paused &&
                            model.local?.status?.listeners.allowLan == false && model.local?.status?.udp == true
                        }
                        guard model.settings.settings.proxy.lanCredentialID == id else { throw Failure("共享设置丢失") }
                        window.contentView?.layoutSubtreeIfNeeded()
                        try FileManager.default.moveItem(at: backup, to: file)
                        model.settings.retryCredentials()
                        try await waitFor("修复认证后未恢复共享") {
                            model.settings.lanState == .authenticated && model.local?.status?.listeners.lanCredentialID == id
                        }
                    }
                }
                print("PASS signed AppSession: save LAN on and off with an active Mixed listener")
            }
            model.settings.stopPower()
            await model.power.waitUntilStopped()
            return
        }
        guard let relayPort = Int(CommandLine.arguments[2]) else { throw Failure("缺少测试中转端口") }
        try await standaloneMemberService(relayPort)
        try await localChain(relayPort)
        let session = AppSession(environment: .localTest)
        let model = session.overview
        let menu = WaylineMenu(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainWindow(session: session))
        defer { window.close() }
        try await waitFor("等待本地代理配置") { model.effective != nil }
        guard let port = Int(CommandLine.arguments.last ?? ""), model.power.phase == .stopped,
              model.settings.update({ $0.proxy.mixedPort.port = port }) else { throw Failure("预览设置无效") }
        guard model.ruleApplyStatus == .stopped, model.personal.lastRuleSave == nil else {
            throw Failure("未启动的本地预览不应显示已应用或保存事件")
        }
        let startTime = ContinuousClock.now
        try menu.invoke("启动本地代理")
        try await waitFor("本地启动超时") { model.power.phase == .localOnly || model.power.phase == .failed }
        guard let initial = model.local?.status, initial.listeners.mixedPort.port == port,
              model.settings.activeCapture == nil else { throw Failure(model.local?.message ?? "监听未生效") }
        let startLatency = startTime.duration(to: .now)
        for (appearance, size) in [(NSAppearance.Name.aqua, NSSize(width: 1100, height: 720)),
                                   (.darkAqua, NSSize(width: 900, height: 560))] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(size)
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        try menu.verifyLocal()
        guard let webPort = Int(CommandLine.arguments[2]) else { throw Failure("缺少测试网站端口") }
        for limit in [2, 6] {
            let sites = (1...6).map { ServiceTarget("Local \($0)", "http://127.0.0.1:\(webPort)/checks/\(limit)/\($0)") }
            guard model.settings.update({ $0.kernel.speedTest.concurrency = limit }),
                  model.saveTargets(sites) else { throw Failure("检测目标保存失败") }
            guard model.isCurrent(model.generation, store: session.subscriptions), model.canCheck else {
                throw Failure("并发数量变更使运行配置失效")
            }
            model.checks.run(model, targets: model.targets)
            try await waitFor("批量检测超时") { model.checks.pending.isEmpty }
            guard model.checks.results.count == 6,
                  model.checks.results.values.allSatisfy({ $0.code == 204 && $0.exit == NSLocalizedString(Connection.Result.direct.rawValue, comment: "") }) else {
                throw Failure("服务检测未确认直连出口（并发 \(limit)）")
            }
        }
        let sites = model.targets
        try FileHandle.standardOutput.write(contentsOf: Data("LISTENING\n".utf8))
        try await waitFor("未观察到真实回环连接") {
            model.connections.active.contains { $0.exit.result == .direct && $0.uploaded > 0 }
        }
        guard let first = model.connections.active.first(where: { $0.exit.result == .direct && $0.uploaded > 0 }) else {
            throw Failure("未找到回环连接")
        }
        guard first.revision == initial.revision else { throw Failure("连接缺少初始版本") }
        var rule = PersonalRule()
        rule.name = "Local"
        rule.addresses = ["127.0.0.1"]
        rule.exit = .reject
        let editTime = ContinuousClock.now
        try await model.personal.saveRules([rule], revision: model.personal.value.ruleSet.revision)
        try await waitFor("未应用新规则") {
            model.local?.status?.revision != initial.revision || model.local?.message != nil
        }
        guard model.local?.status?.session == initial.session, model.local?.message == nil else {
            let reason = model.local?.message ?? "未保留原会话"
            await model.local?.stop()
            throw Failure(reason)
        }
        try await waitFor("未完成应用") { model.local?.applying == false && model.canCheck }
        guard model.ruleApplyStatus == .applied, model.local?.verifiedRevision == model.local?.status?.revision,
              model.personal.lastRuleSave?.subject == rule.id,
              model.personal.lastRuleSave?.revision == model.personal.value.ruleSet.revision else {
            throw Failure("规则保存记录与内核确认的应用状态不一致")
        }
        let editLatency = editTime.duration(to: .now)
        guard model.checks.stale == Set(sites.map(\.id)) else { throw Failure("旧检测结果未失效") }
        model.checks.run(model, targets: [sites[0]])
        try await waitFor("拒绝规则检测超时") { model.checks.pending.isEmpty }
        guard let denied = model.checks.results[sites[0].id], denied.code == 0,
              !model.checks.stale.contains(sites[0].id) else { throw Failure("检测绕过了个人拒绝规则") }
        guard model.connections.active.contains(where: { $0.id == first.id && $0.revision == initial.revision }) else {
            throw Failure("重载错误覆盖了旧连接")
        }
        try FileHandle.standardOutput.write(contentsOf: Data("RELOADED\n".utf8))
        try await waitFor("旧连接未结束") { model.connections.active.isEmpty }
        model.settings.restartPower()
        try await waitFor("本地重启失败") {
            if let current = model.local?.status { return current.session != initial.session }
            return false
        }
        let stopTime = ContinuousClock.now
        try menu.invoke("停止本地代理")
        guard model.ruleApplyStatus == .unknown else { throw Failure("停止中的旧版本不能确认分流规则已应用") }
        try await waitFor("停止未完成") { model.power.phase == .stopped && model.local?.status == nil }
        guard model.ruleApplyStatus == .stopped else { throw Failure("停止后未恢复规则保存状态") }
        let stopLatency = stopTime.duration(to: .now)
        try await systemCapture(port: port)
        print("AppSession menu start \(startLatency), rule save to applied \(editLatency), menu stop \(stopLatency)")
        try FileHandle.standardOutput.write(contentsOf: Data("PASS signed AppSession: simulated TUN chain measurement, cold start, light/dark layout, menu, apply, restart, port replacement, simulated capture, stop\n".utf8))
    }
}

private extension WaylineMenu {
    func verifyLocal() throws {
        menuNeedsUpdate(menu)
        guard !menu.items.contains(where: { !$0.isHidden && $0.title == model.statusTitle + " · " + model.runtimeNotice })
        else { throw MenuSessionTests.Failure("正常运行时仍显示重复状态") }
        for title in ["系统代理", "TUN 模式"] {
            guard menu.item(withTitle: title)?.isEnabled == false else {
                throw MenuSessionTests.Failure("不应开放接管")
            }
        }
    }
}

private extension MenuSessionTests {
    static func standaloneMemberService(_ port: Int) async throws {
        var environment = AppEnvironment.localTest
        environment.previewLibrary = {
            var library = PersonalLibrary()
            library.servers = [.init(yaml: "{name: Sample, type: http, server: 127.0.0.1, port: \(port)}")]
            return library
        }
        let session = AppSession(environment: environment)
        let model = session.overview
        try await waitFor("standalone service node") { model.personal.catalog?.servers.first != nil }
        guard let local = model.local, local.status == nil, let node = model.personal.catalog?.servers.first else {
            throw Failure("expected stopped local proxy")
        }
        let delays = model.nodes.delays
        var target = ServiceTarget("Google", "http://127.0.0.1:34567/generate_204")
        target.expected = 204
        let grid = MemberServiceTest(model: model, target: target, filter: .init())
        guard grid.measure([.node(node)]) else { throw Failure(grid.startFailure) }
        try await waitFor("standalone service request") { !grid.run.running }
        guard grid.row(node.id)?.matches == true, grid.row(node.id)?.result?.code == 204,
              local.status == nil, model.power.phase == .stopped, model.nodes.delays == delays else {
            throw Failure(grid.row(node.id)?.reason ?? "standalone service result or isolation")
        }
        guard grid.measure([.node(node)]) else { throw Failure("standalone retry") }
        grid.run.stop()
        try await waitFor("standalone cancellation") { !grid.run.running }
        guard grid.row(node.id)?.pending == true, local.status == nil else { throw Failure("standalone cancellation") }
        model.nodes.prepare = { _, _ in throw RuntimeFailure.startupTimeout }
        guard grid.measure([.node(node)]) else { throw Failure("standalone failure retry") }
        try await waitFor("standalone failure") { !grid.run.running }
        guard grid.run.message == RuntimeFailure.startupTimeout.localizedDescription,
              grid.row(node.id)?.result == nil, local.status == nil else { throw Failure("standalone error reporting") }
        print("PASS stopped AppSession service test, cancellation, retry and startup failure")
    }

    static func localChain(_ port: Int) async throws {
        var environment = AppEnvironment.localTest
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = BurstRuntime(AppEnvironment.bundledRuntime(root: root))
        environment.runtime = runtime
        environment.previewLibrary = {
            var library = PersonalLibrary()
            for (name, number) in [("Relay", port), ("Exit", 23456)] {
                library.servers.append(.init(yaml: "{name: \(name), type: http, server: \(name == "Relay" ? "relay.example.org" : "127.0.0.1"), port: \(number)}"))
            }
            var path = PersonalLibrary.Chain(name: "Loopback", relay: library.endpoints[0], exit: library.endpoints[1])
            path.testAddress = "http://127.0.0.1:34567/chain-test"
            var extra = PersonalLibrary.Entry(yaml: "{name: Extra, type: http, server: 127.0.0.1, port: \(port)}")
            extra.preferences = .init(mode: .custom, address: "http://127.0.0.1:34567/custom")
            var endpoint = PersonalLibrary.Entry(yaml: "{name: Endpoint, type: http, server: relay.example.org, port: \(port)}")
            endpoint.preferences = .init(mode: .connection)
            library.servers.append(endpoint)
            library.servers.append(extra)
            var unloaded = PersonalLibrary.Chain(name: "Unloaded", relay: extra.id, exit: library.endpoints[1])
            unloaded.configure(.automatic, additional: [.personal(library.endpoints[0])])
            library.chains = [path, unloaded]
            library.groups = [.init(yaml: "{name: Sample, type: select, proxies: [Relay, Loopback, Unloaded, Extra, Endpoint]}")]
            var rule = PersonalRule()
            rule.name = "Sample"
            rule.addresses = ["example.org"]
            rule.exit = .personal(path.id)
            return try library.replacingRules([rule])
        }
        let session = AppSession(environment: environment)
        let model = session.overview
        try await waitFor("回环代理链未加载") { model.personal.catalog?.chains.count == 2 && model.effective != nil }
        guard let chain = model.personal.catalog?.chains.first else { throw Failure("缺少回环代理链") }
        try await verifyMixedMeasurement(session, runtime: runtime, chain: chain)
    }

    static func verifyMixedMeasurement(_ session: AppSession, runtime: BurstRuntime, chain: ProxyNode) async throws {
        let model = session.overview
        guard let local = model.local, let server = model.personal.catalog?.servers.first,
              let port = Int(CommandLine.arguments[3]) else { throw Failure("缺少混合测速环境") }
        let resolver = DNSProcess()
        var settings = DNSSettings()
        settings.servers = []
        settings.primary = []
        settings.bootstrap = ""
        var host = DNSHost()
        host.name = "relay.example.org"
        host.addresses = "127.0.0.1"
        settings.hosts = [host]
        func publish(_ op: String) async throws {
            var request = DNSRequest(op, config: settings, network: .init(), routes: session.dns.routeSnapshot)
            request.canary = "canary.example.org"
            guard try await resolver.send(request).ok else { throw Failure("测试 DNS 未启动") }
        }
        try await publish("start")
        do {
            guard let endpoint = model.personal.catalog?.servers.first(where: { model.personal.servers[$0.id]?.preferences.mode == .connection }),
                  try await model.nodes.measure([endpoint], concurrency: 1) == 1,
                  model.nodes.connections[endpoint.id] == .port, model.nodes.delays[endpoint.id] == nil,
                  runtime.endpointChecks == 0, local.status == nil else {
                throw Failure("停机时未通过临时内核单独检测服务器入口")
            }
            let count = try await model.nodes.measure([chain], concurrency: 1)
            guard count == 1, let result = model.nodes.chainResults[chain.id]?.result,
                  result.relayMS == nil, result.exitMS == nil, result.responseMS != nil,
                  model.power.phase == .stopped else { throw Failure("独立内核未返回链路延迟") }
            func verifyDiagnostic() async throws {
                guard let sample = model.nodes.chainResults[chain.id] else { throw Failure("缺少测速结果") }
                await model.nodes.diagnose(chain, address: sample.address)
                guard let diagnostic = model.nodes.diagnostics[chain.id]?.result,
                      diagnostic.relayMS != nil, diagnostic.exitMS != nil, diagnostic.responseMS != nil,
                      model.nodes.chainResults[chain.id]?.result.relayMS == nil,
                      model.nodes.delays[chain.id] == sample.result.responseMS else {
                    throw Failure("独立诊断未返回两跳耗时或影响了常规延迟，主内核调用次数 \(runtime.measured.count)")
                }
            }
            try await verifyDiagnostic()
            guard model.settings.update({
                $0.proxy.mixedPort.port = port
                $0.kernel.speedTest.url = "http://127.0.0.1:34567/chain-test"
                $0.kernel.speedTest.scope = .all
            }) else { throw Failure("混合测速参数无效") }
            model.settings.startLocal()
            try await waitFor("混合测速主内核未就绪") { local.measurementReady && local.outlets[server.id] != nil }
            try await publish("update")
            let routes = DNSChannel.snapshot()
            let success = try await model.nodes.measure([server, chain, endpoint], concurrency: 2)
            guard success == 3, runtime.endpointChecks == 1, model.nodes.connections[endpoint.id] == .port, runtime.measured.sorted() == [server.id, chain.id].sorted(),
                  DNSChannel.snapshot() == routes, let sample = model.nodes.chainResults[chain.id],
                  sample.result.relayMS == nil, sample.result.exitMS == nil else {
                throw Failure("未开启 TUN 时已加载的节点和代理链应共用主内核测速")
            }
            try await verifyDiagnostic()
            guard runtime.measured.last == chain.id, runtime.measured.count == 3 else {
                throw Failure("已加载的代理链应使用主内核诊断")
            }
            guard let unloaded = model.personal.catalog?.chains.last, let extra = model.personal.catalog?.servers.last,
                  let revision = local.status?.revision, local.outlets[chain.id] != nil,
                  local.outlets[unloaded.id] == nil, local.outlets[extra.id] == nil else {
                throw Failure("隔离代理链加载范围不符")
            }
            try await selectionPreparation(model, runtime: runtime, chain: chain, extra: extra)
            let batch = [unloaded, chain, server, extra]
            let speed = model.settings.settings.kernel.speedTest
            // The offline factory must never be called during a live batch.
            let probe = try await local.measurement(batch, test: nil) { _, _ in
                throw Failure("主内核运行时不应启动独立内核")
            }
            guard let check = probe.chain, try await probe.latency(extra) != nil,
                  try await check(unloaded, sample.address, .latency).responses.count == 2 else {
                throw Failure("主内核未执行独立节点或多中转代理链测速")
            }
            await probe.close()
            // Simulate TUN state only. The signed main core performs real loopback requests.
            local.simulateTUN(.managedByTUN)
            defer { local.simulateTUN(.off) }
            runtime.measured.removeAll()
            let measured = try await model.nodes.measure(batch + [endpoint], concurrency: 4)
            let summary = model.nodes.summary(for: batch, speed: speed)
            guard measured == batch.count + 1, runtime.endpointChecks == 2, model.nodes.connections[endpoint.id] == .port,
                  model.nodes.delays[endpoint.id] == nil, runtime.measured.sorted() == batch.map(\.id).sorted(),
                  let live = model.nodes.chainResults[chain.id], live.result.responseMS != nil,
                  live.result.relayMS == nil, live.result.exitMS == nil,
                  model.nodes.chainResults[unloaded.id]?.result.responses.count == 2,
                  summary.count == batch.count, summary.retry.isEmpty, DNSChannel.snapshot() == routes else {
                throw Failure("TUN 混合测速未通过主内核完成")
            }
            try await verifyDiagnostic()
            await model.nodes.diagnose(unloaded, address: live.address)
            guard let diagnostic = model.nodes.diagnostics[unloaded.id]?.result,
                  diagnostic.relayMS != nil, diagnostic.exitMS != nil, diagnostic.responses.count == 2 else {
                throw Failure("未加载的代理链缺少分跳诊断")
            }
            let wrongTarget = "http://127.0.0.1:34568/missing"
            _ = try await model.nodes.measure([chain], concurrency: 1, chainOverride: wrongTarget)
            guard model.nodes.failed.contains(chain.id), model.nodes.chainResults[chain.id]?.address == wrongTarget else {
                throw Failure("主内核忽略链路测速目标或未报告真实请求失败")
            }
            var draft = speed
            draft.timeout += 1
            draft.url = wrongTarget
            runtime.measured.removeAll()
            guard try await model.nodes.measure(batch, concurrency: 2, test: draft) == 2,
                  runtime.measured.sorted() == batch.map(\.id).sorted(),
                  model.nodes.failed.contains(server.id), model.nodes.failed.contains(unloaded.id),
                  model.nodes.delays[extra.id] != nil, model.nodes.chainResults[chain.id]?.address == live.address,
                  model.settings.settings.kernel.speedTest == speed else {
                throw Failure("主内核未区分草稿、个人测速地址和代理链独立地址")
            }
            runtime.measured.removeAll()
            let comparison = SelectionSession(model, .init(target: ServiceTarget("Sample", "http://127.0.0.1:34567/chain-test"),
                                                            selected: [chain.id, extra.id]))
            comparison.target.method = "HEAD"
            comparison.requestRun(comparison.items.map(\.id))
            try await waitFor("simulated TUN comparison") { !comparison.running }
            guard comparison.rows.map({ $0.result?.code }) == [200, 204],
                  let adoption = comparison.adoption(comparison.rows[0].choice), adoption.isCurrent(),
                  runtime.measured.isEmpty, DNSChannel.snapshot() == routes else {
                throw Failure("comparison changed measurement data or routes under simulated TUN")
            }
            local.networkChanged()
            comparison.invalidate()
            guard comparison.rows.allSatisfy({ $0.state == .stale }), !adoption.isCurrent(), comparison.fastest == nil else {
                throw Failure("comparison survived network change")
            }
            try await waitFor("TUN 下网络变化未触发自动测速") {
                !model.nodes.measuring && !runtime.measured.isEmpty
            }
            guard runtime.endpointChecks == 3, model.nodes.connections[endpoint.id] == .port,
                  runtime.measured.sorted() == batch.map(\.id).sorted(),
                  batch.allSatisfy({ model.nodes.delays[$0.id] != nil }),
                  local.status?.revision == revision, local.outlets[unloaded.id] == nil,
                  local.outlets[extra.id] == nil, DNSChannel.snapshot() == routes else {
                throw Failure("TUN 自动测速未按范围执行或改变了运行配置")
            }
            local.simulateTUN(.off)
            // A non-responsive session resolver must not block TUN teardown.
            // Suspend only this disposable app's own isolated worker.
            let pid = await resolver.pid
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_ppid == getpid(), kill(pid, SIGSTOP) == 0 else {
                throw Failure("无法暂停隔离 DNS 子进程")
            }
            let start = ContinuousClock.now
            await resolver.stop()
            guard start.duration(to: .now) < .seconds(6), await resolver.pid == 0 else {
                throw Failure("无响应的 DNS 子进程阻塞了停止操作")
            }
            try await publish("start")
        } catch {
            await resolver.stop()
            await local.stop()
            throw error
        }
        await resolver.stop()
        await local.stop()
    }
}

private extension WaylineMenu {
    func pickMember(_ name: String, current: String) throws {
        menuNeedsUpdate(menu)
        guard let list = menu.items.first(where: { $0.attributedTitle?.string.hasPrefix("Pick") == true })?.submenu else {
            throw MenuSessionTests.Failure("找不到手选菜单")
        }
        menuNeedsUpdate(list)
        guard let target = list.items.first(where: { $0.attributedTitle?.string.hasPrefix(name) == true || $0.title == name }), target.isEnabled,
              list.items.first(where: { $0.attributedTitle?.string.hasPrefix(current) == true || $0.title == current })?.state == .on else {
            throw MenuSessionTests.Failure("菜单当前成员或操作不正确")
        }
        list.performActionForItem(at: list.index(of: target))
    }

    func reselect(_ group: ProxyGroup, label: String) throws {
        menuNeedsUpdate(menu)
        guard let row = menu.items.first(where: { $0.attributedTitle?.string.hasPrefix(group.name) == true }),
              row.attributedTitle?.string.hasSuffix(label) == true, let list = row.submenu else {
            throw MenuSessionTests.Failure("菜单栏未标出失效手选")
        }
        menuNeedsUpdate(list)
        guard let target = list.item(withTitle: ProxyMember.reject.name), target.isEnabled,
              list.items.allSatisfy({ $0.state == .off }) else { throw MenuSessionTests.Failure("菜单栏误选或不可重选") }
        list.performActionForItem(at: list.index(of: target))
    }
}
