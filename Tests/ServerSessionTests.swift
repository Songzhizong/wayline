import WaylineBridgeMihomo
import WaylineMock
import WaylineRuntime

private extension MenuSessionTests {
    private actor ServerCalls {
        private var calls = [String: Int]()
        func record(_ key: String) { calls[key, default: 0] += 1 }
        func drain() -> [String: Int] {
            defer { calls.removeAll() }
            return calls
        }
    }

    static func serverChecks() async throws {
        var environment = AppEnvironment.preview
        environment.runtime = RuntimeSession(bridge: MockBridge())
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        environment.repository = SubscriptionFiles(data: root, subscriptions: root.appending(path: "sources"))
        environment.previewLibrary = {
            var library = PersonalLibrary()
            for (i, name) in ["示例节点 01", "示例节点 02", "示例代理", "备用代理"].enumerated() {
                let host = ["us.example.com", "jp.example.com", "192.0.2.12", "edge.example.com"][i]
                let port = [1080, 443, 2080, 8080][i]
                var entry = PersonalLibrary.Entry(yaml: "{name: \(name), type: socks5, server: \(host), port: \(port)}")
                if i == 1 { entry.preferences = .init(country: "JP", mode: .custom, address: "https://service.example/health") }
                if i == 3 { entry.preferences = .init(mode: .connection) }
                library.servers.append(entry)
            }
            return library
        }
        environment.lookupCountries = { addresses in
            addresses.map { $0 == "192.0.2.12" ? "CA" : "DE" }
        }
        let session = AppSession(environment: environment)
        let model = session.overview, nodes = model.nodes
        let yaml = """
        proxy-groups: [{name: Sample, type: select, proxies: [DIRECT, REJECT]}]
        rules: ['MATCH,Sample']
        """
        for name in ["A", "B"] {
            let url = root.appending(path: name + ".yaml")
            try Data(yaml.utf8).write(to: url)
            await session.subscriptions.importFiles([url])
        }
        try await waitFor("未载入服务器和隔离配置") {
            model.personal.catalog?.servers.count == 4 && model.configurations.count == 2
        }
        model.profile = model.configurations[0].key
        try await waitFor("未启用第一份隔离配置") {
            model.current != nil && model.isCurrent(model.generation, store: session.subscriptions)
        }
        guard let all = model.personal.catalog?.servers else { throw Failure("代理服务器目录为空") }
        let speed = model.settings.settings.kernel.speedTest
        let calls = ServerCalls()
        nodes.probeServer = { endpoint, _ in
            await calls.record(endpoint.host == "edge.example.com" ? "connection" : "preflight")
            return ServerProbe(.reachable, ip: "203.0.113.10")
        }
        nodes.prepare = { targets, _ in
            await calls.record("prepare")
            guard targets == Array(all.prefix(3)) else { throw Failure("仅检测连接的服务器不应参与目标测速") }
            return NodeMeasurement(latency: { node in
                await calls.record("global")
                if node.id == all[0].id { return 86 }
                guard node.id == all[2].id else { throw Failure("使用了错误的测速方式") }
                return nil
            }, custom: { node, address in
                await calls.record("custom")
                guard node.id == all[1].id, address == "https://service.example/health" else { throw Failure("自定义测速地址丢失") }
                return 42
            }, close: { await calls.record("close") })
        }
        let count = try await nodes.measure(all, concurrency: 2)
        guard count == 3, await calls.drain() == ["prepare": 1, "global": 2, "custom": 1, "connection": 1, "close": 1],
              nodes.delays[all[0].id] == 86, nodes.delays[all[1].id] == 42,
              nodes.connections[all[0].id] == .reachable, nodes.connections[all[1].id] == .reachable,
              nodes.connections[all[2].id] == .unconfirmed, nodes.delayText(all[2].id) == String(localized: "超时"),
              nodes.skipped == [all[3].id], !nodes.needsRetry(all[3].id) else {
            throw Failure("完整测速额外预检、延迟或连接状态错误")
        }
        try await waitFor("未完成离线地区查询") { model.personal.countries.count == 2 }
        guard model.personal.resolved == [all[3].id: "203.0.113.10"],
              all.map(model.personal.region) == [.unknown, .country("JP"), .country("CA"), .country("DE")] else {
            throw Failure("地区未按手动设置、入口 IP 和实际连接区分")
        }
        let summary = nodes.summary(for: all, speed: speed)
        guard summary.normal == 3, summary.timeouts == 1, summary.retry == [all[2]], summary.latest != nil else {
            throw Failure("未正确汇总超时及仅检测连接的成员")
        }
        _ = try await nodes.measure([all[3]], concurrency: 1)
        guard await calls.drain() == ["connection": 1] else { throw Failure("仅连接模式调用了目标测速") }
        print("PASS server checks: full=3 preflight=0 connection-only=1 target=0")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 746, height: 540),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let list = PersonalList(model: model, page: .servers, present: { _ in })
        let host = NSHostingView(rootView: list.background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = host
        window.orderBack(nil)
        func capture(_ view: NSView, _ name: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"],
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        for (appearance, width) in [(NSAppearance.Name.aqua, 746.0), (.darkAqua, 574.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 540))
            try await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1 else { throw Failure("服务器列表超出窗口") }
            try capture(host, "servers-\(Int(width))")
        }
        window.selectNextKeyView(nil)
        try await Task.sleep(for: .milliseconds(100))
        guard let responder = window.firstResponder, responder !== window else {
            throw Failure("无法通过键盘聚焦服务器列表控件")
        }
        window.selectPreviousKeyView(nil)
        try await checkServerResults(model, all: all) { name in
            host.layoutSubtreeIfNeeded()
            try capture(host, name)
        }

        guard let local = model.local else { throw Failure("缺少隔离的本地会话") }
        var scoped = DNSNetwork()
        scoped.protected = ["zone.example.org"]
        scoped.zones = ["zone.example.org": ["192.0.2.1"]]
        var draft = session.dns.settings
        draft.learned = scoped.protected
        try session.dns.save(draft)
        session.dns.observeNetwork(scoped)
        let (started, signal) = AsyncStream<Void>.makeStream()
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in
                await calls.record("request")
                signal.finish()
                try? await Task.sleep(for: .seconds(10))
                return 999
            }, close: { await calls.record("close") })
        }
        let interrupted = Task { try await nodes.measure([all[0], all[2]], concurrency: 1) }
        for await _ in started {}
        let prior = local.networkRevision
        scoped.zones["zone.example.org"] = ["192.0.2.2"]
        session.dns.observeNetwork(scoped)
        let next = local.networkRevision
        session.dns.observeNetwork(scoped)
        guard next == local.networkRevision else { throw Failure("相同分域快照重复失效") }
        do { _ = try await interrupted.value; throw Failure("网络变化未取消旧批次") }
        catch is CancellationError {}
        guard local.networkRevision != prior, nodes.tested.isEmpty, nodes.sortingDelays.isEmpty,
              nodes.connections.isEmpty, nodes.pending.isEmpty, nodes.active.isEmpty,
              await calls.drain() == ["request": 1, "close": 1] else {
            throw Failure("网络变化后残留结果或继续派发")
        }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in await calls.record("request"); return 55 })
        }
        for _ in 0..<2 { _ = try await nodes.measure([all[0]], concurrency: 1) }
        guard nodes.delays[all[0].id] == 55, await calls.drain() == ["request": 2] else {
            throw Failure("重测复用了旧历史")
        }
        model.settings.update { $0.kernel.unifiedDelay.toggle() }
        try await waitFor("更改统一延迟后仍保留旧结果") { nodes.tested.isEmpty }
        print("PASS network change: requests=1 queued=0 closed=1 stale=0 retests=2")

        let dns = session.dns
        guard dns.preview, let server = dns.settings.servers.first else { throw Failure("缺少隔离的 DNS 出口") }
        let page = NSHostingView(rootView: DNSPage(model: dns, compact: true)
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = page
        window.setContentSize(.init(width: 655, height: 540))
        local.setTestApplying(true)
        dns.notice = .outletUnavailable
        try await Task.sleep(for: .milliseconds(200))
        guard dns.notice == .outletUnavailable else { throw Failure("出口切换未结束时提前清除了提示") }
        try capture(page, "dns-outlet")
        local.setTestApplying(false)
        try await waitFor("出口恢复后旧提示未消失") { dns.notice == nil }
        dns.setTestProtectionError(String(localized: "本地 DNS 监听失败。", table: "DNS"))
        dns.notice = .measurement("example.org")
        dns.clearMeasurementNotice()
        guard dns.notice == nil else { throw Failure("测速完成后仍保留测速错误") }
        dns.change { $0.capacity = 0 }
        dns.clearMeasurementNotice()
        guard case .settings = dns.notice else { throw Failure("测速清除了无关的保存失败提示") }
        try dns.save(dns.settings)
        guard dns.notice == nil, dns.protectionError != nil else { throw Failure("保存成功未单独清除保存提示") }
        dns.setTestProtectionError(nil)
        print("PASS DNS notice recovery and protection error isolation")
        let staleDraft = dns.settings
        var learned = staleDraft
        learned.learned = ["example.com", "zone.example.org"]
        try dns.save(learned)
        let guarded = dns.protectedDraft(staleDraft)
        guard guarded.isProtected("dns.zone.example.org", network: .init()) else {
            throw Failure("旧草稿丢失了新学习的专用引导后缀")
        }
        do {
            _ = try dns.measurementSettings(staleDraft, network: .init())
            throw Failure("专用查询被计为服务器测速")
        } catch is DNSIssue {}
        let before = dns.probeContext
        local.networkChanged()
        guard before.network == dns.network, before != dns.probeContext else {
            throw Failure("相同 DNS 参数下换网未使结果失效")
        }
        print("PASS draft preserves learned zones, protected sample skipped, same DNS network invalidated")
        let tests = DNSOutletMeasurements()
        let picker = NSHostingView(rootView: DNSOutletPicker(model: dns, server: server, tests: tests,
            open: .constant(false)).padding().waylineTheme(.standard))
        window.contentView = picker
        for (appearance, width) in [(NSAppearance.Name.aqua, 574.0), (.darkAqua, 420.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 180))
            try await Task.sleep(for: .milliseconds(150))
            picker.layoutSubtreeIfNeeded()
            guard picker.bounds.width <= width + 1 else { throw Failure("DNS 出口超出窗口") }
            // The preview rejects real queries. Even an error belongs only
            // to the network that produced it, including with the panel shut.
            tests.start(["direct"], model: dns, server: server, config: dns.settings)
            try await waitFor("预览未拦截 DNS 测速") { tests.error != nil && !tests.running }
            local.networkChanged()
            try await waitFor("网络变化后仍显示旧 DNS 结果") { tests.error == nil && tests.pending.isEmpty }
        }

        let sample = """
        {"Name":"example.org","Kind":"A","Rule":"","Source":"A","Route":"direct","Transport":"TCP",
         "Status":"NOERROR","Address":"192.0.2.12","MS":4,"Time":0,"TTL":30,"Hit":false,
         "Probe":{"Policy":true,"Attempts":[
           {"Server":"A","Route":"direct","Stage":"response","Failure":"","MS":4,"Code":0,"Connected":true},
           {"Server":"B","Route":"direct","Stage":"response","Failure":"cancelled","MS":3,"Code":0,"Connected":true},
           {"Server":"C","Route":"direct","Stage":"response","Failure":"unobserved","MS":0,"Code":0,"Connected":false}]}}
        """
        let record = try JSONDecoder().decode(DNSRecord.self, from: Data(sample.utf8))
        let diagnostic = DNSDiagnostics(model: session.dns, domain: "example.org", create: { _ in }, example: record)
        let details = NSHostingView(rootView: diagnostic.padding()
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        details.sizingOptions = []
        window.contentView = details
        window.setContentSize(.init(width: 574, height: 340))
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            details.layoutSubtreeIfNeeded()
            guard details.bounds.width <= 575, details.bounds.height <= 341 else { throw Failure("DNS 连接详情超出窗口") }
            try capture(details, appearance == .aqua ? "dns-light" : "dns-dark")
        }
        let empty = AppSession(environment: .preview)
        try await waitFor("空服务器目录未载入") { empty.overview.personal.catalog?.servers.isEmpty == true }
        let blank = NSHostingView(rootView: PersonalList(model: empty.overview, page: .servers, present: { _ in })
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = blank
        window.setContentSize(.init(width: 574, height: 540))
        try await Task.sleep(for: .milliseconds(200))
        blank.layoutSubtreeIfNeeded()
        guard blank.bounds.width <= 575 else { throw Failure("空服务器列表超出窗口") }
        try capture(blank, "servers-empty")
        window.contentView = host
        window.setContentSize(.init(width: 900, height: 740))
        if ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil {
            var relays = [PersonalLibrary.Hop]()
            for prefix in ["A", "B"] {
                let url = root.appending(path: "Sample-" + prefix + ".yaml")
                let names = ["01", "02"].map { prefix + $0 }
                let rows = names.map { "{name: \($0), type: http, server: relay.example.org, port: 8080}" }
                try Data("proxies: [\(rows.joined(separator: ", "))]\nrules: ['MATCH,DIRECT']".utf8).write(to: url)
                await session.subscriptions.importFiles([url])
                guard let source = session.subscriptions.items.first(where: { $0.name.contains("Sample-" + prefix) }) else {
                    throw Failure("缺少中转样例")
                }
                relays += names.map { .node(source.id, $0) }
            }
            for mode in PersonalLibrary.Chain.Mode.allCases {
                var chain = PersonalLibrary.Chain(name: "Sample", relay: relays[0], exit: .personal(model.personal.value.servers[2].id))
                if mode != .fixed { chain.configure(mode, additional: [relays[1], relays[2]]) }
                let draft = PersonalSheet(action: .chain(chain), revision: model.personal.value.revision)
                let editor = NSHostingView(rootView: PersonalDialog(model: model.personal, sheet: draft, completed: { _ in })
                    .environment(model).waylineTheme(.standard))
                let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 650),
                                     styleMask: [.titled], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.contentView = editor
                window.beginSheet(panel, completionHandler: nil)
                defer { window.endSheet(panel) }
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    panel.appearance = NSAppearance(named: appearance)
                    try await Task.sleep(for: .milliseconds(450))
                    editor.layoutSubtreeIfNeeded()
                    guard editor.bounds.width <= 801 else { throw Failure("中转编辑超出弹窗") }
                    try capture(editor, "chain-" + mode.rawValue + (appearance == .aqua ? "" : "-dark"))
                }
            }
        }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 680),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        let request = PersonalSheet(action: .edit(.nodes, 1), revision: model.personal.value.revision)
        let editor = NSHostingView(rootView: PersonalDialog(model: model.personal, sheet: request, completed: { _ in })
            .environment(model).waylineTheme(.standard))
        sheet.contentView = editor
        window.beginSheet(sheet, completionHandler: nil)
        defer { window.endSheet(sheet) }
        try await Task.sleep(for: .milliseconds(450))
        editor.layoutSubtreeIfNeeded()
        if CommandLine.arguments.contains("--server-checks") {
            let english = Bundle.main.preferredLocalizations.first == "en"
            guard String(localized: "代理协议") == (english ? "Proxy protocol" : "代理协议") else {
                throw Failure("服务器编辑器协议标签与当前语言不符")
            }
        }
        try capture(editor, "server-editor")
        guard window.attachedSheet === sheet else { throw Failure("未挂载服务器编辑器") }
    }

    static func checkServerResults(_ model: OverviewModel, all: [ProxyNode], capture: (String) throws -> Void) async throws {
        let nodes = model.nodes, speed = model.settings.settings.kernel.speedTest
        let first = all[0].id, custom = all[1].id, last = all[3].id
        let calls = ServerCalls()
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in throw RuntimeFailure.communication },
                            custom: { _, _ in nil })
        }
        _ = try await nodes.measure([all[0], all[1]], concurrency: 2)
        let failures = nodes.summary(for: [all[0], all[1]], speed: speed)
        guard nodes.connections[first] == .unconfirmed, nodes.connections[custom] == .unconfirmed,
              nodes.delays[first] == nil, nodes.delays[custom] == nil,
              nodes.delayText(first) == String(localized: "失败"), nodes.delayText(custom) == String(localized: "超时"),
              failures.failures == 1, failures.timeouts == 1, failures.retry == [all[0], all[1]] else {
            throw Failure("测速失败后残留旧成功，或失败与超时混淆")
        }

        nodes.prepare = { _, _ in throw RuntimeFailure.invalid }
        nodes.probeServer = { _, _ in
            await calls.record("connection")
            return ServerProbe(.port)
        }
        let count = try await nodes.measure(all, concurrency: 2)
        let unavailable = nodes.summary(for: all, speed: speed)
        guard count == 1, await calls.drain() == ["connection": 1], nodes.connections[last] == .port,
              all.prefix(3).allSatisfy({ nodes.connections[$0.id] == .notRun && nodes.delayText($0.id) == String(localized: "不可用") }),
              unavailable.retry == Array(all.prefix(3)), unavailable.failures == 3, unavailable.timeouts == 0,
              model.personal.resolved.isEmpty, model.personal.region(all[3]) == .unknown else {
            throw Failure("目标准备失败影响了独立检测，或将旧地址当成本次入口")
        }
        try await Task.sleep(for: .milliseconds(150))
        try capture("servers-unavailable")
        nodes.prepare = { _, _ in NodeMeasurement(latency: { _ in throw RuntimeFailure.unavailable }) }
        _ = try await nodes.measure([all[0]], concurrency: 1)
        guard nodes.connections[first] == .notRun else { throw Failure("出口不可用时误报已发起连接") }

        for state in [ServerProbe.State.quic, .unsupported, .timedOut, .dns, .refused, .negotiation] {
            nodes.probeServer = { _, _ in ServerProbe(state) }
            _ = try await nodes.measure([all[3]], concurrency: 1)
            let summary = nodes.summary(for: [all[3]], speed: speed)
            let retry = !state.positive && state != .unsupported
            guard nodes.connections[last] == state, nodes.skipped == [last], nodes.needsRetry(last) == retry,
                  summary.retry == (retry ? [all[3]] : []), summary.timeouts == (state == .timedOut ? 1 : 0),
                  summary.failures == (retry && state != .timedOut ? 1 : 0) else {
                throw Failure("独立检测的汇总或重测范围不符")
            }
        }

        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in await calls.record("global"); return 91 },
                            custom: { _, _ in await calls.record("custom"); return 43 })
        }
        _ = try await nodes.measure(unavailable.retry, concurrency: 1)
        guard await calls.drain() == ["global": 2, "custom": 1], nodes.connections[first] == .reachable,
              nodes.summary(for: all, speed: speed).retry == [all[3]] else { throw Failure("重测未按失败列表实际发起请求") }
        nodes.prepare = { _, _ in throw CancellationError() }
        do { _ = try await nodes.measure(all, concurrency: 1); throw Failure("准备阶段取消被误报为失败") }
        catch is CancellationError {}
        guard nodes.delays[custom] == 43, nodes.connections[last] == .negotiation else { throw Failure("准备阶段取消后覆盖旧结果") }

        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in 71 }, custom: { _, _ in
                try? await Task.sleep(for: .seconds(30))
                return 999 // Simulate a late success after cancellation.
            }, close: { await calls.record("close") })
        }
        let batch = Task { try await nodes.measure(all, concurrency: 1) }
        try await waitFor("未逐项发布完成结果") { nodes.active.contains(custom) && nodes.delays[first] == 71 }
        guard nodes.delayText(custom) == String(localized: "测速中", table: "Nodes"),
              nodes.delayText(all[2].id) == String(localized: "等待中") else { throw Failure("未区分测速与排队状态") }
        try await Task.sleep(for: .milliseconds(150))
        try capture("servers-pending")
        nodes.cancelMeasurement()
        do { _ = try await batch.value; throw Failure("未取消测速") } catch is CancellationError {}
        guard await calls.drain() == ["close": 1], !nodes.measuring, nodes.pending.isEmpty, nodes.active.isEmpty,
              nodes.delays[first] == 71, nodes.delays[custom] == 43, nodes.connections[custom] == .reachable,
              nodes.summary(for: all, speed: speed).retry == [all[3]] else {
            throw Failure("取消丢失已完成项、覆盖旧有效项或未关闭会话")
        }

        guard let other = model.configurations.first(where: { $0.key != model.profile }) else {
            throw Failure("缺少第二份隔离配置")
        }
        let switching = Task { try await nodes.measure([all[1]], concurrency: 1) }
        try await waitFor("未开始切换配置测试") { nodes.active.contains(custom) }
        model.profile = other.key
        do { _ = try await switching.value; throw Failure("切换配置未取消在途请求") } catch is CancellationError {}
        guard await calls.drain() == ["close": 1], model.profile == other.key,
              nodes.delays[custom] == 43, nodes.connections[custom] == .reachable else {
            throw Failure("切换配置后接收旧请求或覆盖仍然有效的结果")
        }

        let stale = Task { try await nodes.measure([all[1]], concurrency: 1) }
        try await waitFor("未开始地址变更测试") { nodes.active.contains(custom) }
        let address = "https://service.example.org/new?check=1"
        let yaml = model.personal.value.servers[1].yaml
        try await model.personal.save(.resource(.fragment(.nodes, 1, yaml),
            preferences: .init(country: "JP", mode: .custom, address: address)), revision: model.personal.value.revision)
        do { _ = try await stale.value; throw Failure("地址变化未取消旧请求") } catch is CancellationError {}
        guard await calls.drain() == ["close": 1], nodes.connections.isEmpty, !nodes.tested.contains(custom),
              nodes.delays[custom] == nil else { throw Failure("地址变化后仍发布旧结果") }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in nil }, custom: { _, target in
                guard target == address else { throw Failure("未使用新地址") }
                await calls.record("custom")
                return 41
            })
        }
        _ = try await nodes.measure([all[1]], concurrency: 1)
        guard await calls.drain() == ["custom": 1], nodes.delays[custom] == 41 else { throw Failure("取消后未实际重测新地址") }
    }
}

