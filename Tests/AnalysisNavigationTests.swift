import WaylinePersistence

private extension MenuSessionTests {
    static func trafficBoundaryChecks() async throws {
        let runtime = BurstRuntime(RuntimeSession(bridge: MockBridge()))
        let history = TrafficHistory(root: nil)
        let monitor = TrafficMonitor(history: history, runtime: runtime)
        var prefs = TrafficPreferences()
        prefs.enabled = true
        prefs.websites = true
        await monitor.change(prefs)
        let now = Date()
        let status = RuntimeStatus(session: UUID(), revision: UUID(), mode: .direct, listeners: AppSettings().proxy,
                                   udp: false, profile: "", since: now, sessionStarted: now)
        var row = Connection(session: now, started: now, process: .init(bundleID: "org.example.app"),
                             host: "login.example.org", ip: nil, port: 443, transport: "TCP", inbound: "HTTP",
                             capture: "", domainSource: nil, origin: .configuration, rule: "", exit: .direct,
                             revision: status.revision, profile: "")
        row.ended = now
        let delta = TrafficDelta(connection: row, uploaded: 7, downloaded: 9, isNew: true)
        let batch = TrafficBatch(recording: UUID(), sequence: 1, deltas: [delta], dropped: 0, incomplete: false)
        runtime.trafficSample = RuntimeSample(status: status, rows: [], events: [], upload: 7, download: 9, traffic: batch)
        await monitor.prepare(status.session, catalog: RoutingServices())
        runtime.rejectStop = true
        await monitor.change(TrafficPreferences())
        guard monitor.failed, monitor.epoch == nil else { throw Failure("停录失败后仍在写入") }
        runtime.rejectStop = false
        await monitor.change()
        let report = try await history.report(from: now.addingTimeInterval(-600), to: now.addingTimeInterval(600))
        guard !monitor.failed, monitor.usage?.preferences.enabled == false, runtime.recordingChanges == [true, false, false],
              report.rows.first?.connections == 1, report.rows.first?.uploaded == 7, !report.gaps.isEmpty else {
            throw Failure("停录重试未完成原操作或遗漏尾批")
        }
        await monitor.change(prefs)
        await monitor.prepare(status.session, catalog: RoutingServices())
        await monitor.stop()
        let stopped = try await history.report(from: now.addingTimeInterval(-600), to: now.addingTimeInterval(600))
        guard stopped.rows.first?.connections == 2 else { throw Failure("停止时未接收末次统计") }
    }

