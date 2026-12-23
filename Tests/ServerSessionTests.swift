
private extension MenuSessionTests {
    static func serverChecks() async throws {
        var environment = AppEnvironment.preview
        environment.previewLibrary = {
            var library = PersonalLibrary()
            for (i, name) in ["美国示例节点", "东京示例节点", "示例代理", "备用代理"].enumerated() {
                let host = ["us.example.com", "jp.example.com", "192.0.2.12", "edge.example.com"][i]
                let port = [1080, 443, 2080, 8080][i]
                var entry = PersonalLibrary.Entry(yaml: "{name: \(name), type: socks5, server: \(host), port: \(port)}")
                if i == 1 { entry.preferences = .init(country: "JP", mode: .custom, address: "https://service.example/health") }
                if i == 3 { entry.preferences = .init(mode: .connection) }
                library.servers.append(entry)
            }
            return library
        }
        let session = AppSession(environment: environment)
        let model = session.overview, nodes = model.nodes
        try await waitFor("未载入服务器") { model.personal.catalog?.servers.count == 4 }
        guard let all = model.personal.catalog?.servers else { throw Failure("代理服务器目录为空") }
        nodes.prepare = { targets, _ in
            guard targets.map(\.id) == all.prefix(3).map(\.id) else { throw Failure("仅检测连接的服务器不应参与目标测速") }
            return NodeMeasurement(latency: { node in
                if node.id == all[0].id { return 86 }
                guard node.id == all[2].id else { throw Failure("使用了错误的测速方式") }
                return nil
            }, custom: { node, address in
                guard node.id == all[1].id, address == "https://service.example/health" else { throw Failure("自定义测速地址丢失") }
                return 42
            })
        }
        _ = try await nodes.measure(all, concurrency: 2)
        guard nodes.delays[all[0].id] == 86, nodes.delays[all[1].id] == 42,
              nodes.connections[all[2].id] == .reachable, nodes.delayText(all[2].id) == "超时",
              nodes.skipped == [all[3].id], !nodes.needsRetry(all[3].id) else { throw Failure("代理连接和目标测速状态互相覆盖") }

        let summary = nodes.summary(for: all, speed: model.settings.settings.kernel.speedTest)
        guard summary.normal == 3, summary.timeouts == 1, summary.retry == [all[2]], summary.latest != nil else {
            throw Failure("未正确汇总超时及仅检测连接的成员")
        }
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
        window.setContentSize(.init(width: 900, height: 740))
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
        try capture(editor, "server-editor")
        guard window.attachedSheet === sheet else { throw Failure("未挂载服务器编辑器") }
        nodes.probeServer = { _, _ in ServerProbe(.timedOut) }
        _ = try await nodes.measure(all, concurrency: 2)
        guard nodes.delays[all[0].id] == 86, nodes.delays[all[1].id] == 42,
              nodes.skipped == [all[3].id], nodes.connections[all[3].id] == .timedOut else {
            throw Failure("连接预检超时后应继续通过节点检测目标")
        }
        for state in [ServerProbe.State.dns, .refused] {
            nodes.probeServer = { _, _ in ServerProbe(state) }
            _ = try await nodes.measure(all, concurrency: 2)
            guard nodes.delays[all[0].id] == 86, nodes.delays[all[1].id] == 42,
                  nodes.skipped == [all[3].id], nodes.connections[all[3].id] == state else {
                throw Failure("系统预检失败不应跳过已选择的目标测速")
            }
        }
        let refused = nodes.summary(for: [all[3]], speed: model.settings.settings.kernel.speedTest)
        guard refused.failures == 1, refused.timeouts == 0, refused.retry == [all[3]] else {
            throw Failure("重测列表应限定在当前可见成员，连接拒绝不计为超时")
        }
        guard nodes.needsRetry(all[3].id), nodes.connections[all[3].id] == .refused else { throw Failure("连接失败状态丢失") }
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