private extension MenuSessionTests {
    static func chainChecks() async throws {
        var environment = AppEnvironment.preview
        environment.previewLibrary = {
            var value = PersonalLibrary()
            for (i, name) in ["香港示例节点 02", "美国示例节点", "东京示例节点", "美国示例出口"].enumerated() {
                value.servers.append(.init(yaml: "{name: '\(name)', type: http, server: host\(i).example, port: 8080}"))
            }
            for (i, name) in ["示例链路 A", "示例链路 B", "示例链路 C"].enumerated() {
                var entry = PersonalLibrary.Chain(name: name, relay: value.endpoints[0], exit: value.endpoints[i+1])
                entry.testAddress = [ServiceTarget.defaults[2].address, ServiceTarget.defaults[3].address, nil][i]
                value.chains.append(entry)
            }
            return value
        }
        let session = AppSession(environment: environment)
        let model = session.overview, nodes = model.nodes
        try await waitFor("代理链目录未载入") { model.personal.catalog?.chains.count == 3 }
        guard let all = model.personal.catalog?.chains else { throw Failure("代理链为空") }
        guard all.map(model.personal.memberRegion) == [.country("US"), .country("JP"), .country("US")] else {
            throw Failure("代理链成员的地区应取最后一跳，不能取中转地区或链名")
        }
        let saved = model.personal.value.chains.map(\.testAddress)
        let global = ServiceTarget.defaults[1].address
        nodes.globalTestAddress = { global }
        guard model.settings.update({ $0.kernel.speedTest.url = global }) else { throw Failure("全局地址无效") }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in throw Failure("未使用链路测速") }, chain: { node, address in
                guard let i = all.firstIndex(where: { $0.id == node.id }) else { throw Failure("未知代理链") }
                if address == "https://override.example/" {
                    return ChainMeasurement(relayMS: 54, exitMS: nil, responseMS: nil, timedOut: true)
                }
                guard address == saved[i] ?? global else { throw Failure("目标不匹配") }
                return ChainMeasurement(relayMS: 32, exitMS: [168,48,165][i], responseMS: [2014,102,218][i])
            })
        }
        let count = try await nodes.measure(all, concurrency: 2)
        guard count == 3, nodes.chainResults[all[2].id]?.address == global else { throw Failure("未按各自目标测速") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 746, height: 680),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: PersonalList(model: model, page: .chains, present: { _ in })
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = host
        window.orderBack(nil)
        func capture(_ view: NSView, _ name: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"],
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        for (appearance, width) in [(NSAppearance.Name.aqua, 746.0), (.darkAqua, 574.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 680))
            try await Task.sleep(for: .milliseconds(350))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1 else { throw Failure("代理链列表超出窗口") }
            try capture(host, "chains-\(Int(width))")
        }
        try WaylineMenu(session: session).verifyMemberMenu(chain: all[0])
        try await memberChecks(model, chain: all[0], capture: capture)
        _ = try await nodes.measure(all, concurrency: 3, chainOverride: "https://override.example/")
        guard nodes.chainResults.count == 3, nodes.chainResults.values.allSatisfy({
            $0.address == "https://override.example/" && $0.result.relayMS == 54 && $0.result.exitMS == nil
        }), nodes.delayText(all[0].id) == "超时", model.personal.value.chains.map(\.testAddress) == saved else {
            throw Failure("统一测速覆盖了目标或丢失部分耗时")
        }
        window.setContentSize(.init(width: 920, height: 790))
        if ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil {
            let group = SourceRow(id: 0, title: "选择节点", type: "select", detail: "",
                                  values: ["proxies": "DIRECT"], yaml: "")
            var document = SourceDocument(id: UUID(), version: UUID(), text: "", preview: "",
                                          resources: [.groups: [group]], hasDNS: false, hasTUN: false)
            var options = MemberSettings(type: group.type)
            options.additions = [all[0].id, all[1].id]
            document.links.groups[group.title] = options
            let members = NSHostingView(rootView: MembershipEditor(model: model, document: document, group: group)
                .waylineTheme(.standard))
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 660),
                                 styleMask: [.titled], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.contentView = members
            window.beginSheet(panel, completionHandler: nil)
            defer { window.endSheet(panel) }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                panel.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(350))
                members.layoutSubtreeIfNeeded()
                guard window.attachedSheet === panel else { throw Failure("未挂载成员管理弹窗") }
                try capture(members, appearance == .aqua ? "chain-members" : "chain-members-dark")
            }
        }
        var draft = model.personal.value.chains[0]
        draft.testAddress = "https://service.example/health"
        let request = PersonalSheet(action: .chain(draft), revision: model.personal.value.revision)
        let editor = NSHostingView(rootView: PersonalDialog(model: model.personal, sheet: request, completed: { _ in })
            .environment(model).waylineTheme(.standard))
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.contentView = editor
        window.beginSheet(sheet, completionHandler: nil)
        defer { window.endSheet(sheet) }
        try await Task.sleep(for: .milliseconds(450))
        editor.layoutSubtreeIfNeeded()
        try capture(editor, "chain-editor")
        guard window.attachedSheet === sheet else { throw Failure("未挂载代理链编辑器") }
    }
}