    static func analysisChecks() async throws {
        try await trafficBoundaryChecks()
        _ = NSApplication.shared
        let catalog = try PersonalFiles.bundledServices()
        for brand in BrandIcon.brands {
            let name = brand.id
            guard let image = BrandIcon.image(name), image.isValid,
                  brand.hosts.allSatisfy({ BrandIcon.lookup($0) == name }) else {
                throw Failure("品牌图标或域名映射无效 " + name)
            }
        }
        for service in catalog.catalog {
            guard BrandIcon.image(service.icon) != nil else { throw Failure("缺少分流服务图标 " + service.icon) }
        }
        for target in ServiceTarget.presets {
            guard BrandLogo(BrandIcon.identifier(for: target)) != nil else { throw Failure("缺少检测服务图标 " + target.name) }
        }
        var draft = ServiceTarget("示例", " https://WWW.BAIDU.COM:443/check?q=1 ")
        guard BrandIcon.identifier(for: draft) == "baidu" else { throw Failure("自定义检测地址未匹配") }
        draft.icon = "globe"
        draft.address = "https://github.com/"
        guard BrandIcon.identifier(for: draft) == "globe" else { throw Failure("手选图标被覆盖") }
        draft.icon = nil
        guard BrandIcon.identifier(for: draft) == "github" else { throw Failure("恢复自动图标失败") }
        for (query, id) in [("百度", "baidu"), ("BAIDU", "baidu"), ("baidu.com", "baidu"),
                            ("推特", "x"), ("AWS", "amazonwebservices"), ("知乎", "zhihu")] {
            guard BrandIcon.brands.contains(where: { $0.id == id && $0.matches(query) }) else {
                throw Failure("品牌搜索未命中 " + id)
            }
        }
        guard BrandIcon.lookup("API.OpenAI.com.") == "openai",
              BrandIcon.lookup("mail.google.com") != BrandIcon.lookup("google.com"),
              BrandIcon.lookup("www.qq.com.cn") == BrandIcon.lookup("qq.com"),
              BrandIcon.lookup("notapple.com") == nil, BrandIcon.lookup("apple.com.example.org") == nil,
              BrandIcon.lookup("192.0.2.12") == nil else { throw Failure("网站图标匹配范围错误") }
        let session = AppSession(environment: .subscriptionPreview(0))
        let history = session.traffic.history
        let state = session.analysis
        let now = Date()
        await session.traffic.refresh()
        guard !session.traffic.enabled, !session.traffic.needsPreparation(UUID()),
              session.traffic.usage?.preferences.websites == false else { throw Failure("网络分析默认状态错误") }
        if let root = ProcessInfo.processInfo.environment["WAYLINE_ANALYSIS_PREVIEW"] {
            try await captureAnalysis(session, folder: root)
        }
        try await history.previewAnalytics(now: now)
        if ProcessInfo.processInfo.environment["WAYLINE_ANALYSIS_PREVIEW"] != nil {
            // Synthetic website rows only in the in-memory preview.
            let epoch = try await history.begin(now: now)
            var events = [TrafficDelta]()
            for host in ["api.openai.com", "www.qq.com.cn", "www.163.com", "www.apple.com", "mail.google.com"] {
                var row = Connection(session: now, started: now, process: .init(bundleID: "org.example.app"),
                                     host: host, ip: nil, port: 443, transport: "TCP", inbound: "HTTP",
                                     capture: "", domainSource: nil, origin: .configuration, rule: "", exit: .direct,
                                     revision: epoch, profile: "")
                row.ended = now
                events.append(.init(connection: row, uploaded: 0, downloaded: 100_000, isNew: true))
            }
            try await history.append(.init(recording: UUID(), sequence: 1, deltas: events, dropped: 0, incomplete: false),
                                     epoch: epoch, catalog: catalog, now: now)
        }
        await session.traffic.refresh()
        state.query.period = .week
        let overview = try await history.analysis(state.query, now: now)
        let lan = "lan:192.0.2.12"
        guard let app = overview.apps.rows.first(where: { $0.key == "com.apple.Safari" }),
              let client = overview.apps.rows.first(where: { $0.key == lan }),
              overview.apps.lanCount == 3, let node = overview.outlets.first else { throw Failure("缺少来源或出口排行") }
        let labels = AnalysisLabels(model: session.overview)
        guard labels.name(.app, lan) == "192.0.2.12", AnalysisLabels.process(lan).bundleID == nil,
              labels.matchesSource(lan, scope: .lan, search: "2.12"),
              !labels.matchesSource(lan, scope: .local, search: ""),
              labels.matchesSource(app.key, scope: .local, search: "apple.safari"),
              !labels.matchesSource("", scope: .lan, search: ""),
              !labels.matchesSource("", scope: .local, search: "") else { throw Failure("来源名称、分类或搜索错误") }
        state.open(.app, key: lan)
        let source = try await history.analysis(state.query, now: now)
        guard let destination = source.details.first, source.total == client.bytes, source.proxy > 0 else {
            throw Failure("局域网来源对账失败")
        }
        state.open(.target, key: destination.key, from: lan)
        let visited = try await history.analysis(state.query, now: now)
        guard visited.total == destination.bytes, visited.apps.rows.map(\.key) == [lan] else {
            throw Failure("访问来源混入其他流量")
        }
        state.open(.service, key: "github")
        state.query.detail = .app
        let used = try await history.analysis(state.query, now: now)
        guard used.details.map(\.key) == [lan], used.total > 0 else { throw Failure("服务来源筛选失败") }
        state.open(.path, key: node.key)
        let routed = try await history.analysis(state.query, now: now)
        guard routed.apps.rows.map(\.key) == [lan], routed.total == routed.proxy else { throw Failure("出口来源筛选失败") }
        let scope = AnalysisNavigation.Scope(sources: [lan], target: destination.key, label: "")
        func live(_ ip: String, _ host: String) -> Connection {
            Connection(session: now, started: now, process: .init(), host: host, ip: nil, port: 443,
                       transport: "TCP", inbound: "HTTP", capture: "", domainSource: nil, origin: .configuration,
                       rule: "", exit: .direct, revision: UUID(), profile: "", source: .init(.lan, ip: ip))
        }
        guard scope.matches(live("192.0.2.12", destination.key)), !scope.matches(live("192.0.2.18", destination.key)),
              !scope.matches(live("192.0.2.12", "other.example.org")) else { throw Failure("当前连接来源或目标不符") }
        state.query.filters.removeAll()
        state.open(.app, key: app.key)
        state.search = "Safari"
        state.position = app.key
        let profile = try await history.analysis(state.query, now: now)
        guard let target = profile.details.first, profile.total == app.bytes else { throw Failure("应用对账失败") }
        state.open(.target, key: target.key, from: app.key)
        let website = try await history.analysis(state.query, now: now)
        guard state.query.field == .host, website.total == target.bytes, website.apps.identifiedCount == 1 else {
            throw Failure("网站跳转遗漏来源")
        }
        state.query.filters.removeAll()
        state.open(.service, key: "github")
        let service = try await history.analysis(state.query, now: now)
        guard let site = service.details.first, site.key == "example.org" else { throw Failure("主域名归并错误") }
        state.open(.site, key: site.key, from: "github")
        let subset = try await history.analysis(state.query, now: now)
        guard subset.total == site.bytes, subset.targets.identifiedCount > 0 else { throw Failure("网站范围错误") }
        state.query.filters.removeAll()
        state.open(.path, key: node.key)
        let exit = try await history.analysis(state.query, now: now)
        guard let first = exit.apps.rows.first, exit.total == node.bytes, exit.total == exit.proxy,
              exit.series.points.reduce(0, { $0 + $1.down + $1.up }) == exit.total else { throw Failure("出口对账失败") }
        state.open(.app, key: first.key, from: node.key)
        guard try await history.analysis(state.query, now: now).total == first.bytes else { throw Failure("未保留出口") }
        state.reset()
        state.query.period = .week
        state.open(.owner, key: "")
        let unknown = try await history.analysis(state.query, now: now)
        guard let user = unknown.apps.rows.first else { throw Failure("缺少来源未知的应用") }
        state.open(.app, key: user.key, from: "")
        let filtered = try await history.analysis(state.query, now: now)
        guard filtered.total == user.bytes, filtered.total == filtered.proxy else { throw Failure("未知来源混入直连") }
        state.reset()
        let zoom = DateInterval(start: now.addingTimeInterval(-3600), end: now)
        state.query.zoom = zoom
        state.open(.app, key: app.key)
        state.open(.target, key: "192.0.2.12", from: app.key)
        guard state.query.field == .ip, state.query.filters[.target] == ["192.0.2.12"],
              state.query.filters[.app] == [app.key], state.query.zoom == zoom else { throw Failure("纯 IP 范围扩大") }
        state.reset()
        state.query.period = .week
        if let root = ProcessInfo.processInfo.environment["WAYLINE_ANALYSIS_PREVIEW"] {
            try await captureAnalysis(session, folder: root)
        } else {
            try await sourceSelectionChecks(session)
        }
        state.open(.app, key: app.key)
        state.search = "Safari"
        await session.traffic.change(TrafficPreferences())
        guard !session.traffic.enabled, session.traffic.usage?.earliest != nil,
              !session.traffic.needsPreparation(UUID()), state.query.field == .total,
              state.search.isEmpty, state.query.selected == nil else { throw Failure("关闭网络分析后未退出档案") }
        var preferences = TrafficPreferences()
        preferences.enabled = true
        await session.traffic.change(preferences)
        guard session.traffic.enabled, session.traffic.usage?.preferences.websites == false else {
            throw Failure("重新开启网络分析时恢复了网站明细开关")
        }
        state.open(.host, key: "site0.example.org")
        state.query.siteSearch = "example"
        await session.traffic.change(clear: .websites)
        guard state.query.siteSearch.isEmpty, state.query.selected == nil,
              state.query.field == .total else { throw Failure("未重置分析页面") }
        state.query.period = .week
        let cleared = try await history.analysis(state.query, now: now)
        guard cleared.total == overview.total, cleared.targets.identifiedCount == 0 else { throw Failure("清除影响基础统计") }
        state.open(.site)
        guard !session.traffic.failed, try await history.analysis(state.query, now: now).items.rows.isEmpty else {
            throw Failure("清理后仍有网站记录")
        }
    }