private extension MenuSessionTests {
    static func memberChecks(_ model: OverviewModel, chain: ProxyNode, capture: (NSView, String) throws -> Void) async throws {
        let names = ["🇭🇰 香港示例节点 01", "🇯🇵 日本示例节点 01", "新加坡示例节点 01", "🇺🇸 美国示例节点 01", "🇬🇧 英国示例节点 01", "🇩🇪 德国示例节点 01"]
        let targets = names.enumerated().map { i, name in
            ProxyNode(id: "test-\(i)", name: name, region: "", source: "样例", transport: "ss")
        }
        let identity = MemberIdentity(.node(targets[0]), personal: model.personal)
        guard identity.title == "香港示例节点 01", identity.region == .country("HK"),
              MemberIdentity(.node(chain), personal: model.personal).region == .country("US") else {
            throw Failure("成员旗帜或显示名称错误")
        }
        let nodes = model.nodes
        let prepare = nodes.prepare
        defer { nodes.prepare = prepare }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { node in
                let delays: [Int?] = [38, 67, 55, 312, 1366, nil]
                return delays[targets.firstIndex(of: node)!]
            })
        }
        _ = try await nodes.measure(targets, concurrency: 2)
        let result = nodes.summary(for: targets, speed: model.settings.settings.kernel.speedTest)
        guard result.normal == 3, result.slow == 2, result.timeouts == 1, result.retry == [targets[5]] else {
            throw Failure("节点分级或重测范围不符")
        }
        let members = targets.map(ProxyMember.node) + [.direct, .reject, .node(chain)]
        let group = ProxyGroup(id: "sample", name: "🔰 选择节点", members: members,
                               currentID: chain.id, addedIDs: [chain.id])
        let data = ProxySelection(profile: "sample", groups: [group], state: SessionState())
        let selected = data.memberLabel(group, personal: model.personal)
        let route = GlobalRoute(selection: data, sources: [], library: model.personal.catalog,
                                primary: "group:" + group.id, pin: nil)
        let label = route.result.memberLabel(personal: model.personal, title: route.label)
        let source = GlobalRoute.Result.available(.node(targets[0]))
            .memberLabel(personal: model.personal, title: "🇯🇵 样例 / " + targets[0].name)
        let rule = PersonalRule.Exit.personal(model.personal.value.chains[0].id)
        let missing = model.outlet(.node(source: UUID(), name: targets[0].name))
        guard group.displayMembers == [.node(chain)] + Array(members.dropLast()), group.members == members,
              selected.title == chain.name, selected.region == .country("US"),
              label.title == group.name + " · " + chain.name, label.region == selected.region,
              source.title == "🇯🇵 样例 / 香港示例节点 01", source.region == .country("HK"),
              model.outlet(rule).visibleRegion == selected.region,
              missing.invalid, missing.visibleRegion == nil, missing.title == targets[0].name,
              MemberIdentity(.group(id: "g", name: "🇯🇵 组")).label().title == "🇯🇵 组",
              MemberIdentity(.direct).label().region == nil, targets[0].name == names[0] else {
            throw Failure("概览、全局出口或规则的显示顺序、名称、地区或失效状态有误")
        }
        let speed = model.settings.settings.kernel.speedTest
        let badge = MemberDelay(node: targets[0], nodes: nodes, speed: speed, compact: true)
        let timeout = MemberDelay(node: targets[5], nodes: nodes, speed: speed)
        guard badge.text == "38 ms", badge.level == .fast, timeout.text == "超时", timeout.level == .unavailable else {
            throw Failure("紧凑和标准延迟徽章未沿用同一测速分级")
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 828, height: 610),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "模拟 · 未接管网络"
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: NodesView(model: model, route: route, group: group, browse: { _ in })
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = host
        window.orderBack(nil)
        let previous = model.settings.state.proxyListLayout
        defer { model.settings.updateState { $0.proxyListLayout = previous } }
        for (appearance, width, list) in [(NSAppearance.Name.aqua, 828.0, false), (.aqua, 736.0, false),
                                          (.darkAqua, 600.0, false), (.darkAqua, 580.0, true)] {
            window.appearance = NSAppearance(named: appearance)
            model.settings.updateState { $0.proxyListLayout = list }
            window.setContentSize(.init(width: width, height: 610))
            try await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1 else { throw Failure("节点列表超出窗口") }
            try capture(host, "members-\(Int(width))")
        }
        if ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil {
            let request = OverviewModel.ExitRequest(profile: route.profile, origin: route.profile, route: route)
            var draft = PersonalRule()
            draft.exit = rule
            let views = [
                ("exit", AnyView(GlobalExitDialog(model: model, request: request))),
                ("details", AnyView(MemberDetails(model: model, member: .node(chain), browse: { _ in }))),
                ("rule-picker", AnyView(RuleOutletCard(model: model, rule: draft, compact: true, choose: { _ in })
                    .padding().frame(width: 340)))
            ]
            window.setContentSize(.init(width: 760, height: 710))
            for (name, view) in views {
                let content = NSHostingView(rootView: view.waylineTheme(.standard))
                let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 480),
                                     styleMask: [.titled], backing: .buffered, defer: false)
                sheet.isReleasedWhenClosed = false
                sheet.contentView = content
                window.beginSheet(sheet, completionHandler: nil)
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    sheet.appearance = NSAppearance(named: appearance)
                    try await Task.sleep(for: .milliseconds(320))
                    content.layoutSubtreeIfNeeded()
                    guard window.attachedSheet === sheet else { throw Failure("出口或详情弹窗未挂载") }
                    try capture(content, name + (appearance == .aqua ? "" : "-dark"))
                }
                window.endSheet(sheet)
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}