    // Exercise SwiftUI selection changes even in a test run without screenshot capture.
    static func sourceSelectionChecks(_ session: AppSession) async throws {
        let state = session.analysis
        defer { state.reset() }
        state.open(.site)
        state.query.filter(.app, "lan:192.0.2.18")
        let page = AnalysisPage(session: session, width: 1050, navigate: { _ in }).waylineTheme(.standard)
        let controller = NSHostingController(rootView: page)
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(.init(width: 1050, height: 760))
        window.orderBack(nil)
        defer { window.close() }
        func render() async throws {
            controller.view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }
        for _ in 0..<30 where state.query.selected == nil { try await render() }
        guard let site = state.query.selected else { throw Failure("网站未自动选中") }
        state.open(.app, key: "lan:192.0.2.18", from: site)
        for _ in 0..<5 { try await render() }
        guard state.query.selected == "lan:192.0.2.18" else { throw Failure("跳转时来源被覆盖") }
        state.query.filter(.app, "lan:192.0.2.12")
        for _ in 0..<30 where state.query.selected != "lan:192.0.2.12" { try await render() }
        guard state.query.selected == "lan:192.0.2.12" else { throw Failure("全局筛选未切换来源") }
    }

    static func captureAnalysis(_ session: AppSession, folder: String) async throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1140, height: 740),
                              styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let controller = NSHostingController(rootView: MainWindow(session: session, initialPage: .analysis).waylineTheme(.standard))
        controller.sizingOptions = []
        window.contentViewController = controller
        window.titleVisibility = .hidden
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        let state = session.analysis
        func capture(_ name: String) async throws {
            // A covered analysis page deliberately pauses its database task.
            try await Task.sleep(for: .milliseconds(950))
            if session.panel.activity.occluded {
                window.orderFrontRegardless()
                try await Task.sleep(for: .seconds(1))
            }
            guard !session.panel.activity.occluded else { throw Failure("验收窗口被遮挡") }
            window.selectNextKeyView(nil)
            guard let host = window.contentView?.superview else { throw Failure("无法读取窗口") }
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("无法读取网络分析") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let file = URL(fileURLWithPath: folder).appending(path: name + ".png")
            try bitmap.representation(using: .png, properties: [:])?.write(to: file)
        }
        if !session.traffic.enabled {
            for width in [1140, 900] {
                window.appearance = NSAppearance(named: width == 1140 ? .aqua : .darkAqua)
                window.setContentSize(.init(width: width, height: width == 1140 ? 740 : 560))
                try await capture("welcome-\(width)")
            }
            return
        }
        state.open(.total)
        window.setContentSize(.init(width: 1140, height: 740))
        let end = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970 / 300) * 300)
        for hours in [8, 1] {
            state.query.zoom = DateInterval(start: end.addingTimeInterval(-Double(hours * 3600)), end: end)
            try await capture("trend-\(hours)h")
        }
        state.query.zoom = nil
        state.query.period = .sixHours
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(.init(width: 1370, height: 850))
        state.open(.app, key: "lan:192.0.2.12")
        try await capture("sources")
        state.sourceScope = .lan
        state.search = "2.18"
        try await capture("sources-lan")
        guard state.query.selected == "lan:192.0.2.18" else { throw Failure("搜索来源后档案未切换") }
        state.sourceScope = .local
        state.search = ""
        try await capture("sources-local")
        guard let local = state.query.selected, AnalysisSourceScope.local.includes(local) else {
            throw Failure("本机分类显示了局域网来源")
        }
        state.open(.site, key: "example.org")
        state.query.filters[.app] = ["lan:192.0.2.12", "com.apple.Safari"]
        try await capture("source-filter")
        state.open(.app, key: "lan:192.0.2.12", from: "example.org")
        try await capture("source-from-website")
        guard state.query.selected == "lan:192.0.2.12", state.query.filters[.site] == ["example.org"] else {
            throw Failure("网站列表覆盖了跳转的来源")
        }
        state.query.filters[.app] = ["lan:192.0.2.18"]
        try await capture("source-global")
        guard state.query.selected == "lan:192.0.2.18" else { throw Failure("全局来源条件未切换档案") }
        state.query.filters.removeAll()
        state.open(.service, key: "github")
        state.query.detail = .app
        try await capture("service-sources")
        state.query.period = .week
        for (field, key, width) in [(TrafficDimension.total, "", 1370), (.app, "com.apple.Safari", 1370),
                                    (.site, "qq.com.cn", 1370), (.service, "github", 1370), (.path, "", 1370),
                                    (.total, "", 900), (.app, "lan:192.0.2.12", 900), (.site, "openai.com", 900),
                                    (.host, "mail.google.com", 900), (.ip, "", 900), (.owner, "", 1140),
                                    (.service, "github", 900), (.path, "Example 01", 900)] {
            window.appearance = NSAppearance(named: width > 1200 ? .aqua : .darkAqua)
            window.setContentSize(.init(width: width, height: width == 900 ? 560 : 760))
            state.open(field, key: key.isEmpty ? nil : key)
            try await capture("\(field.rawValue)-\(width)")
        }
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            var views = [NSScrollView]()
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               document.bounds.height > scroll.contentView.bounds.height + 20, scroll.bounds.width > 400 {
                views.append(scroll)
            }
            for child in view.subviews { views += scrollViews(child) }
            return views
        }
        guard let content = window.contentView, let scroller = scrollViews(content).first,
              let document = scroller.documentView else { throw Failure("出口详情无法滚动") }
        let gap = content.bounds.maxX - scroller.convert(scroller.bounds, to: content).maxX
        guard abs(gap) <= 1, scroller.scrollerStyle == .overlay, scroller.autohidesScrollers else {
            throw Failure("出口滚动区域未贴边或未使用浮动滚动条")
        }
        let width = document.bounds.width
        document.scroll(NSPoint(x: 0, y: document.bounds.height - scroller.contentView.bounds.height))
        try await capture("scrolled-900")
        guard abs(document.bounds.width - width) <= 1,
              abs(scroller.documentVisibleRect.maxY - document.bounds.maxY) <= 1 else { throw Failure("出口排行无法滚动到底部") }
        guard let back = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "[", charactersIgnoringModifiers: "[", isARepeat: false, keyCode: 33),
            !window.performKeyEquivalent(with: back) else { throw Failure("仍响应返回快捷键") }
        window.setContentSize(.init(width: 1140, height: 740))
        state.open(.site)
        state.query.siteSearch = "no-match.example.org"
        try await capture("search-1140")
        state.open(.total)
        state.query.filter(.app, "org.example.missing")
        try await capture("filtered-1140")
        await session.traffic.change(TrafficPreferences())
        try await capture("paused-1140")
        var basic = TrafficPreferences()
        basic.enabled = true
        await session.traffic.change(basic, clear: .websites)
        state.query.period = .week
        state.open(.site)
        try await capture("private-1140")
    }
}