private extension MenuSessionTests {
    /// Wall time from a state change through three main-loop turns and native layout/display.
    static func benchmarkProxyWindow() async throws {
        _ = NSApplication.shared
        var environment = AppEnvironment.preview
        environment.previewDashboard = {
            let members: [ProxyMember] = (0..<2_000).map { i in
                .node(.init(id: "n-\(i)", name: "东京 \(i)", region: "日本", source: "Sample", transport: "http"))
            }
            let groups = (0..<40).map {
                ProxyGroup(id: "g-\($0)", name: "策略组 \($0)", members: members, currentID: "n-1999")
            }
            let profiles = [SessionState().mockProfile: [Policy: String]()]
            return DashboardData(routes: [], profiles: profiles, address: "localhost",
                                 groups: profiles.mapValues { _ in groups }, connections: 0, traffic: { _ in (0, 0) })
        }
        let session = AppSession(environment: environment)
        let model = session.overview
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1280, height: 780),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: MainWindow(session: session, initialPage: .logs))
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(500))
        guard model.proxies.groups.count == 40 else { throw Failure("性能样本未载入") }

        func measure(_ label: String, _ change: () -> Void) async throws {
            let start = ContinuousClock.now
            change()
            for _ in 0..<3 {
                try await Task.sleep(for: .milliseconds(1))
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            print(label, start.duration(to: .now))
        }
        for i in 1...5 {
            try await measure("日志 → 代理") { session.navigation.destination = .proxies }
            guard session.navigation.destination == nil else { throw Failure("代理未挂载") }
            try await measure("切组") { model.browsing[model.profile] = "g-\(i)" }
            try await measure("切换布局") { model.settings.updateState { $0.proxyListLayout = $0.proxyListLayout != true } }
            try await measure("代理 → 日志") { session.navigation.destination = .logs }
        }
    }
}
