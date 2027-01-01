
import SwiftUI
import WaylineRuntimeAPI

// Compiled alongside WaylineMenu by Scripts/test-menu-session.sh.
@main @MainActor
private struct MenuSessionTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func dnsProtectionChecks(_ session: AppSession, local: LocalProxy) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); DNSModel.fixtureNetwork = nil }
        var environment = AppEnvironment.preview
        let files = DNSFiles(root: root)
        environment.dnsFiles = files
        var baseline = DNSNetwork()
        baseline.protected = ["example.org"]
        DNSModel.fixtureNetwork = baseline
        var saved = DNSSettings()
        saved.scope = "off"
        try files.save(saved)
        let dns = DNSModel(environment, overview: session.overview)
        let (config, network) = try dns.tunSnapshot()
        guard dns.protection == .off, dns.settings.scope == "system", dnsScopes["off"] == nil,
              network == baseline, config.scope == "core", config.ipv6, dns.settings.ipv6,
              try files.read() == saved else { throw Failure("旧配置被回写、自动开启或阻止了会话 DNS") }
        try dns.save(dns.settings)
        guard try files.read().scope == "system" else { throw Failure("未保存界面显示的独立范围") }
        dns.change { $0.scope = "core" }
        dns.simulateIndependent(true)
        guard dns.protection == .waiting, dns.hasStatistics else { throw Failure("无内核时误报已保护") }
        dns.simulateIndependent(false)
        dns.change { $0.ipv6 = false }
        guard try !dns.tunSnapshot().0.ipv6 else { throw Failure("TUN 忽略 IPv6 解析偏好") }
        dns.change { $0.ipv6 = true }
        dns.change { $0.fake = true }
        do { _ = try dns.tunSnapshot(); throw Failure("接受了 Fake-IP") } catch is DNSIssue {}
        dns.change { $0.fake = false }
        DNSModel.fixtureNetwork?.conflict = true
        dns.refresh()
        guard dns.network.conflict else { throw Failure("忽略外部默认登记") }
        dns.simulateIndependent(true)
        guard dns.cacheHitRate != "—" else { throw Failure("独立会话统计不可用") }
        local.simulateTUN(.startingTUN, network: baseline)
        guard dns.protection == .startingTUN, dns.readOnly else { throw Failure("提前显示 TUN 成功") }
        local.simulateTUN(.managedByTUN, network: baseline)
        dns.refresh()
        guard dns.protection == .managedByTUN, dns.network == baseline, !dns.hasStatistics, dns.cacheHitRate == "—" else {
            throw Failure("将本次登记误报为冲突或混用了独立统计")
        }
        do { try dns.save(saved); throw Failure("接管时允许保存") } catch is DNSIssue {}
        do { _ = try dns.probeNetwork(); throw Failure("未接入会话时允许测速") } catch is DNSIssue {}
        local.simulateTUN(.stoppingTUN)
        guard dns.protection == .stoppingTUN, dns.readOnly else { throw Failure("撤销中提前解锁") }
        dns.simulateIndependent(false)
        local.simulateTUN(.off)
        guard dns.protection == .off, !dns.readOnly, dns.settings.scope == "core",
              try files.read() == dns.settings else { throw Failure("停止后独立偏好变化") }
        do { _ = try dns.tunSnapshot(); throw Failure("未拒绝外部冲突") } catch is DNSIssue {}

        let client = IsolatedCaptureClient(), id = UUID()
        let capture = SystemCapture(client: client)
        session.overview.local = LocalProxy(local.engine, session.overview, session.subscriptions, session.logs, capture: capture)
        try await capture.prepareTUN(id)
        try await capture.verifyTUN(id)
        await client.externalEdit()
        await capture.endTUN()
        guard dns.protection == .uncertain, dns.readOnly else { throw Failure("未确认恢复时允许重新接管") }
        print("PASS standalone scopes, legacy settings, TUN activation, DNS snapshots and recovery")
    }

    static func main() {
        // NSApplication.run must own the outer event loop. Starting it inside a
        // main-actor task blocks dispatch of the task that verifies Dock reopen.
        if CommandLine.arguments.contains("--dock-reopen") {
            dockReopen()
            return
        }
        // AppKit can stop the main run loop when a control animation ends.
        // Only the completed test task may signal success.
        Task { @MainActor in
            await runChecks()
            exit(EXIT_SUCCESS)
        }
        // AppKit must dispatch window occlusion events for the analysis preview to refresh.
        if CommandLine.arguments.contains("--analysis"), ProcessInfo.processInfo.environment["WAYLINE_ANALYSIS_PREVIEW"] != nil {
            NSApplication.shared.run()
        }
        while RunLoop.main.run(mode: .default, before: .distantFuture) {}
        exit(EXIT_FAILURE)
    }

    static func runChecks() async {
        do {
            if CommandLine.arguments.contains("--analysis") {
                try await analysisChecks()
                print("PASS analysis")
                return
            }
            if CommandLine.arguments.contains("--overview") {
                _ = NSApplication.shared
                try await overviewChecks()
                print("PASS overview")
                return
            }
            if CommandLine.arguments.contains("--dns-handoff") {
                _ = NSApplication.shared
                try await networkRecovery()
                try await serviceRequests()
                try await dnsHandoff()
                return
            }
            if CommandLine.arguments.contains("--tun-startup-errors") {
                var environment = AppEnvironment.preview
                environment.runtime = RuntimeSession(bridge: MockBridge())
                let session = AppSession(environment: environment)
                guard let local = session.overview.local else { throw Failure("缺少模拟内核") }
                await local.testTUNStartupErrors()
                _ = NSApplication.shared
                try await networkRecovery()
                try await tunMenuControls()
                try await tunConfigurationBurst()
                try await dnsProtectionChecks(session, local: local)
                print("PASS TUN startup errors after rollback")
                return
            }
            if CommandLine.arguments.contains("--configuration-burst"),
               let port = Int(CommandLine.arguments[2]), let web = Int(CommandLine.arguments[3]) {
                _ = NSApplication.shared
                try await configurationBurst(port: port, web: web)
                return
            }
            if CommandLine.arguments.contains("--rule-diagnostic") {
                _ = NSApplication.shared
                try await ruleDiagnostic()
                return
            }
            if CommandLine.arguments.contains("--local-runtime") {
                _ = NSApplication.shared
                try await localApp()
                return
            }
            if CommandLine.arguments.contains("--capture-controls"),
               let folder = ProcessInfo.processInfo.environment["WAYLINE_CAPTURE_PREVIEW"] {
                _ = NSApplication.shared
                try await captureControls(folder)
                return
            }
            if CommandLine.arguments.contains("--server-checks") {
                _ = NSApplication.shared
                try hostedMenuLocalization()
                try fieldFocusRing()
                try feedbackLayout()
                try ruleSearchChecks()
                try await ruleAddressFocus()
                try await verificationShortcuts()
                try await inheritedMissingExit()
                try await partialGroupReference()
                try await verificationSources()
                try await verificationEvidence()
                try await selectionChecks()
                try await globalSearchChecks()
                try await pageHeaders()
                try await noticeLayouts()
                try await serverChecks()
                try await chainChecks()
                print("通过：个人服务器与代理链测速和列表")
                return
            }
            if CommandLine.arguments.contains("--software-update") {
                _ = NSApplication.shared
                try await softwareUpdateChecks()
                print("通过：自动检查、下载前复查、共享进度、取消重试和跨启动缓存")
                return
            }
            if CommandLine.arguments.contains("--benchmark-proxies") {
                try await benchmarkProxyWindow()
                return
            }
            try await run()
            print("通过：主窗口与菜单栏共享接管状态，分流规则顺序、启用和暂停状态保持一致")
        } catch {
            print("菜单栏会话测试失败：\(error)")
            exit(1)
        }
    }

    // Run with an AppKit event loop so the main window can remain key behind
    // a non-key window when the Dock sends the reopen event.
    static func dockReopen() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let session = AppSession(environment: .preview)
        let bar = WaylineMenu(session: session)
        let delegate = AppDelegate()
        delegate.session = session
        let frame = NSRect(x: 100, y: 100, width: 400, height: 300)
        let main = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        let cover = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        session.panel.attach(main) { fatalError("已挂载的主窗口不应重建") }
        app.activate(ignoringOtherApps: true)
        main.makeKeyAndOrderFront(nil)
        Task { @MainActor in
            do {
                try await waitFor("测试窗口未激活") { app.isActive && main.isKeyWindow }
                try bar.checkStatusClick()
                cover.orderFront(nil)
                guard main.isKeyWindow, app.orderedWindows.first === cover else {
                    throw Failure("未能遮挡仍持有键盘焦点的主窗口")
                }
                guard !delegate.applicationShouldHandleReopen(app, hasVisibleWindows: true),
                      app.orderedWindows.first === main else { throw Failure("点击 Dock 未置前主窗口") }
                print("通过：Dock 重新置前被遮挡的主窗口")
                exit(0)
            } catch {
                print(error)
                exit(1)
            }
        }
        app.run()
    }

    static func waitFor(_ message: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw Failure(message) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func globalSearchChecks() async throws {
        var environment = AppEnvironment.subscriptionPreview(2)
        environment.repository = try SubscriptionFiles.libraryPreview(environment.subscriptions)
        environment.previewLibrary = {
            var rule = PersonalRule()
            rule.name = "示例规则"
            rule.addresses = ["login.example.org"]
            rule.exit = .direct
            return try PersonalLibrary().binding(PersonalFiles.bundledServices()).replacingRules([rule])
        }
        let session = AppSession(environment: environment)
        let model = session.overview
        try await waitFor("全局搜索样例未加载") {
            model.configurations.count == 2 && model.personal.document != nil
        }
        let profile = model.profile
        let source = session.subscriptions.selectedID
        func hits(_ term: String) -> [SearchResult] { SearchResult.results(term, session: session) }
        let proxy = hits("代理")
        guard proxy.prefix(3).map(\.id) == [.page(.proxies), .setting(.capture), .setting(.ports)],
              hits("Proxy").first?.id == .page(.proxies),
              hits("登录时自动启动").first?.id == .setting(.login),
              hits("  ").isEmpty, hits("no-such-resource-000").isEmpty else {
            throw Failure("页面、设置或空结果排序错误")
        }
        let search = GlobalSearch()
        search.query = "  "
        guard !search.searching else { throw Failure("空白输入应保留导航") }
        search.query = "代理"
        guard search.searching, search.selection == nil else { throw Failure("输入时应显示未选中的侧栏结果") }
        search.move(1, in: proxy)
        guard search.selection == .page(.proxies) else { throw Failure("首次向下应选择第一项") }
        search.move(1, in: proxy)
        guard search.selection == .setting(.capture) else { throw Failure("未选择第二项") }
        search.query = "示例节点 1"
        let nodes = hits(search.query).filter { $0.title == search.query }
        guard search.selection == nil, nodes.count == 2, Set(nodes.map(\.id)).count == 2,
              Set(nodes.map(\.detail)).count == 2 else { throw Failure("未区分同名节点的所属订阅") }
        guard let rule = model.personal.value.editableRules.first(where: { $0.name == "示例规则" }),
              hits("login.example.org").first?.id == .rule(rule.id),
              hits("ChatGPT").contains(where: { if case .service = $0.id { true } else { false } }),
              model.profile == profile, session.subscriptions.selectedID == source else {
            throw Failure("规则与服务搜索失败，或输入时改变了配置选择")
        }

        let window = NSWindow(contentViewController: NSHostingController(
            rootView: MainWindow(session: session, initialPage: .rules)))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 1100, height: 700))
        window.makeKeyAndOrderFront(nil)
        try await waitFor("规则页未显示") {
            window.toolbar?.visibleItems?.contains { $0.itemIdentifier.rawValue.hasPrefix("pageTitle.\(Destination.rules.rawValue)") } == true
        }
        func searchField(in view: NSView) -> SearchResultEditor.Field? {
            if let field = view as? SearchResultEditor.Field { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        guard let content = window.contentView, let field = searchField(in: content) else {
            throw Failure("侧栏搜索框未显示")
        }
        // The rules field can already be editing on launch. Start in the sidebar
        // so the wait below observes the focus change requested by ⌘F.
        field.selectText(nil)
        try await waitFor("侧栏搜索框未取得初始焦点") { field.currentEditor() != nil }
        guard let find = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3),
            window.performKeyEquivalent(with: find) else { throw Failure("规则查找快捷键不可用") }
        try await waitFor("规则搜索未聚焦") { window.firstResponder is NSTextView && field.currentEditor() == nil }
        session.navigation.searchRequested = true
        try await waitFor("全局搜索未聚焦") { field.currentEditor() != nil }
        try await Task.sleep(for: .milliseconds(300))
        guard field.currentEditor() != nil else {
            throw Failure("空规则搜索框抢回了全局搜索焦点")
        }
        print("PASS global search")
    }

    static func pageHeaders() async throws {
        let session = AppSession(environment: .subscriptionPreview(2))
        let window = NSWindow(contentViewController: NSHostingController(rootView: MainWindow(session: session)))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.styleMask.insert([.resizable, .fullSizeContentView])
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        window.orderBack(nil)

        for width in [1180, 900] {
            window.setContentSize(NSSize(width: width, height: 700))
            for page in Destination.allCases + [.overview, .dns, .overview] {
                session.navigation.destination = page
                try await waitFor("顶栏未显示：\(page.rawValue)，窗口宽度 \(width)") {
                    guard session.navigation.destination == nil else { return false }
                    return window.toolbar?.visibleItems?.contains { item in
                        let id = item.itemIdentifier.rawValue
                        let title = "pageTitle.\(page.rawValue)"
                        guard id == title || id == title + ".compact", let view = item.view else { return false }
                        // On macOS 15 an empty, reused toolbar item still reports itself as visible.
                        return !view.isHiddenOrHasHiddenAncestor && view.visibleRect.width > 10 && view.visibleRect.height > 10
                    } == true
                }
            }
        }
        print("PASS main window page headers")
    }

    static func noticeLayouts() async throws {
        func splitView(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView { return split }
            for child in view.subviews {
                if let split = splitView(in: child) { return split }
            }
            return nil
        }

        func check(_ session: AppSession, page: Destination) async throws {
            let host = NSHostingController(rootView: MainWindow(session: session, initialPage: page))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.styleMask.insert([.resizable, .fullSizeContentView])
            window.toolbarStyle = .unified
            window.titleVisibility = .hidden
            window.setContentSize(NSSize(width: 900, height: 560))
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(250))
            host.view.layoutSubtreeIfNeeded()
            guard let split = splitView(in: host.view), let frame = window.contentView?.superview else {
                throw Failure("未挂载主窗口分栏")
            }
            let rect = split.convert(split.bounds, to: frame)
            guard rect.height > 0, rect.minY >= -1, rect.maxY <= frame.bounds.height + 1 else {
                throw Failure("\(page.rawValue)长提示使分栏超出窗口，分栏 \(rect)，窗口 \(frame.bounds)")
            }
        }

        var environment = AppEnvironment.subscriptionPreview(3)
        environment.repository = try SubscriptionFiles.libraryPreview(environment.subscriptions)
        environment.previewLibrary = {
            var rule = PersonalRule()
            rule.name = "示例规则"
            rule.addresses = ["login.example.org"]
            rule.exit = .direct
            return try PersonalLibrary().replacingRules([rule])
        }
        let session = AppSession(environment: environment)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        await session.subscriptions.importFiles(["a.yaml", "b.yaml"].map { folder.appending(path: $0) })
        guard session.subscriptions.errorMessage != nil else { throw Failure("未出现批量导入失败提示") }
        try await check(session, page: .subscriptions)
        session.subscriptions.errorMessage = nil

        let model = session.overview
        _ = model.settings.update {
            $0.systemProxy.automatic = false
            $0.systemProxy.serviceIDs = ["missing"]
            $0.general.proxyStartup = .automatic
        }
        _ = StartupPreferences(store: model.settings, service: environment.makeLoginItem(), power: model.power)
        guard model.settings.startBlock?.automatic == true else { throw Failure("未出现自动启动受阻提示") }
        try await check(session, page: .overview)
        model.settings.dismissStartBlock()

        // After a failed reload keep the previous rules and one recovery notice on each page.
        try await waitFor("示例规则未载入") { model.personal.document != nil && !model.personal.busy }
        model.personal.failure = String(localized: "无法读取个人代理和规则，请检查本地文件和访问权限。", table: "Proxies")
        try await waitFor("未出现个人配置读取错误") { model.compositionIssue == .library }
        for page in [Destination.overview, .proxies, .rules] {
            try await check(session, page: page)
        }
        print("PASS main window notice layouts")
    }

    static func checkCorePresentation(_ session: AppSession, rule: PersonalRule) async throws {
        let model = session.overview
        let name = model.core.descriptor.name
        let hits = session.feedback.presentation.results(name, coreName: name)
        guard hits.contains(where: { $0.id == .engine }), hits.contains(where: { $0.id == .environment }),
              model.core.preview(rule, target: "Office")?.contains("8443") == true else {
            throw Failure("内核信息搜索或规则预览不可用")
        }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                             styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = NSHostingView(rootView: AboutSettingsView(session: session))
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.contentView = NSHostingView(rootView: KernelSettingsView(editor: session.kernelEditor, model: model)
            .environment(session.feedback).environment(\.settingLocation, SettingLocation(field: .engine, level: nil)))
        panel.orderBack(nil)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 540),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        let request = RuleSheet(rule: rule, revision: model.personal.value.ruleSet.revision)
        sheet.contentView = NSHostingView(rootView: PersonalRuleEditor(model: model, request: request) { _ in })
        panel.beginSheet(sheet, completionHandler: nil)
        defer { panel.endSheet(sheet) }
        for (appearance, size) in [(NSAppearance.Name.aqua, NSSize(width: 1100, height: 720)),
                                   (.darkAqua, NSSize(width: 900, height: 560))] {
            panel.appearance = NSAppearance(named: appearance)
            sheet.appearance = panel.appearance
            panel.setContentSize(size)
            panel.contentView?.layoutSubtreeIfNeeded()
            sheet.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            guard panel.attachedSheet === sheet else { throw Failure("未挂载分流规则编辑器") }
        }
    }

    static func hostedMenuLocalization() throws {
        let menu = WaylineRowMenu.hosting(Group {
            Button("单独测速") {}
            Button(String(localized: "查看详情")) {}
            Menu("复制") { Button("检测") {} }
        })
        menu.update()
        let expected = ["单独测速", "查看详情", "复制"].map { NSLocalizedString($0, comment: "") }
        guard menu.items.map(\.title) == expected, let submenu = menu.items.last?.submenu else {
            throw Failure("行菜单语言与应用语言不一致")
        }
        submenu.update()
        guard submenu.items.map(\.title) == [String(localized: "检测")] else {
            throw Failure("行子菜单语言与应用语言不一致")
        }
        print("PASS hosted menu localization", Bundle.main.preferredLocalizations.first ?? "")
    }

    static func fieldFocusRing() throws {
        for scale: CGFloat in [1, 2] {
            try checkFieldFocusRing(scale: scale, contrast: .standard, errorAlpha: 0.10, outlineWidth: 1)
            try checkFieldFocusRing(scale: scale, contrast: .increased, errorAlpha: 0.16, outlineWidth: 2)
        }
    }

    private static func checkFieldFocusRing(scale: CGFloat, contrast: ColorSchemeContrast,
                                            errorAlpha: CGFloat, outlineWidth: Int) throws {
        for (focused, invalid, disabled) in [(true, false, false), (true, true, false),
                                             (false, false, false), (false, true, false),
                                             (true, false, true), (true, true, true)] {
            let state = "\(contrast) \(Int(scale))× focused=\(focused) invalid=\(invalid) disabled=\(disabled)"
            let field = WaylineField(focused: focused, issue: invalid ? "Invalid" : nil) { Spacer() }
                .frame(width: 120).disabled(disabled).padding(4)
                .waylineTheme(.standard).environment(\.displayScale, scale)
                // SwiftUI exposes colorSchemeContrast as read-only. Override only this renderer's environment.
                .environment(\._colorSchemeContrast, contrast)
            let renderer = ImageRenderer(content: field)
            renderer.scale = scale
            guard let image = renderer.cgImage, image.width == Int(128 * scale), image.height == Int(38 * scale)
            else { throw Failure("焦点外环改变了输入框尺寸：\(state)") }
            let rep = NSBitmapImageRep(cgImage: image)
            let active = focused && !disabled
            let pixels = Int(scale)
            // From the outside in: 1 pt clear, 3 pt ring, then the outline and the field fill.
            let limit = active ? 4 + outlineWidth + 1 : 4
            for offset in 0..<(limit * pixels) {
                let midX = image.width / 2, midY = image.height / 2
                for (x, y) in [(offset, midY), (image.width - 1 - offset, midY),
                               (midX, offset), (midX, image.height - 1 - offset)] {
                    guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else {
                        throw Failure("无法读取输入框外环：\(state)")
                    }
                    // The neutral field fill also has a slight blue tint in dark mode.
                    let redMinusBlue = color.redComponent - color.blueComponent
                    let hasTint = invalid ? redMinusBlue > 0.2 : redMinusBlue < -0.2
                    if !active || offset < pixels {
                        guard color.alphaComponent == 0 else { throw Failure("输入框外环超出范围：\(state)") }
                    } else if offset < 4 * pixels {
                        let expected = invalid ? errorAlpha : 0.16
                        guard abs(color.alphaComponent - expected) < 0.01 else {
                            throw Failure("焦点外环不透明度异常：\(state)，预期 \(expected)，实际 \(color.alphaComponent)")
                        }
                        guard hasTint else { throw Failure("焦点外环颜色不正确：\(state)") }
                    } else if hasTint != (offset < (4 + outlineWidth) * pixels) {
                        throw Failure("聚焦内描边应为 \(outlineWidth) pt：\(state)")
                    }
                }
            }
        }
    }

    static func feedbackLayout() throws {
        // An overlay must not change the ideal height, even at narrow widths.
        func size(_ issue: String?, focused: Bool, width: CGFloat) -> CGSize {
            let form = VStack(spacing: 12) {
                WaylineField(focused: focused, issue: issue) { Spacer() }
                WaylineField(focused: !focused) { Spacer() }
            }.padding(12).frame(width: width).waylineFeedbackLayer().waylineTheme(.standard)
            return NSHostingController(rootView: form).sizeThatFits(in: .init(width: width, height: 500))
        }
        for width: CGFloat in [180, 320, 640] {
            let normal = size(nil, focused: false, width: width)
            for message in [String(localized: "端口范围为 1–65535", table: "Subscriptions"),
                            "端口必须是有效的整数，请检查输入的端口范围。",
                            "Enter a whole number between 1 and 65535, then try again."] {
                for focused in [true, false] {
                    guard size(message, focused: focused, width: width) == normal else {
                        throw Failure("校验气泡改变了表单尺寸")
                    }
                }
            }
        }
        print("PASS floating field feedback layouts")
    }

    static func componentChecks() async throws {
        try fieldFocusRing()
        try feedbackLayout()
        let last = WaylinePageRange(count: 101, size: 50, index: 8)
        guard last.index == 2, last.range == 100..<101, last.summary == "101–101 / 101",
              WaylinePageRange(count: 0, size: 50, index: 0).range.isEmpty,
              WaylinePageRange(count: 100, size: 50, index: 0).last == 1,
              WaylinePageRange(count: 3, size: 50, index: -1).range == 0..<3
        else { throw Failure("分区分页越界") }
        guard WaylineNumberField.adjacent(32, in: 32...65536, by: 256) == 288,
              WaylineNumberField.adjacent(65520, in: 32...65536, by: 256) == 65536,
              WaylineNumberField.adjacent(100, in: 32...65536, by: -256) == 32,
              WaylineNumberField.adjacent(.max, in: 1...65535, by: 1) == 65535
        else { throw Failure("数字控件边界处理错误") }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        guard WaylineClipboard.write("sample", to: board), WaylineClipboard.write("second", to: board),
              board.string(forType: .string) == "second" else { throw Failure("隔离剪贴板写入失败") }

        func measure(_ view: some View, width: CGFloat) -> CGSize {
            NSHostingController(rootView: view.waylineTheme(.standard))
                .sizeThatFits(in: .init(width: width, height: 900))
        }
        let segments = WaylineSegments(title: "认证方式", values: ["密码", "私钥"], selection: .constant("密码")) { $0 }
        let field = WaylineTextField(title: "密码", text: .constant(""), kind: .secure(revealable: true))
        guard measure(field, width: 240).height == 30,
              measure(Button("保存") {}.buttonStyle(.waylinePrimary).controlSize(.large), width: 100).height == 28,
              measure(segments, width: 150).height == 26 else {
            throw Failure("表单控件高度与基础组件规范不符")
        }
        let action = Button {} label: { Color.clear.frame(width: 40, height: 12) }
            .buttonStyle(.waylineGhost)
        for (size, expected) in [(ControlSize.regular, CGSize(width: 60, height: 28)),
                                 (.small, CGSize(width: 56, height: 24))] {
            guard measure(action.controlSize(size), width: 120) == expected,
                  measure(action.controlSize(size).waylineLoading(true), width: 120) == expected else {
                throw Failure("文字按钮留白或加载状态尺寸异常")
            }
        }
        // Simulate fractional and integral title groups without depending on the installed font.
        for width: CGFloat in [265.5, 266] {
            let title = PageTitleLayout { Color.clear.frame(width: width, height: 26) }
            let size = measure(title, width: 500)
            guard size == CGSize(width: 266, height: 26) else {
                throw Failure("顶栏标题组宽度 \(width) 未对齐系统工具栏占位，实测 \(size)")
            }
        }
        let filters = WaylineFilterBar {
            WaylineSearchField(title: "搜索测试", query: .constant("")).waylineFilterSearch()
            Toggle("仅异常", isOn: .constant(true)).waylineCheckbox(.compact)
            Button("清除筛选") {}.buttonStyle(.waylineSecondary)
        }
        let info = WaylineInfoRow("目标地址", value: "long.testing.example.org:8080", column: 76)
        let closed = DisclosureGroup("详细信息", isExpanded: .constant(false)) { info }
            .disclosureGroupStyle(WaylineDisclosureStyle())
        let opened = DisclosureGroup("详细信息", isExpanded: .constant(true)) { info }
            .disclosureGroupStyle(WaylineDisclosureStyle())
        guard measure(filters, width: 240).height > measure(filters, width: 520).height,
              measure(opened, width: 240).height > measure(closed, width: 240).height,
              measure(info, width: 150).width <= 151,
              measure(WaylinePagination(last) { _ in }, width: 240).height <= 28,
              measure(WaylineHelpPopover(title: "规则说明") {
                  Text(String(repeating: "测试长说明。", count: 200))
              }, width: 360).height < 500 else { throw Failure("控件换行、折叠或浮层高度异常") }

        guard let folder = ProcessInfo.processInfo.environment["WAYLINE_COMPONENT_PREVIEW"] else { return }
        let content = VStack(alignment: .leading, spacing: 12) {
            filters
            opened
            WaylineNumberField(title: "缓存容量", text: .constant("4096"), bounds: 32...65536, unit: "条", step: 256)
            WaylineCopyButton(title: "复制测试地址") { "test.example.org" }.buttonStyle(.waylineSecondary)
            WaylinePagination(last) { _ in }
            WaylinePagination(historyPage: 2, newer: {}, older: nil)
            WaylineCodeEditor(title: "域名", text: .constant("*.example.org\n*.example.com")).frame(height: 84)
            YAMLTextView(text: .constant("name: example\nport: 443"), editable: false).frame(height: 88)
        }.padding().background(Color(nsColor: .windowBackgroundColor)).waylineTheme(.standard)
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)
        for (appearance, width) in [(NSAppearance.Name.aqua, 540.0), (.darkAqua, 290.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 590))
            try await Task.sleep(for: .milliseconds(350))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("无法捕获组件") }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("components-\(Int(width)).png"))
        }
    }

    static func captureControls(_ folder: String) async throws {
        let session = AppSession(environment: .subscriptionPreview(0))
        let model = session.overview
        model.power.stop()
        model.capture = .tun
        guard !model.tunEnabled, !model.systemProxyEnabled else { throw Failure("已保存方式不能显示为运行中") }
        let content = NetworkCaptureView(model: model, editor: session.captureEditor, openPorts: {})
            .environment(session.feedback).waylineTheme(.standard)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)
        let analysis = NSHostingView(rootView: AdvancedSettingsView(session: session)
            .environment(session.feedback).environment(\.settingLocation, SettingLocation(field: .networkHistory, level: nil))
            .waylineTheme(.standard).background(Color(nsColor: .windowBackgroundColor)))
        analysis.sizingOptions = []
        window.contentView = analysis
        for (appearance, width) in [(NSAppearance.Name.aqua, 780.0), (.darkAqua, 580.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 540))
            if width == 580 {
                guard var prefs = session.traffic.usage?.preferences else { throw Failure("未加载网络统计偏好") }
                prefs.enabled = true
                prefs.websites = true
                await session.traffic.change(prefs)
            }
            try await Task.sleep(for: .milliseconds(400))
            window.selectNextKeyView(nil)
            analysis.layoutSubtreeIfNeeded()
            guard !session.traffic.failed, session.traffic.usage?.preferences.enabled == (width == 580),
                  let rep = analysis.bitmapImageRepForCachingDisplay(in: analysis.bounds) else { throw Failure("无法验证网络分析设置") }
            analysis.cacheDisplay(in: analysis.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("analysis-\(Int(width)).png"))
        }
        window.contentView = host
        try await proxyRecoveryNotices(window, folder: folder)
        window.contentView = host
        for (appearance, width) in [(NSAppearance.Name.aqua, 780.0), (.darkAqua, 620.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 540))
            try await Task.sleep(for: .milliseconds(350))
            if width == 620 {
                model.tunEnabled = true
                try await waitFor("TUN 开关未独立打开") { model.tunEnabled }
                guard !model.systemProxyEnabled && model.canToggle(.system) else { throw Failure("系统代理不能独立打开") }
                model.systemProxyEnabled = true
                try await waitFor("两个开关没有同时打开") { model.systemProxyEnabled && model.tunEnabled }
            }
            window.selectNextKeyView(nil)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("无法捕获网络接管控件") }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("capture-\(Int(width)).png"))
            session.kernelEditor.draft.processMode = .off
            session.kernelEditor.draft.speedTest.timeout = width == 620 ? 8 : 5
            for field in [SettingID.fingerprint, .process, .measure, .engine] {
                let kernel = NSHostingView(rootView: KernelSettingsView(editor: session.kernelEditor, model: model, testingPage: field == .measure)
                    .environment(session.feedback).environment(\.settingLocation, SettingLocation(field: field, level: nil))
                    .waylineTheme(.standard).background(Color(nsColor: .windowBackgroundColor)))
                kernel.sizingOptions = []
                window.contentView = kernel
                window.setContentSize(.init(width: width, height: 900))
                try await Task.sleep(for: .milliseconds(250))
                window.selectNextKeyView(nil)
                kernel.layoutSubtreeIfNeeded()
                guard let image = kernel.bitmapImageRepForCachingDisplay(in: kernel.bounds) else { throw Failure("无法捕获内核设置") }
                kernel.cacheDisplay(in: kernel.bounds, to: image)
                try image.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("kernel-\(field)-\(Int(width)).png"))
            }
            window.contentView = host
        }
    }

    static func toggleLayouts() async throws {
        func size(_ view: some View, width: CGFloat = 280) -> CGSize {
            NSHostingController(rootView: view.waylineTheme(.standard))
                .sizeThatFits(in: CGSize(width: width, height: 500))
        }
        let enabled = Toggle("启用测试规则", isOn: .constant(true))
        // On macOS 27 sizeThatFits reports the regular switch for every
        // control size. Compare intrinsic sizes with a native small switch.
        func intrinsic(_ view: some View) -> CGSize {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 80),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingController(rootView: view.waylineTheme(.standard))
            window.contentViewController = host
            window.orderBack(nil)
            host.view.layoutSubtreeIfNeeded()
            return host.view.fittingSize
        }
        let regular = intrinsic(enabled.waylineSwitch().labelsHidden())
        let compact = intrinsic(enabled.waylineSwitch(.compact).labelsHidden())
        let small = intrinsic(enabled.toggleStyle(.switch).controlSize(.small).labelsHidden())
        let toolbar = enabled.waylineToolbarSwitch()
        let initialWidth = size(toolbar).width
        let mountedWidth = intrinsic(toolbar).width
        guard initialWidth == small.width, mountedWidth == small.width else {
            throw Failure("顶栏开关首次测量宽度 \(initialWidth)，挂载后 \(mountedWidth)，系统小号开关 \(small.width)")
        }
        let filter = Toggle("仅看异常", isOn: .constant(false)).waylineCheckbox(.compact)
        let consent = Toggle("允许自动测速和通过所选个人代理转发流量", isOn: .constant(true)).waylineCheckbox()
        let narrow = size(consent, width: 160)
        guard compact.width > 0, compact.width < regular.width, compact == small,
              size(filter).height <= 26, narrow.width <= 161, narrow.height > size(consent, width: 450).height
        else { throw Failure("开关尺寸或复选框换行异常 \(regular) \(compact) \(narrow)") }

        guard let folder = ProcessInfo.processInfo.environment["WAYLINE_TOGGLE_PREVIEW"] else { return }
        let content = VStack(alignment: .leading, spacing: 14) {
            WaylineSettingsRow(title: "启用测试规则") { enabled.waylineSwitch() }
            HStack {
                Text("测试规则")
                Spacer()
                enabled.waylineSwitch(.compact).labelsHidden()
            }
            Toggle("启用健康检查", isOn: .constant(true)).waylineSwitch(fillsWidth: true)
            Toggle("懒惰检查", isOn: .constant(false)).waylineSwitch(fillsWidth: true).disabled(true)
            filter
            consent
        }.padding().background(Color(nsColor: .windowBackgroundColor)).waylineTheme(.standard)
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)
        for (appearance, width) in [(NSAppearance.Name.aqua, 460.0), (.darkAqua, 240.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 310))
            try await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("无法捕获控件") }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("toggles-\(Int(width)).png"))
        }
    }

    static func feedbackStates() async throws {
        guard DNSPage.emptyTitle(tab: "查询记录", search: "", filter: "", extra: true, hasData: true) == "没有异常查询",
              DNSPage.emptyTitle(tab: "查询记录", search: "sample", filter: "", extra: true, hasData: true) == "没有匹配项",
              DNSPage.emptyTitle(tab: "Hosts", search: "", filter: "", extra: true, hasData: true) == "没有冲突的映射",
              DNSPage.emptyTitle(tab: "Hosts", search: "", filter: "", extra: true, hasData: false) == "暂无 Hosts 映射",
              DNSPage.emptyTitle(tab: "服务器", search: "sample", filter: "", extra: false, hasData: false) == "暂无 DNS 服务器"
        else { throw Failure("DNS 空列表与筛选无匹配混淆") }

        func size(_ view: some View, width: CGFloat = 280) -> CGSize {
            NSHostingController(rootView: view.waylineTheme(.standard))
                .sizeThatFits(in: CGSize(width: width, height: 500))
        }
        let compact = size(WaylineEmptyState(title: "暂无连接", size: .compact))
        let local = size(WaylineEmptyState(title: "暂无连接", size: .standard))
        let full = size(WaylineEmptyState(title: "暂无连接"))
        let loading = size(WaylineLoadingState("正在读取…", style: .local))
        let delayed = size(WaylineLoadingState("正在读取…", style: .local, delayed: true))
        guard compact.height < local.height, local.height < full.height, compact.height <= 26,
              loading == delayed, size(WaylineLoadingState("检测中", style: .inline)).height <= 26
        else { throw Failure("空状态或加载提示改变了紧凑行尺寸") }
        let retry = Button("重新读取") {}.buttonStyle(.waylineSecondary).controlSize(.small)
        let notice = WaylineNotice("连接超时，已保留上次成功的配置。请检查网络后重试。",
                                   title: "配置更新失败") { retry }.dismissible {}
        let narrow = size(notice)
        let wide = size(notice, width: 600)
        guard narrow.width <= 281, narrow.height > wide.height,
              size(WaylineNotice("保存成功", kind: .success, inline: true)).height <= 26
        else { throw Failure("长提示没有按宽度重排或行内反馈过高") }

        guard let folder = ProcessInfo.processInfo.environment["WAYLINE_CARD_PREVIEW"] else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 580),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = VStack(spacing: 12) {
            notice
            WaylineNotice("查询记录仅保存在内存中。", kind: .info)
            WaylineNotice("设置已保存", kind: .success, inline: true)
            WaylineLoadingState("正在加载节点…", style: .local, delayed: true)
            WaylineEmptyState(title: "没有匹配的节点", size: .standard, reset: .init(searchOnly: true) {})
            Divider()
            WaylineErrorState("无法读取磁盘日志", detail: "请检查目录权限后重试。") { retry }
        }.padding().background(Color(nsColor: .windowBackgroundColor)).waylineTheme(.standard)
        let host = NSHostingView(rootView: content)
        // The containing pane, not the hosting view's minimum size at zero width, sets the proposal.
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 540, height: 580)
        window.contentView = host
        window.orderBack(nil)
        for (appearance, width) in [(NSAppearance.Name.aqua, 540.0), (.darkAqua, 310.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 580))
            try await Task.sleep(for: .milliseconds(350))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1, host.bounds.height <= 581,
                  let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw Failure("反馈操作超出窗口")
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("feedback-\(Int(width)).png"))
        }
    }

    static func badgeStates() throws {
        let theme = WaylineTheme.standard
        for dark in [true, false] {
            func size(_ view: some View) -> CGSize {
                let root = view.waylineTheme(theme).environment(\.colorScheme, dark ? .dark : .light)
                return NSHostingController(rootView: root).sizeThatFits(in: CGSize(width: 180, height: 60))
            }
            for variant in [WaylineBadgeSize.compact, .regular] {
                let height: CGFloat = variant == .compact ? 16 : 18
                let dot: CGFloat = variant == .compact ? 5 : 6
                guard size(WaylineStatusDot(.warning, size: variant)) == CGSize(width: dot, height: dot),
                      size(WaylineStatusBadge(.init("正常", .success), marker: .symbol, size: variant)).height == height,
                      size(WaylineStatusBadge(.init("更新中", .progress), size: variant)).height == height,
                      size(WaylineTag("本地文件", size: variant)).height == height,
                      size(WaylineCountBadge(0, size: variant)).height == height,
                      size(WaylineCountBadge(11, size: variant)) == size(WaylineCountBadge(88, size: variant)),
                      size(WaylineCountBadge(12345, size: variant)).width > size(WaylineCountBadge(1, size: variant)).width
                else { throw Failure("状态标签与数量徽章尺寸或数字对齐错误") }
            }
        }
        guard PowerSession.Phase.starting(1).badgeStatus.tone == .progress,
              PowerSession.Phase.stopped.badgeStatus.tone == .neutral,
              PowerSession.Phase.failed.badgeStatus.tone == .error,
              PowerSession.Phase.localOnly.badgeStatus == .init("本地代理运行中", .success),
              DNSPage.protectionStatus(.stopping).tone == .progress,
              DNSPage.protectionStatus(.off).tone == .neutral,
              DNSPage.latencyStatus(enabled: false, value: 22).tone == .neutral,
              DNSPage.latencyStatus(enabled: true, value: nil).tone == .neutral,
              DNSPage.latencyStatus(enabled: true, value: -2).tone == .error,
              DNSPage.diagnosticStatus("NOERROR").tone == .success,
              DNSPage.diagnosticStatus("NXDOMAIN").tone == .warning,
              DNSPage.diagnosticStatus("SERVFAIL").tone == .error,
              LogLevel.info.tone == .primary, LogLevel.fatal.tone == .error,
              DNSPage.latencyStatus(enabled: true, value: 0) == .init("0 ms", .success)
        else { throw Failure("启停或 DNS 状态与实际结果不符") }

        let now = Date()
        var item = Subscription(name: "示例", host: "example.invalid", automatic: false)
        guard item.updateStatus(busy: false)?.tone == .neutral else { throw Failure("无记录时误报更新成功") }
        item.history = [.init(now, automatic: false, result: .downloaded(1))]
        let manual = item.updateStatus(busy: false)
        item.automatic = true
        guard manual == .init("更新成功", .success), item.updateStatus(busy: false) == manual
        else { throw Failure("自动更新开关影响了最近一次更新结果") }
        item.history = [.init(now, automatic: true, result: .unchanged)]
        guard item.updateStatus(busy: false) == .init("无变化", .neutral) else { throw Failure("未变化的更新结果错误") }
        item.history = [.init(now, automatic: true, result: .timeout)]
        guard item.updateStatus(busy: false)?.tone == .error else { throw Failure("首次更新失败的级别错误") }
        item.cacheID = UUID()
        guard item.updateStatus(busy: false)?.tone == .warning, item.updateStatus(busy: true)?.tone == .progress
        else { throw Failure("保留旧配置或重试时的提示错误") }
        let local = Subscription(localFile: URL(fileURLWithPath: "/tmp/example.yaml"))
        guard local.updateStatus(busy: false) == nil, local.updateStatus(busy: true)?.title == "导入中"
        else { throw Failure("本地文件误显示为远程更新") }

        var connection = Connection(session: now, started: now, process: .init(), host: nil, ip: nil, port: 80,
            transport: "TCP", inbound: "", capture: "", domainSource: nil, origin: .unknown, rule: "",
            exit: .reject, revision: UUID(), profile: "")
        guard connection.statusBadge.tone == .success, connection.exit.result.routeTone == .error
        else { throw Failure("连接状态和路由结果混用") }
        connection.ended = now
        guard connection.statusBadge.tone == .neutral else { throw Failure("结束的连接仍显示活跃") }
        connection.failure = "测试失败"
        guard connection.statusBadge.tone == .error else { throw Failure("失败原因被结束状态覆盖") }
    }

    static func cardLayouts() throws {
        let theme = WaylineTheme.standard
        let proposal = CGSize(width: 284, height: 186)
        func measure(_ view: some View) -> CGSize {
            NSHostingController(rootView: view.waylineTheme(theme)).sizeThatFits(in: proposal)
        }
        let row = Color.clear.frame(height: 36)
        let natural = measure(WaylineCard { row })
        let selected = measure(WaylineCard(selected: true, focused: true) { row })
        let fill = measure(WaylineCard(height: .fill) { row })
        let list = measure(row.waylineListContainer())
        guard natural.height == 36 + 2 * theme.metrics.cardVertical, natural == selected,
              fill == proposal, list.height == 36 else { throw Failure("卡片尺寸、焦点或列表内边距错误") }
        let header = measure(WaylineCardHeader(String(repeating: "很长的配置名称", count: 12)) {
            Button("更新") {}.buttonStyle(.waylineGhost)
        })
        guard header.width <= proposal.width, header.height <= 36 else { throw Failure("窄卡片标题挤出操作区") }
        for dark in [true, false] {
            let colors = dark ? theme.dark : theme.light
            for contrast in [true, false] {
                for reduced in [true, false] {
                    let style = WaylineTheme.Materials(style: .frost, colors: colors, dark: dark,
                        contrast: contrast, reduceTransparency: reduced, reduceMotion: false)
                    guard style.usesBackdrop == (!contrast && !reduced),
                          style.usesBackdrop || style.card == colors.card else { throw Failure("卡片材质回退错误") }
                    if style.usesBackdrop {
                        guard (0.55...0.60).contains(style.dialog.resolve(in: EnvironmentValues()).opacity) else {
                            throw Failure("弹窗遮罩超出半透明范围")
                        }
                    } else if style.dialog != colors.page || style.dialogField != colors.field || style.dialogGroup != colors.card {
                        throw Failure("弹窗及表单未回退到实色")
                    }
                }
            }
        }
    }

    // Count body evaluations, not just appearances. A variable number of root views
    // can force a lazy grid to evaluate every skipped cell on a jump to the end.
    @MainActor private final class CardTrace {
        var evaluated = Set<Int>()
        var reachedEnd = false
    }

    private struct GridSample: View {
        let id: Int
        let trace: CardTrace

        var body: some View {
            let _ = trace.evaluated.insert(id)
            HStack {
                Text("节点 \(id)")
                Spacer()
                WaylineTag("SS", inline: true)
                WaylineStatusBadge(.init("可达", .success), style: .inline, marker: .dot, size: .compact)
            }.frame(maxWidth: .infinity).frame(height: 66)
                .waylineCardSurface(.compact, selected: id == 2)
                .onAppear { if id == 9999 { trace.reachedEnd = true } }
        }
    }

    static func cardGrid() async throws {
        let trace = CardTrace()
        let grid = ScrollViewReader { proxy in
            WaylineScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 218), spacing: 8)], spacing: 8) {
                    ForEach(0..<10000, id: \.self) { GridSample(id: $0, trace: trace) }
                }
            }.task {
                try? await Task.sleep(for: .milliseconds(200))
                proxy.scrollTo(9999, anchor: .bottom)
            }
        }
        let frame = NSRect(x: 0, y: 0, width: 750, height: 620)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: grid.frame(width: frame.width, height: frame.height))
        host.sizingOptions = []
        host.frame = frame
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await waitFor("未能滚动至末尾卡片") { trace.reachedEnd }
        guard trace.evaluated.count < 1000 else { throw Failure("跳转末尾时计算了过多的屏外卡片") }
    }

    static func cardPreviews() async throws {
        guard let folder = ProcessInfo.processInfo.environment["WAYLINE_CARD_PREVIEW"] else { return }
        try await cardGrid()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 770),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for page in [Destination.subscriptions, .dns, .proxies, .settings, .rules, .connections, .logs] {
            let host = NSHostingView(rootView: MainWindow(environment: .preview, initialPage: page))
            window.contentView = host
            window.orderBack(nil)
            for (appearance, width) in [(NSAppearance.Name.aqua, 1180.0), (.darkAqua, 900.0)] {
                window.appearance = NSAppearance(named: appearance)
                window.setContentSize(.init(width: width, height: 770))
                try await Task.sleep(for: .milliseconds(650))
                host.layoutSubtreeIfNeeded()
                guard host.bounds.width <= width + 1,
                      let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                    throw Failure(page.rawValue + "窗口超宽或无法绘制")
                }
                host.cacheDisplay(in: host.bounds, to: image)
                try image.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("\(page.rawValue)-\(Int(width)).png"))
            }
        }
    }

    @MainActor private final class ExitSamples {
        var time = Date(timeIntervalSince1970: 1_700_000_000)
        var addresses = 0, reports = 0
        var offline = false, otherIP = false, pause = false
        var pending: CheckedContinuation<Void, Never>?

        func reply(_ query: ExitQuery, path: ExitLookupPath) async throws -> ExitReply {
            switch query {
            case .address:
                addresses += 1
                let other = otherIP
                if pause {
                    pause = false
                    await withCheckedContinuation { pending = $0 }
                }
                if offline { throw URLError(.timedOut) }
                if other { return ExitReply(Data(#"{"ip":"192.0.2.1","country_code":"DE"}"#.utf8)) }
            case let .quality(_, ip):
                reports += 1
                if ip == "192.0.2.1" { throw URLError(.timedOut) }
            }
            return try await AppEnvironment.sampleExit(query, path)
        }
    }

    static func exitCache() async throws {
        let sample = ExitSamples()
        let probe = ExitInspection(now: { sample.time })
        probe.fetch = { try await sample.reply($0, path: $1) }
        let key = ExitInspection.Key(path: .system, enabled: true, refresh: 0)
        await probe.load(key)
        let first = sample.time
        sample.time.addTimeInterval(299)
        await probe.load(key)
        guard sample.addresses == 1, sample.reports == 3, probe.detected == first,
              probe.address?.country == "JP", probe.quality?.score == 93 else {
            throw Failure("五分钟内返回概览未完整复用出口结果")
        }
        sample.time.addTimeInterval(1)
        sample.pause = true
        let refresh = Task { await probe.load(key) }
        try await waitFor("到期未查询 IP") { sample.pending != nil }
        guard probe.loading, probe.address != nil, probe.detected == first, probe.checked == first else {
            throw Failure("后台检测时清空了旧结果")
        }
        let duplicate = Task { await probe.load(key) }
        await Task.yield()
        sample.pending?.resume()
        sample.pending = nil
        await refresh.value
        await duplicate.value
        guard !probe.loading, probe.detected == sample.time, probe.checked == first,
              sample.addresses == 2, sample.reports == 3 else { throw Failure("重复检测出口或信誉") }
        let success = sample.time
        sample.offline = true
        sample.time.addTimeInterval(300)
        await probe.load(key)
        sample.time.addTimeInterval(59)
        await probe.load(key)
        guard probe.failed, probe.detected == success, probe.quality?.score == 93,
              sample.addresses == 3 else { throw Failure("查询失败未保留出口或重试过早") }
        sample.offline = false
        sample.time.addTimeInterval(1)
        await probe.load(key)
        guard !probe.failed, sample.addresses == 4 else { throw Failure("未在一分钟后恢复查询") }

        sample.time.addTimeInterval(300)
        sample.pause = true
        let old = Task { await probe.load(key) }
        try await waitFor("切换网络前未开始检测") { sample.pending != nil }
        probe.invalidatePath()
        guard probe.address == nil, probe.quality == nil else { throw Failure("新网络显示了旧出口") }
        var next = key
        next.network = probe.network
        sample.otherIP = true
        await probe.load(next)
        sample.pending?.resume()
        sample.pending = nil
        await old.value
        guard probe.address?.country == "DE", probe.quality?.score == nil,
              probe.quality?.reports.count == 4, sample.reports == 7 else {
            throw Failure("过期请求覆盖出口或不同 IP 共用了评分")
        }
        sample.time.addTimeInterval(299)
        await probe.load(next)
        guard sample.reports == 7 else { throw Failure("未评级结果未缓存") }
        sample.time.addTimeInterval(1)
        await probe.load(next)
        guard sample.reports == 11 else { throw Failure("未评级结果未在五分钟后重试") }
        sample.otherIP = false
        let running = ExitInspection.Key(path: .kernel(UUID()), enabled: true, refresh: 0, network: probe.network)
        await probe.load(running)
        guard probe.address?.country == "JP", probe.checked == first, sample.reports == 11 else {
            throw Failure("配置变化后未检查地址或未复用同 IP 信誉")
        }
        sample.time = first.addingTimeInterval(72 * 3600)
        await probe.load(running)
        guard sample.reports == 14, probe.checked == sample.time else { throw Failure("信誉未按 72 小时刷新") }
        probe.disable()
        await probe.load(running)
        guard sample.reports == 17 else { throw Failure("关闭检测后仍复用了信誉缓存") }

        sample.time.addTimeInterval(299.875)
        let visible = Task { await probe.monitor(running) }
        try await Task.sleep(for: .milliseconds(20))
        sample.time.addTimeInterval(0.125)
        try await waitFor("停留概览时未自动刷新") { !probe.loading && probe.detected == sample.time }
        visible.cancel()
        await visible.value
    }

    static func serviceRetryChecks() async throws {
        var environment = AppEnvironment.preview
        environment.makePowerSession = { PowerSession(started: .now) {} }
        let session = AppSession(environment: environment)
        let model = session.overview
        var failed = ServiceTarget("A", "https://a.example.org")
        failed.expected = 204
        let passed = ServiceTarget("B", "https://b.example.org")
        let untested = ServiceTarget("C", "https://c.example.org")
        guard model.canCheck, model.saveTargets([failed, passed, untested]) else { throw Failure("模拟检测未就绪") }
        let checks = model.checks
        checks.run(model, targets: [failed, passed])
        try await waitFor("模拟检测超时") { checks.pending.isEmpty }
        guard checks.lastFailures(in: model.targets) == [failed] else { throw Failure("重测混入正常或未测服务") }
        checks.invalidate()
        checks.run(model, targets: checks.lastFailures(in: model.targets))
        guard checks.pending == [failed.id] else { throw Failure("切换出口后未保留上次异常服务") }
        try await waitFor("重测超时") { checks.pending.isEmpty }
        guard checks.stale == [passed.id], checks.results[untested.id] == nil else { throw Failure("重测影响其他服务") }
    }

    static func overviewChecks() async throws {
        let now = Date()
        func flow(_ result: Connection.Result, personal: Bool, age: Double = 0, core: Bool = false) -> Connection {
            Connection(session: now, started: now.addingTimeInterval(-age), process: .init(app: "Demo", name: "Demo", isCore: core),
                       host: "example.org", ip: nil, port: 443, transport: "TCP", inbound: "HTTPS", capture: "",
                       domainSource: nil, origin: personal ? .personal : .configuration, rule: "Match",
                       exit: .init(result, result.rawValue), revision: UUID(), profile: "fixture")
        }
        let counts = DistributionSummary.Counts([
            flow(.proxy, personal: true), flow(.direct, personal: true), flow(.proxy, personal: true, core: true)
        ], recent: [
            flow(.reject, personal: true), flow(.direct, personal: false, core: true),
            flow(.unknown, personal: false, age: 300), flow(.direct, personal: false, age: 301)
        ], since: now.addingTimeInterval(-300))
        guard counts.rows == 4, counts.personal == 3, counts.hitRate == 75,
              Connection.Result.allCases.allSatisfy({ counts.results[$0] == 1 }) else {
            throw Failure("分流规则命中与实际出口应独立统计，并限定在五分钟内")
        }

        var samples = MockEngine.subscriptions()
        samples.append(Subscription(name: "示例订阅 D", host: "d.example.org", artwork: .link))
        var environment = AppEnvironment.preview
        environment.repository = try SubscriptionFiles.libraryPreview(samples)
        let session = AppSession(environment: environment)
        let model = session.overview
        let panel = OverviewProfile(model: model, store: session.subscriptions, openGuide: {}, open: {})
        try await waitFor("概览未载入四个可用来源") { model.choices.count == 5 && model.current != nil }
        for index in [2, 1, 3] {
            model.profile = samples[index].id.uuidString
            try await waitFor("当前配置未更新") {
                model.current?.id == samples[index].id && model.isCurrent(model.generation, store: session.subscriptions)
            }
        }
        guard panel.visible.map(\.id) == [samples[3].id, samples[1].id, samples[2].id] else {
            throw Failure("概览未显示当前和最近使用的配置")
        }
        try await WaylineMenu(session: session).checkSubscriptionActions()
        model.profile = ""
        guard model.profile.isEmpty && model.mode == .direct else { throw Failure("清除配置后应直连") }
        guard let folder = ProcessInfo.processInfo.environment["WAYLINE_OVERVIEW_PREVIEW"] else { return }
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for count in 0...5 {
            environment.repository = try count == 5 ? SubscriptionFiles.providerPreview() : SubscriptionFiles.libraryPreview(Array(samples.prefix(count)))
            let preview = AppSession(environment: environment)
            let overview = preview.overview
            if count > 0 {
                try await waitFor("示例配置未载入") { overview.configurations.count == preview.subscriptions.items.count }
            }
            if count == 4 { overview.profile = samples[3].id.uuidString }
            if count == 2 {
                overview.mode = .global
                let clients = ["192.0.2.120", "2001:db8:abcd:1234::21"].map { ip in
                    Connection(session: now, started: now, process: .init(), host: "example.org", ip: nil,
                               port: 443, transport: "TCP", inbound: "HTTPS", capture: "局域网共享", domainSource: nil,
                               origin: .configuration, rule: "Match", exit: .direct, revision: UUID(), profile: "fixture",
                               source: .init(.lan, ip: ip))
                }
                overview.connections.publish(clients + [flow(.direct, personal: false)])
            }
            let view = OverviewView(model: overview, activity: preview.panel.activity, openRules: {}, openPorts: {},
                                    subscriptions: preview.subscriptions, openGuide: {}, openProfile: {}, openConnections: { _ in })
            let host = NSHostingView(rootView: view.background { WaylineWindowBackground() }.waylineTheme(.standard))
            host.sizingOptions = []
            window.contentView = host
            window.orderBack(nil)
            for (appearance, width) in [(NSAppearance.Name.aqua, 987.0), (.darkAqua, 660.0)] {
                window.appearance = NSAppearance(named: appearance)
                window.setContentSize(.init(width: width, height: 718))
                try await Task.sleep(for: .milliseconds(250))
                window.selectNextKeyView(nil)
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("无法捕获概览") }
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("profiles-\(count)-\(Int(width)).png"))
            }
        }
    }

    static func exitCardStates() async throws {
        try await exitCache()
        for code in ["CN", "JP", "US", "GB", "HK", "SG", "DE", "KR"] {
            guard let image = ExitFlag.image(for: code), image.size.width == image.size.height,
                  image.size.width >= 88 else { throw Failure("缺少高清圆形旗帜 " + code) }
        }
        guard ExitFlag.image(for: "ZZ") == nil else { throw Failure("未知地区不应匹配旗帜") }
        let session = AppSession(environment: .preview)
        let model = session.overview
        let probe = model.exitIP
        let key = ExitInspection.Key(path: .system, enabled: true, refresh: 0)
        await probe.load(key)
        guard probe.quality?.score == 93, let date = probe.checked else { throw Failure("出口样例评分错误") }
        probe.fetch = { query, path in
            guard case .address = query else { throw CancellationError() }
            return try await AppEnvironment.sampleExit(query, path)
        }
        await probe.load(key)
        guard probe.checked == date else { throw Failure("地址未变时应复用信誉报告") }
        await probe.load(.init(path: .system, enabled: true, refresh: 1))
        guard probe.reportFailed, probe.checked == date, probe.quality?.score == 93,
              probe.address != nil else { throw Failure("信誉刷新失败时未保留同一 IP 的上次评分") }
        await probe.load(.init(path: .system, enabled: false, refresh: 1))
        guard probe.quality == nil, probe.address == nil else { throw Failure("关闭后仍有出口数据") }
        probe.fetch = AppEnvironment.sampleExit
        await probe.load(key)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for (appearance, width) in [(NSAppearance.Name.aqua, 423.0), (.darkAqua, 396.0), (.aqua, 365.0), (.darkAqua, 284.0)] {
            window.appearance = NSAppearance(named: appearance)
            let card = WaylineCard(height: .fill) { StatusView(model: model, compact: width < 365) }
                .frame(width: width, height: 186).waylineTheme(.standard)
            window.contentView = NSHostingView(rootView: card)
            window.setContentSize(.init(width: width, height: 186))
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView = NSHostingView(rootView: ExitDetails(inspection: probe, hidden: width < 365))
            window.setContentSize(.init(width: 594, height: 500))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let view = OverviewView(model: model, activity: session.panel.activity, openRules: {}, openPorts: {},
                                subscriptions: session.subscriptions, openGuide: {}, openProfile: {}, openConnections: { _ in })
        let host = NSHostingView(rootView: view.background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = host
        window.orderBack(nil)
        for (appearance, width) in [(NSAppearance.Name.aqua, 987.0), (.darkAqua, 660.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 718))
            try await Task.sleep(for: .milliseconds(950))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1 else { throw Failure("概览超出窗口") }
            if let folder = ProcessInfo.processInfo.environment["WAYLINE_OVERVIEW_PREVIEW"],
               let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("overview-\(Int(width)).png"))
            }
        }
    }

    @MainActor private final class ConnectionGroups: ObservableObject {
        let layout = ConnectionTableLayout()
        @Published var selection = Set<String>()
        @Published var expanded = Set<String>()
    }

    private struct GroupedTable: View {
        let rows: [ConnectionRow]
        let detailed: Bool
        @ObservedObject var groups: ConnectionGroups

        var body: some View {
            ConnectionTable(rows: rows, grouped: true, detailed: detailed,
                history: false, layout: groups.layout, split: false, selection: $groups.selection,
                order: .constant([]), expanded: $groups.expanded)
        }
    }

    static func connectionWindowChecks() async throws {
        var environment = AppEnvironment.preview
        environment.runtime = RuntimeSession(bridge: MockBridge())
        let session = AppSession(environment: environment)
        let store = session.overview.connections
        let now = Date()
        let rows = (0..<60).map { index in
            Connection(session: now, started: now, process: .init(name: "App \(index)"),
                       host: "example.org", ip: nil, port: 443, transport: "TCP", inbound: "HTTP",
                       capture: "", domainSource: nil, origin: .configuration, rule: "MATCH",
                       exit: .direct, revision: UUID(), profile: "")
        }
        store.publish(rows)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 580),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: MainWindow(session: session, initialPage: .connections))
        window.contentView = host
        window.orderBack(nil)
        func table(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, table.tableColumns.count > 1 { return table }
            for child in view.subviews {
                if let found = table(child) { return found }
            }
            return nil
        }
        try await waitFor("连接表格未显示") { table(host)?.numberOfRows == rows.count }
        guard let original = table(host) else { throw Failure("未找到连接表格") }
        host.layoutSubtreeIfNeeded()
        original.scrollRowToVisible(35)
        original.selectRowIndexes([35], byExtendingSelection: false)
        try await waitFor("未选中连接") { original.selectedRow == 35 && original.visibleRect.minY > 0 }
        let offset = original.visibleRect.minY
        window.close()
        try await waitFor("关窗后仍保留连接表格") { session.panel.activity.closed && table(host) == nil }
        store.publish(Array(rows.dropLast()))
        guard store.recent.first?.id == rows.last?.id else { throw Failure("关窗后连接没有归档") }
        session.panel.present { window.makeKeyAndOrderFront(nil) }
        try await waitFor("重开后未恢复连接、选择和滚动位置") {
            host.layoutSubtreeIfNeeded()
            guard let reopened = table(host) else { return false }
            return reopened.numberOfRows == rows.count - 1 && reopened.selectedRow == 35 &&
                abs(reopened.visibleRect.minY - offset) < 1
        }
    }

    static func connectionGroupChecks() async throws {
        let now = Date()
        func row(_ app: String, down: Int) -> ConnectionRow {
            var flow = Connection(session: now, started: now, process: .init(app: app, name: app),
                host: "example.org", ip: nil, port: 443, transport: "TCP", inbound: "HTTPS",
                capture: "", domainSource: nil, origin: .configuration, rule: "DomainKeyword",
                exit: .direct, revision: UUID(), profile: "fixture")
            flow.down = down
            return ConnectionRow(flow, date: now)
        }
        let rows = [row("A", down: 1), row("B", down: 2)]
        let updated = [row("B", down: 4)] + rows
        let before = ConnectionRow.groups(rows, preservingOrder: false)
        let after = ConnectionRow.groups(updated, preservingOrder: false)
        guard before.map(\.id) == after.map(\.id), after.last?.down == 6,
              after.last?.children?.map(\.id) == [updated[0].id, rows[1].id],
              ConnectionRow.groups(updated, preservingOrder: true).first?.source == "B"
        else { throw Failure("新连接改变了默认分组顺序、汇总或手动排序") }

        func lan(_ ip: String, _ port: Int, down: Int) -> ConnectionRow {
            var flow = Connection(session: now, started: now, process: .init(), host: "example.org", ip: nil,
                port: 443, transport: "TCP", inbound: "HTTPS", capture: "局域网共享", domainSource: nil,
                origin: .configuration, rule: "DomainKeyword", exit: .direct, revision: UUID(), profile: "fixture",
                source: .init(.lan, ip: ip, port: port, inboundPort: 7890))
            flow.down = down
            return ConnectionRow(flow, date: now)
        }
        let clients = [lan("192.0.2.20", 50001, down: 3), lan("192.0.2.21", 50001, down: 2),
                       lan("192.0.2.20", 50002, down: 4)]
        let grouped = ConnectionRow.groups(clients + updated, preservingOrder: true)
        guard grouped.count == 4, grouped[0].source == "192.0.2.20", grouped[0].down == 7,
              grouped[1].source == "192.0.2.21", grouped[1].down == 2,
              grouped[0].children?.map(\.id) == [clients[0].id, clients[2].id]
        else { throw Failure("局域网连接应按客户端 IP 汇总，独立于来源端口和本机应用") }

        func outline(in view: NSView) -> NSOutlineView? {
            if let table = view as? NSOutlineView { return table }
            for child in view.subviews {
                if let table = outline(in: child) { return table }
            }
            return nil
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 270),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for detailed in [true, false] {
            let groups = ConnectionGroups()
            let host = NSHostingView(rootView: GroupedTable(rows: updated, detailed: detailed, groups: groups))
            window.contentView = host
            window.orderBack(nil)
            try await waitFor("未显示连接分组") { outline(in: host)?.numberOfRows == 2 }
            guard let table = outline(in: host) else { throw Failure("未找到连接表格") }
            // A later column resize can mask the initial offset. Reload at settled column widths.
            host.layoutSubtreeIfNeeded()
            table.reloadData()
            for expectedCount in [3, 2] {
                host.layoutSubtreeIfNeeded()
                guard let row = table.rowView(atRow: 0, makeIfNecessary: true),
                      let button = row.subviews.first(where: {
                          $0.identifier == NSOutlineView.disclosureButtonIdentifier
                      }) as? NSButton,
                      abs(button.frame.midY - row.bounds.midY) <= 0.5 else {
                    throw Failure("连接分组展开按钮未垂直居中")
                }
                button.performClick(nil)
                try await waitFor("连接分组未展开或收起") { table.numberOfRows == expectedCount }
                guard groups.expanded == (expectedCount == 3 ? [after[0].id] : []) else {
                    throw Failure("箭头与分组展开状态不一致")
                }
            }
            groups.layout.setAllGroupsExpanded(true)
            try await waitFor("全部展开漏掉连接") {
                table.numberOfRows == 5 && groups.expanded == Set(after.map(\.id))
            }
            host.layoutSubtreeIfNeeded()
            if detailed {
                let group = table.rect(ofRow: 0).height
                let child = table.rect(ofRow: 1).height
                guard group < child else { throw Failure("分组行未压缩：\(group) / \(child)") }
            }
            groups.selection = Set(rows.map(\.id))
            try await waitFor("无法跨分组多选明细") { table.numberOfSelectedRows == 2 }
            groups.expanded.remove(after[0].id)
            try await waitFor("收起分组应只取消该组隐藏的明细选择") {
                table.numberOfRows == 4 && groups.selection == [rows[1].id]
            }
            groups.layout.setAllGroupsExpanded(false)
            try await waitFor("全部收起后仍有隐藏的选中连接") {
                table.numberOfRows == 2 && groups.expanded.isEmpty && groups.selection.isEmpty
            }
        }
    }

    // A non-nil image can still be hidden. Check that AppKit allocates an image column.
    static func verifyVisibleIcon(_ item: NSMenuItem) throws {
        guard let row = item.copy() as? NSMenuItem, row.image != nil else { throw Failure("菜单缺少地区图标") }
        let menu = NSMenu()
        menu.addItem(row)
        let width = menu.size.width
        row.image = nil
        guard menu.size.width < width else { throw Failure("菜单未显示地区图标") }
    }

    static func connectionExitMenuChecks() throws {
        let name = "🇯🇵 东京 01"
        let exits: [Connection.Exit] = [.direct, .init(.proxy, name), .init(.proxy, name),
            .init(.proxy, "示例链路 A", region: .country("US")),
            .init(.proxy, "同名", region: .country("JP")), .init(.proxy, "同名", region: .country("US"))]
        let core = Connection(session: .now, started: .now, process: .init(isCore: true), host: nil, ip: nil, port: 443,
                              transport: "TCP", inbound: "Inner", capture: "", domainSource: nil, origin: .kernel,
                              rule: "", exit: .init(.proxy, "示例中转"), revision: UUID(), profile: "fixture")
        let rows = exits.map { outlet in
            Connection(session: .now, started: .now, process: .init(), host: nil, ip: nil, port: 443,
                       transport: "TCP", inbound: "HTTP", capture: "", domainSource: nil, origin: .configuration,
                       rule: "MATCH", exit: outlet, revision: UUID(), profile: "fixture")
        }
        final class Selection { var filter = ConnectionFilter() }
        let selection = Selection()
        selection.filter.exit = name
        let view = ConnectionFilterMenu(filter: Binding(get: { selection.filter }, set: { selection.filter = $0 }),
                                        history: .constant(false), source: rows + [core])
        let host = NSHostingView(rootView: view.frame(width: 32, height: 32))
        host.frame.size = .init(width: 32, height: 32)
        host.layoutSubtreeIfNeeded()
        func button(_ view: NSView) -> ConnectionFilterMenu.FilterButton? {
            if let match = view as? ConnectionFilterMenu.FilterButton { return match }
            for child in view.subviews { if let match = button(child) { return match } }
            return nil
        }
        guard let makeMenu = button(host)?.makeMenu else { throw Failure("未找到连接筛选菜单") }
        for hidden in [false, true] {
            selection.filter.hideInternal = hidden
            let filters = makeMenu()
            for (branch, item) in [("规则来源", "内核内部"), ("入站", "内核内部"),
                                   ("来源", core.sourceLabel), ("出口", core.exit.name)] {
                guard let options = filters.item(withTitle: branch)?.submenu,
                      (options.item(withTitle: item) == nil) == hidden else { throw Failure("内部连接筛选项异常：\(branch)") }
            }
        }
        guard let menu = makeMenu().item(withTitle: "出口")?.submenu,
              menu.numberOfItems == 5,
              let tokyo = menu.item(withTitle: "东京 01"), tokyo.state == .on, tokyo.image != nil,
              let chain = menu.item(withTitle: "示例链路 A"), chain.image != nil,
              menu.item(withTitle: "DIRECT")?.image == nil, menu.item(withTitle: "同名")?.image == nil
        else { throw Failure("连接出口筛选未正确合并名称或显示地区") }
        try verifyVisibleIcon(tokyo)
        try verifyVisibleIcon(chain)
        menu.performActionForItem(at: menu.index(of: chain))
        guard selection.filter.exit == "示例链路 A" else { throw Failure("出口切换未生效") }
        menu.performActionForItem(at: menu.index(of: tokyo))
        guard selection.filter.exit == name, rows.filter({ selection.filter.matches($0) }).count == 2
        else { throw Failure("出口筛选未保留带国旗的原始名称") }

        func selectFilter(_ title: String) throws {
            let menu = makeMenu()
            guard menu.item(withTitle: "只看新增连接") == nil, let item = menu.item(withTitle: title)
            else { throw Failure("连接筛选菜单状态错误") }
            menu.performActionForItem(at: menu.index(of: item))
        }
        selection.filter.query = "example"
        selection.filter.result = .proxy
        selection.filter.hideInternal = false
        selection.filter.toggleNewOnly()
        guard let since = selection.filter.startedSince, selection.filter.exit == name,
              makeMenu().item(withTitle: "出口")?.submenu?.numberOfItems == 1
        else { throw Failure("新增连接筛选未保留选项或仍列出旧出口") }
        try selectFilter("清除筛选")
        let independent = selection.filter
        guard !independent.hasMenuFilters, independent.query == "example", independent.result == .proxy,
              !independent.hideInternal, independent.startedSince == since, independent.exit == nil,
              makeMenu().item(withTitle: "清除筛选")?.isEnabled == false
        else { throw Failure("独立控件触发了菜单筛选或被清空") }
        selection.filter.target = "example.org"
        guard selection.filter.hasMenuFilters else { throw Failure("右键目标筛选未提供清除入口") }
        try selectFilter("仅看失败连接")
        guard selection.filter.failedOnly, selection.filter.hasMenuFilters,
              selection.filter.target == nil, selection.filter.withoutMenuFilters == independent else {
            throw Failure("查看失败连接影响了独立控件")
        }
        selection.filter.toggleNewOnly()
        guard selection.filter.startedSince == nil, selection.filter.failedOnly else {
            throw Failure("关闭新增连接筛选影响了失败筛选")
        }
        selection.filter.startedSince = since
        try selectFilter("清除筛选")
        guard selection.filter == independent else { throw Failure("未单独清除失败筛选") }
    }

    static func trafficChecks() throws {
        let start = Date.now.addingTimeInterval(-10)
        var environment = AppEnvironment.localTest
        environment.makePowerSession = { PowerSession(started: start) {} }
        let session = AppSession(environment: environment)
        let model = session.overview
        guard let local = model.local else { throw Failure("缺少流量样例环境") }
        let now = start.addingTimeInterval(10)
        local.setTestRate(8, 3, 1)
        guard model.currentTraffic(at: now) == (3, 1), model.traffic(10) == (0, 0),
              model.currentTraffic(at: now.addingTimeInterval(1)) == (0, 0) else {
            throw Failure("实时数字回看超出范围或原始采样被修改")
        }
        guard local.chartRate(at: 7, through: 10).kind == .missing,
              local.chartRate(at: 9, through: 10).kind == .estimated,
              local.chartRate(at: 9, through: 10).rate == (3, 1),
              local.chartRate(at: 10, through: 10).rate == (3, 1),
              local.chartRate(at: 10, through: 11).rate == (0, 0) else {
            throw Failure("曲线右端应只在两秒内沿用上次采样")
        }
        local.setTestRate(11, 9, 4)
        guard local.chartRate(at: 9, through: 11).kind == .estimated,
              local.chartRate(at: 9, through: 11).rate == (5, 2),
              local.chartRate(at: 10, through: 11).rate == (7, 3),
              local.chartRate(at: 10, through: 10).rate == (3, 1),
              model.traffic(10) == (0, 0) else { throw Failure("短缺口插值或时间边界错误") }
        local.setTestRate(15, 1, 2)
        guard (12...14).allSatisfy({ local.chartRate(at: $0, through: 15).kind == .missing }) else {
            throw Failure("长缺口不应补值")
        }
        local.setTestRate(9, 2, 0)
        guard local.chartRate(at: 10, through: 11).rate == (5.5, 2) else { throw Failure("迟到采样未更新插值") }
        guard model.currentTraffic(at: now) == (2, 0) else { throw Failure("未采用最近采样") }
        local.setTestRate(10, 0, 0)
        guard model.currentTraffic(at: now) == (0, 0), local.chartRate(at: 10, through: 11).kind == .measured,
              local.chartRate(at: 10, through: 11).rate == (0, 0) else {
            throw Failure("真实零速被旧采样覆盖")
        }
        local.setTestRate(10, 1, 2)
        model.trafficClearedAt = now
        guard model.currentTraffic(at: now) == (0, 0) else { throw Failure("清零后仍显示旧采样") }
    }

    static func ruleExamples() -> (PersonalRule, PersonalRule) {
        var first = PersonalRule()
        first.name = "Z"
        first.ports = "8443"
        first.exit = .direct
        var second = PersonalRule()
        second.name = "A"
        second.ports = "443"
        second.exit = .reject
        second.enabled = false
        return (first, second)
    }

    static func inheritedMissingExit() async throws {
        let (first, second) = ruleExamples()
        var group = PersonalRule()
        group.name = "示例规则组"
        group.enabled = false
        group.exit = .node(source: UUID(), name: "示例节点 01")
        group.members = [first, second]
        let library = try PersonalLibrary().replacingRules([group])
        let model = PersonalRuleModel()
        func save(_ rows: [PersonalRule], in original: PersonalLibrary) async throws -> PersonalLibrary {
            try await model.save(rows, in: original, files: nil, expected: nil, sources: nil, catalog: nil).0
        }
        var rows = library.editableRules
        try rows.moveRule(first.id, to: nil)
        let moved = try await save(rows, in: library)
        guard var detached = moved.rules.rule(id: first.id), !detached.enabled, detached.exit == group.exit,
              moved.rules.parent(of: first.id) == nil else { throw Failure("停用组移出后必须保留原组出口并保持停用") }
        rows = library.editableRules
        try rows.dissolveGroup(group.id)
        let dissolved = try await save(rows, in: library)
        guard [first.id, second.id].allSatisfy({ id in
            let rule = dissolved.rules.rule(id: id)
            return rule?.enabled == false && rule?.exit == group.exit
        }) else { throw Failure("失效组解散不应丢失成员、出口或停用状态") }
        detached.enabled = true
        rows = moved.editableRules
        try rows.storeRule(detached)
        do {
            _ = try await save(rows, in: moved)
            throw Failure("重新启用失效出口必须核对固定节点来源")
        } catch SourceIssue.stale {}
        detached.enabled = false
        detached.exit = .node(source: UUID(), name: "示例节点 01")
        try rows.storeRule(detached)
        do {
            _ = try await save(rows, in: moved)
            throw Failure("新指定的同名节点仍需核对来源身份")
        } catch SourceIssue.stale {}
        for member in group.members {
            var draft = member
            draft.enabled.toggle()
            var sheet = RuleSheet(rule: member, revision: library.ruleSet.revision, parent: group)
            sheet.changeExit(.direct, for: &draft)
            guard draft.hasCustomExit, draft.enabled != member.enabled else { throw Failure("自定义出口改变了成员开关") }
            sheet.changeExit(.reject, for: &draft)
            sheet.changeExit(nil, for: &draft)
            var restored = library.editableRules
            try sheet.store(draft, in: &restored)
            guard restored.parent(of: member.id)?.id == group.id, !draft.hasCustomExit, draft.exit == group.exit,
                  restored.rule(id: member.id)?.enabled == !member.enabled else {
                throw Failure("恢复跟随覆盖了成员草稿的开关")
            }
        }
        group.enabled = true
        var destination = PersonalRule()
        destination.name = "示例规则组 B"
        destination.exit = .direct
        destination.members = []
        let broken = try PersonalLibrary().replacingRules([group, destination])
        rows = broken.editableRules
        try rows.moveRule(first.id, to: destination.id)
        let repaired = try await save(rows, in: broken)
        guard repaired.rules.rule(id: group.id)?.exit == group.exit,
              repaired.rules.rule(id: first.id)?.exit == .direct else {
            throw Failure("移走最后一个启用成员时应保留原组引用并采用新组出口")
        }
        var remaining = second
        remaining.enabled = true
        try rows.storeRule(remaining, in: group.id)
        do {
            _ = try await save(rows, in: repaired)
            throw Failure("重新启用原组成员必须校验失效出口")
        } catch SourceIssue.stale {}
        rows = broken.editableRules
        try rows.removeRule(second.id)
        try rows.moveRule(first.id, to: nil)
        try rows.storeRule(first)
        let empty = try await save(rows, in: broken)
        guard empty.rules.rule(id: group.id)?.memberCount == 0,
              empty.rules.rule(id: group.id)?.exit == group.exit else { throw Failure("空组丢失原出口") }
        print("PASS disabled group: detach, dissolve, re-enable and source identity")
    }

    static func partialGroupReference() async throws {
        var environment = AppEnvironment.preview
        var broken = PersonalLibrary.Entry(yaml: "{name: 示例策略组 A, type: url-test, proxies: [示例代理], include-all-proxies: true}")
        broken.memberSources = [UUID()]
        let valid = PersonalLibrary.Entry(yaml: "{name: 示例策略组 B, type: url-test, proxies: [示例代理]}")
        environment.previewLibrary = { [broken] in
            var value = PersonalLibrary()
            value.servers = [.init(yaml: "{name: 示例代理, type: socks5, server: proxy.example.org, port: 1080}")]
            value.groups = [broken, valid]
            return value
        }
        let session = AppSession(environment: environment)
        let model = session.overview
        try await waitFor("策略组来源检查未完成") {
            !model.personal.busy && !model.personal.resolvingReferences
        }
        let missing = model.outlet(.personal(broken.id))
        let available = model.outlet(.personal(valid.id))
        guard model.personal.groups.count == 2, model.personal.groups.allSatisfy({ !$0.members.isEmpty }),
              missing.invalid, !missing.checking, !available.invalid, !available.checking else {
            throw Failure("仍有成员时只标记确有失效来源的策略组")
        }
        print("PASS group exit distinguishes a lost source from a healthy policy")
    }

    static func verificationSources() async throws {
        var environment = AppEnvironment.subscriptionPreview(2)
        environment.repository = try SubscriptionFiles.libraryPreview(environment.subscriptions)
        let owner = environment.subscriptions[0].id
        var rule = ruleExamples().0
        rule.exit = .node(source: owner, name: "示例节点 1")
        environment.previewLibrary = { [rule] in try PersonalLibrary().replacingRules([rule]) }
        let session = AppSession(environment: environment)
        let model = session.overview
        try await waitFor("未加载同名节点示例") {
            model.configurations.count == 2 && !model.personal.busy && !model.personal.value.rules.isEmpty
        }
        guard let a = model.configurations.first(where: { $0.id == owner }),
              let b = model.configurations.first(where: { $0.id != owner }),
              let first = a.node(named: "示例节点 1"), let second = b.node(named: first.name) else {
            throw Failure("缺少两个独立来源的同名节点")
        }
        model.profile = b.key
        let group = model.outlet(.configurationGroup(source: a.id, name: "示例策略组"))
        guard model.current?.id == b.id, group.invalid, group.detail == a.label else {
            throw Failure("失效策略组应保留绑定的来源")
        }
        model.togglePower()
        try await waitFor("示例节点未就绪") {
            model.running && !model.outlet(rule.exit).checking && model.effective?.ruleRevision == model.personal.value.ruleSet.revision
        }
        let check = VerificationCheck(model, request: .init(id: rule.id), missing: [])
        guard let run = VerificationRun(check, model: model, scope: .init()),
              check.target == first.id, check.target != second.id else { throw Failure("无法验证跨配置节点") }
        var row = Connection(session: run.evidence.session, started: .now, process: .init(), host: nil, ip: "192.0.2.12",
                             port: 8443, transport: "TCP", inbound: "HTTP", capture: "", domainSource: nil,
                             origin: .personal, rule: "", exit: .init(.proxy, first.name),
                             revision: run.evidence.revision, profile: b.key)
        guard run.nodeSource(for: row) == nil else { throw Failure("不能以名称推断来源") }
        row.outletIDs = [first.id]
        guard run.nodeSource(for: row) == a.label else { throw Failure("跨配置节点归属错误") }
        row.outletIDs = [second.id]
        guard run.nodeSource(for: row) == b.label else { throw Failure("同名节点归属错误") }
    }

    static func verificationEvidence() async throws {
        var environment = AppEnvironment.preview
        let first = ruleExamples().0
        var target = PersonalRule()
        target.name = "示例规则"
        target.addresses = ["login.example.org"]
        target.ports = first.ports
        target.exit = .direct
        var last = PersonalRule()
        last.name = "示例规则 B"
        last.transport = .tcp
        last.exit = .direct
        let rules = [first, target, last]
        environment.previewLibrary = { try PersonalLibrary().replacingRules(rules) }
        let session = AppSession(environment: environment)
        let model = session.overview
        model.togglePower()
        try await waitFor("验证样例未就绪") { model.running && model.personal.value.rules.rule(id: target.id) != nil }
        let request = VerificationRequest(id: target.id)
        let check = VerificationCheck(model, request: request, missing: [])
        guard check.issue == nil, model.ruleApplyStatus == .saved, model.personal.lastRuleSave == nil else {
            throw Failure("模拟预览或初次载入无法证明已应用")
        }
        func run() throws -> VerificationRun {
            guard let run = VerificationRun(check, model: model, scope: .init()) else { throw Failure("示例规则无法开始验证") }
            return run
        }
        func sample(_ run: VerificationRun, _ hit: PersonalRule?) -> Connection {
            Connection(session: run.evidence.session, started: .now, process: .init(name: "worker"),
                       host: "login.example.org", ip: "192.0.2.12", port: 8443, transport: "TCP",
                       inbound: "HTTP", capture: "", domainSource: nil, origin: hit == nil ? .unknown : .personal,
                       rule: hit?.name ?? "", ruleID: hit?.id, exit: .direct,
                       revision: run.evidence.revision, profile: "")
        }
        let mismatch = try run()
        let early = sample(mismatch, first)
        var ambiguous = sample(mismatch, nil)
        ambiguous.candidates = [first.name, target.name]
        ambiguous.candidateRuleIDs = [first.id, target.id]
        mismatch.receive([early, early, sample(mismatch, last), ambiguous], model: model, revision: mismatch.evidence.revision)
        mismatch.finish(model)
        let records = mismatch.evidence.records
        guard records.count == 3, mismatch.evidence.result == .mismatch,
              let pair = mismatch.comparison(for: records[0]), pair.earlier.id == first.id,
              pair.current.id == target.id, pair.observed == 1,
              mismatch.comparison(for: records[1]) == nil, mismatch.comparison(for: records[2]) == nil else {
            throw Failure("只有唯一确认在目标之前的实际命中才能提供调序，示例不能代表其他连接")
        }
        let pending = try run()
        pending.receive([sample(pending, target)], model: model, revision: pending.evidence.revision)
        pending.finish(model)
        guard pending.uniformlyUnknownExit, pending.evidence.result == .unknown else {
            throw Failure("出口同名但缺少资源身份时不能确认出口")
        }
        let partial = try run()
        var good = sample(partial, target)
        good.outletIDs = [partial.evidence.target]
        partial.receive([sample(partial, target), good], model: model, revision: partial.evidence.revision)
        partial.finish(model)
        guard !partial.uniformlyUnknownExit, partial.evidence.result == .partial else {
            throw Failure("混合证据不能概括成所有连接出口未知")
        }
        let scope = VerificationScope(early)
        let retry = VerificationRequest(id: target.id, seed: early, scope: scope)
        guard retry.initialScope(for: target) == scope else { throw Failure("重新验证丢失连接筛选范围") }
        target.ports = "443"
        guard retry.initialScope(for: target) == nil else { throw Failure("重新验证沿用了过期范围") }
        model.personal.pauseRules()
        guard model.ruleApplyStatus == .paused else { throw Failure("分流暂停后误报应用成功") }
    }

    @MainActor @Observable final class AddressDraft {
        var addresses = RuleAddressInput()
    }

    static func ruleAddressFocus() async throws {
        @Bindable var form = AddressDraft()
        let host = NSHostingView(rootView: VStack {
            TextField("名称", text: .constant("示例规则"))
            RuleAddressField(input: $form.addresses, excluded: false, expand: {})
        }.waylineTheme(.standard))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 300),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        if !(window.firstResponder is NSTextView) { window.selectNextKeyView(nil) }
        try await waitFor("未聚焦名称") { (window.firstResponder as? NSTextView)?.string == "示例规则" }
        // Start editing without first clicking into the field, as with an accessibility action.
        form.addresses.edit(0)
        try await waitFor("原地编辑未聚焦空地址行") {
            (window.firstResponder as? NSTextView)?.string == ""
        }
        (window.firstResponder as? NSTextView)?.insertText("login.example.org", replacementRange: NSRange(location: 0, length: 0))
        form.addresses.showBatch()
        try await waitFor("批量编辑未聚焦多行输入") {
            guard let field = window.firstResponder as? NSTextView else { return false }
            return !field.isFieldEditor && field.string == "login.example.org"
        }
        print("PASS routing address focus")
    }

    static func verificationShortcuts() async throws {
        var environment = AppEnvironment.preview
        var follow = ruleExamples().0
        follow.exit = .unassigned
        follow.processes = ["worker"]
        let rule = follow
        var target = PersonalRule()
        target.name = "示例规则"
        target.exit = .direct
        target.enabled = false
        target.addresses = ["login.example.org", "192.0.2.0/24"]
        let disabled = target
        environment.previewLibrary = { try PersonalLibrary().replacingRules([rule, disabled]) }
        let session = AppSession(environment: environment)
        let model = session.overview
        guard model.settings.update({ $0.kernel.processMode = .off }) else {
            throw Failure("未关闭模拟进程查找")
        }
        model.togglePower()
        try await waitFor("分流验证示例未就绪") { model.running && !model.personal.value.rules.isEmpty }
        let request = VerificationRequest(id: rule.id)
        guard VerificationCheck(model, request: request, missing: []).action == nil else {
            throw Failure("示例规则无法开始验证")
        }
        let dialog = VerificationDialog(model: model, request: request, missing: []) { _, _ in }
        let host = NSHostingView(rootView: dialog.waylineTheme(.standard))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 625),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)
        func press(_ code: UInt16, _ character: String) async throws {
            try await Task.sleep(for: .milliseconds(300))
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code),
                window.contentView?.performKeyEquivalent(with: event) == true else { throw Failure("分流验证快捷键未响应 \(code)") }
        }
        try await press(36, "\r")
        try await press(53, "\u{1b}") // 观察中没有单独的取消按钮，Esc 仍应结束观察。
        let now = Date()
        let seed = Connection(session: now, started: now, process: .init(name: "worker"), host: "login.example.org",
                              ip: "192.0.2.12", port: 443, transport: "TCP", inbound: "HTTP", capture: "", domainSource: nil,
                              origin: .unknown, rule: "", exit: .direct, revision: UUID(), profile: "")
        let join = ConnectionRuleRequest(.join, item: seed, library: model.personal.value)
        let verify = join.verification(for: disabled, preferring: ["192.0.2.0/24"])
        var retry: VerificationRequest?
        let blocked = VerificationDialog(model: model, request: verify, missing: []) { action, resume in
            if case .locate(disabled.id) = action { retry = resume }
        }
        window.contentView = NSHostingView(rootView: blocked.waylineTheme(.standard))
        try await press(36, "\r")
        target.enabled = true
        var expected = VerificationScope(seed)
        expected.host = "192.0.2.12"
        guard retry?.initialScope(for: target) == expected, retry?.seed?.id == seed.id else {
            throw Failure("启用后复验应保留网段中的原 IP、应用、端口和协议")
        }
        target.transport = .udp
        guard retry?.initialScope(for: target) == nil else { throw Failure("不能继续使用已失效的协议范围") }
    }

    static func ruleSearchChecks() throws {
        var rule = PersonalRule()
        rule.name = "示例规则 A"
        rule.exit = .direct
        rule.processes = ["editor", "example-helper"]
        rule.addresses = ["192.0.2.12", "example.org", "203.0.113.10", "*.example.org"]
        rule.ports = "443"
        let outlet = RuleOutlet(title: "示例出口", symbol: "network")
        func search(_ query: String) -> RuleSearch? { RuleSearch(rule: rule, query: query, outlet: outlet) }

        guard let hits = search("EXAMPLE"), hits.addresses == [1, 3], hits.applications == [1],
              hits.subtitle?.contains("3") == true, search("*.")?.addresses == [3],
              search("missing") == nil else { throw Failure("应用与目标地址的搜索结果不准确") }
        var custom = rule
        custom.hasCustomExit = true
        let services = try PersonalFiles.bundledServices()
        let inherited = hits.listSubtitle(rule, library: services, member: true, outlet: outlet)
        guard !inherited.contains(outlet.title),
              hits.listSubtitle(custom, library: services, member: true, outlet: outlet) == inherited + " → " + outlet.title
        else { throw Failure("成员出口应仅在自定义时显示") }
        let text = hits.highlighted("example.EXAMPLE.org")
        guard String(text.characters) == "example.EXAMPLE.org",
              text.runs.filter({ $0.backgroundColor != nil }).count == 2 else { throw Failure("高亮未保留原文或漏掉重复匹配") }
        let address = RuleCondition.address(hits.addresses[1])
        let app = RuleCondition.application(hits.applications[0])
        guard try address.draft(in: rule).addresses == ["*.example.org"],
              try address.replacing(in: rule, with: nil).addresses == Array(rule.addresses.dropLast()),
              try app.draft(in: rule).processes == ["example-helper"],
              try app.replacing(in: rule, with: nil).processes == ["editor"] else { throw Failure("筛选后操作了错误的条件") }
        for query in ["", "规则", "出口", "443"] {
            guard let result = search(query), result.subtitle == nil, result.applications.isEmpty, result.addresses.isEmpty
            else { throw Failure("只命中规则信息时不应收起条件") }
        }
        rule = .blocklist(named: "示例名单")
        guard search("名单") != nil, search("example") == nil else { throw Failure("空名单搜索异常") }
        rule.addresses = ["192.0.2.12", "login.example.org"]
        guard search("login")?.addresses == [1] else { throw Failure("拦截地址搜索异常") }
        let catalog = try PersonalFiles.bundledServices()
        var linked = PersonalRule()
        linked.name = "示例规则"
        linked.exit = .direct
        linked.serviceIDs = ["google-ai", "openai", "telegram"]
        linked.excludedAddresses = ["login.openai.com"]
        func serviceSearch(_ query: String) -> RuleSearch? {
            RuleSearch(rule: catalog.resolving(linked), query: query, services: catalog, outlet: outlet)
        }
        guard serviceSearch("Gemini") != nil, serviceSearch("api.openai.com") != nil,
              serviceSearch("badopenai.com") == nil, serviceSearch("2001:b28:f23d::1") != nil,
              let excluded = serviceSearch("login.openai.com")?.subtitle else { throw Failure("服务搜索或排除提示不正确") }
        linked.addresses = ["login.openai.com"]
        guard let restored = serviceSearch("login.openai.com"), restored.addresses == [0],
              restored.subtitle != nil, restored.subtitle != excluded else { throw Failure("服务排除补回未显示") }
        let now = Date()
        let flow = Connection(session: now, started: now, process: .init(), host: "api.openai.com", ip: "192.0.2.12",
                              port: 443, transport: "TCP", inbound: "", capture: "", domainSource: nil,
                              origin: .unknown, rule: "", exit: .reject, revision: UUID(), profile: "")
        let join = ConnectionRuleRequest(.join, item: flow, library: PersonalLibrary())
        let subnet = try join.addressRange(nil, subnet: "192.0.2.12/24")
        let excludedIP = "192.0.2.12"
        linked.excludedAddresses = [excludedIP]
        let resolved = catalog.resolving(linked)
        let change = try ConnectionRuleChange(rules: [resolved], target: resolved, addition: .address(join.ranges[0]),
                                              knownAddresses: join.knownAddresses)
        guard join.ranges.contains(.exact("192.0.2.12")), subnet.addresses == ["192.0.2.0/24"],
              (try? join.addressRange(nil, subnet: "192.0.2.128/25")) == nil,
              serviceSearch("api.openai.com.") != nil, change.restoresExcluded, !change.duplicate,
              join.warning(for: change.rule, in: join.rules) == nil else { throw Failure("连接范围与服务排除不一致") }
        var unassigned = change.rule
        unassigned.exit = .unassigned
        guard join.warning(for: unassigned, in: join.rules) == String(localized: "命中此项后将按「其他流量」分流，跳过后续个人规则。", table: "Connections")
        else { throw Failure("跟随其他流量时需说明跳过后续个人规则") }
        var both = linked
        both.processes = ["worker"]
        var onlyHost = linked
        onlyHost.ports = "443"
        var destinations = both
        destinations.addresses.append("static.example.org")
        destinations.excludedAddresses = ["cdn.example.net"]
        let multipleEdits = String(localized: "多项匹配条件已变化，请核对范围", table: "Rules")
        guard RuleMatchSummary(onlyHost).change(from: RuleMatchSummary(both)) == multipleEdits,
              RuleMatchSummary(destinations).change(from: RuleMatchSummary(both)) == multipleEdits,
              RuleMatchSummary(both).change(from: RuleMatchSummary(both)) == nil else {
            throw Failure("多类条件同时增删不应仅报告其中一项范围变化")
        }
        var twoApps = both
        twoApps.processes.append("editor")
        var noExclusion = linked
        noExclusion.excludedAddresses = nil
        guard !RuleMatchSummary(both).removesRestriction(from: RuleMatchSummary(twoApps)),
              RuleMatchSummary(linked).removesRestriction(from: RuleMatchSummary(both)),
              RuleMatchSummary(noExclusion).change(from: RuleMatchSummary(linked)) ==
                String(localized: "已从服务排除列表中移除 \(excludedIP)", table: "Rules") else {
            throw Failure("移除一项和解除整类限制应区别提示，清除排除项要说明对应地址")
        }
        var exact = PersonalRule()
        exact.addresses = ["login.example.org"]
        var wider = exact
        wider.addresses = ["+.login.example.org"]
        let expansion = RuleMatchSummary(wider).change(from: RuleMatchSummary(exact))
        exact.addresses.append("+.example.org")
        wider.addresses.append("+.example.org")
        let covered = RuleMatchSummary(wider).change(from: RuleMatchSummary(exact))
        guard expansion != nil, covered != nil, covered != expansion,
              !RuleMatchSummary(wider).removesRestriction(from: RuleMatchSummary(exact)) else {
            throw Failure("已有地址完整覆盖新旧条件时，不能把单行修改认定为整体范围扩大")
        }
        let library = PersonalLibrary().binding(catalog)
        func create(_ process: Connection.Process, host: String?, ip: String? = nil) -> ConnectionRuleRequest {
            let evidence = Connection(session: now, started: now, process: process, host: host, ip: ip,
                                      port: 443, transport: "TCP", inbound: "", capture: "", domainSource: nil,
                                      origin: .unknown, rule: "", exit: .reject, revision: UUID(), profile: "")
            return ConnectionRuleRequest(.create, item: evidence, library: library)
        }
        let createRequest = create(.init(name: "worker"), host: "api.openai.com.", ip: "192.0.2.12")
        var dual = createRequest.item
        dual.sniffHost = "cdn.example.net"
        let names = ConnectionRuleRequest(.create, item: dual, library: library)
        var picked = names.editor.rule
        guard picked.addresses == ["cdn.example.net"], names.domainNote != nil,
              names.ranges.contains(.exact("api.openai.com")), names.knownAddresses == ["cdn.example.net", "192.0.2.12"],
              ConnectionRuleRequest(.block, item: dual, library: library).ranges.first == .exact("api.openai.com")
        else { throw Failure("嗅探和原始目标不一致时，不能同时带入两个地址或改变拦截目标") }
        picked.addresses = ["api.openai.com"]
        let originalTarget = names.verification(for: picked)
        guard names.warning(for: picked, in: names.rules)?.contains("cdn.example.net") == true,
              originalTarget.initialScope(for: picked)?.host == "api.openai.com", originalTarget.seed?.sniffHost == dual.sniffHost
        else { throw Failure("验证时应保留原始连接并采用最终选定的地址") }
        picked.addresses += ["cdn.example.net", "192.0.2.0/24"]
        guard names.verification(for: picked, preferring: ["192.0.2.0/24"]).initialScope(for: picked)?.host == "192.0.2.12"
        else { throw Failure("已有域名时也能按所选网段中的实际 IP 验证") }
        var owner = PersonalRule()
        owner.name = "示例规则组"
        owner.enabled = false
        owner.exit = .direct
        picked.name = "示例规则"
        picked.exit = .direct
        owner.members = [picked]
        let append = ConnectionRuleRequest(.join, item: dual, library: try library.replacingRules([owner]))
        guard append.scopes.isEmpty, append.warning(for: picked, in: append.rules) != nil,
              append.warning(for: picked, in: [picked]) == nil,
              append.warning(for: picked, in: [picked.copy(), picked]) != nil,
              ConnectionRuleRequest(.join, item: dual, library: library).scopes == names.scopes
        else { throw Failure("追加反馈应采用已保存的归属和顺序，仅无普通规则时需要创建选项") }
        dual.sniffHost = "API.OPENAI.COM"
        guard ConnectionRuleRequest(.create, item: dual, library: library).ranges == createRequest.ranges
        else { throw Failure("相同的域名证据不能重复列出") }
        dual.sniffHost = "bad host"
        guard ConnectionRuleRequest(.create, item: dual, library: library).editor.rule.addresses == ["api.openai.com"]
        else { throw Failure("不应以无效嗅探域名覆盖原域名") }
        var draft = createRequest.editor.rule
        guard draft.addresses == ["api.openai.com"], draft.applications == [.name("worker")],
              draft.ports.isEmpty, draft.transport == .any, draft.exit == nil,
              createRequest.scopes.first == .init(usesApp: true, address: "api.openai.com"),
              createRequest.scopes.contains(.init(usesApp: true, address: "192.0.2.12")),
              let service = createRequest.scopes.first(where: { $0.service == "openai" && !$0.usesApp }),
              let app = createRequest.scopes.first(where: { $0.usesApp && $0.address == nil && $0.service == nil })
        else { throw Failure("连接默认应保留进程和精确域名，IP、服务、端口和实际出口不得隐式加入") }
        draft.ports = "443"
        draft.transport = .tcp
        draft.exit = .direct
        draft.enabled = false
        draft.name = "示例规则"
        service.apply(to: &draft, original: createRequest.editor.rule)
        guard draft.applications.isEmpty, draft.serviceIDs == ["openai"], draft.addresses.isEmpty,
              draft.ports.isEmpty, draft.transport == .any, draft.name == "示例规则", !draft.enabled, draft.exit == .direct
        else { throw Failure("切换相关服务应替换匹配条件并保留用户设置") }
        draft.excludedAddresses = ["login.openai.com"]
        app.apply(to: &draft, original: createRequest.editor.rule)
        guard draft.applications == [.name("worker")], !draft.hasServices, draft.excludedAddresses == nil,
              draft.addresses.isEmpty, create(.init(path: "/usr/bin/example"), host: nil).application == .executable("/usr/bin/example"),
              create(.init(app: "示例应用"), host: "badopenai.com").scopes == [.init(usesApp: false, address: "badopenai.com")],
              create(.init(name: "core", isCore: true), host: nil).scopes.isEmpty,
              create(.init(), host: nil, ip: "192.0.2.12").editor.rule.addresses == ["192.0.2.12"]
        else { throw Failure("应用、IP、缺少证据和相似域名的范围不正确") }
        let original = try PersonalLibrary().replacingRules([linked])
        let request = RuleConditionRequest(rule: linked, revision: original.ruleSet.revision,
                                           condition: .exclusion(0), draft: PersonalRule())
        var replacement = request.draft
        replacement.addresses = ["login.example.org"]
        let refreshed = original.binding(catalog)
        let updated = try request.updating(replacement, in: refreshed)
        guard updated.excludedAddresses == replacement.addresses, !updated.missingServiceData,
              updated.serviceAddresses == resolved.serviceAddresses,
              (try? request.updating(replacement, in: refreshed.replacingRules([updated]))) == nil else {
            throw Failure("单项编辑必须复用新服务数据并拒绝旧规则修订")
        }
        let cleared = try RuleCondition.exclusion(0).replacing(in: linked, with: nil)
        guard cleared.excludedAddresses == nil, cleared.addresses == linked.addresses,
              cleared.serviceIDs == linked.serviceIDs else { throw Failure("移除排除项改动了其他条件") }
        print("PASS routing rule search, service links, highlighting and original condition indices")
    }

    static func ruleMenuChecks() async throws {
        let row = NSMenuItem(title: "示例规则", action: nil, keyEquivalent: "")
        let command = MenuCommandView(row.title, style: .rule) {}
        row.view = command
        let name = "示例节点 01" + String(repeating: "长名称", count: 8)
        var outlet = RuleOutlet(title: "🇺🇸 " + name, symbol: "network", region: .country("US"))
        command.syncRule(outlet)
        command.layoutSubtreeIfNeeded()
        let fields = command.subviews.compactMap { $0 as? NSTextField }
        guard let icon = command.subviews.compactMap({ $0 as? NSImageView }).first,
              icon.image?.size.width == 15,
              let title = fields.first(where: { $0.stringValue == row.title }),
              let detail = fields.first(where: { $0.stringValue == name }),
              title.frame.maxX < icon.frame.minX, icon.frame.maxX < detail.frame.minX,
              detail.frame.maxX <= command.bounds.maxX else {
            throw Failure("分流规则应在出口名称前显示单个国旗，长名称不能遮挡图标")
        }
        outlet.checking = true
        command.syncRule(outlet)
        guard icon.image == nil else { throw Failure("检查出口时应清除国旗") }
        outlet.checking = false
        outlet.invalid = true
        command.syncRule(outlet)
        guard icon.image == nil else { throw Failure("失效出口不应显示国旗") }

        let session = AppSession(environment: .preview)
        let model = session.overview, personal = model.personal
        let bar = WaylineMenu(session: session)
        try await waitFor("分流规则初始化超时") { !personal.busy && personal.document != nil }
        try bar.verifyEmptyRules()
        let (first, second) = ruleExamples()
        try await personal.saveRules([first, second], revision: personal.value.ruleSet.revision)
        personal.pauseRules()
        try bar.verifySelection(active: nil, paused: true)
        guard model.ruleStatus == "已暂停 1/2", let paused = bar.rulesMenu,
              let checked = paused.item(withTitle: first.name), checked.state == .on, !checked.isEnabled,
              let view = checked.view as? MenuCommandView, !view.accessibilityPerformPress(),
              paused.item(withTitle: second.name)?.isEnabled == false else {
            throw Failure("暂停时应保留勾选和数量，且不能切换单条规则")
        }
        try bar.invoke("启用分流规则", inRules: true)
        try await bar.verifyRuleCommands()
        var group = PersonalRule()
        group.name = "示例规则组"
        group.members = [first, second]
        group.exit = .reject
        try await personal.saveRules([group], revision: personal.value.ruleSet.revision)
        guard model.ruleStatus == "已启用 1/1", model.rulePlan.personal.map(\.id) == [first.id],
              model.rulePlan.personal.first?.exit == .reject else { throw Failure("组出口或一级计数错误") }
        try bar.invoke(group.name, inRules: true)
        try await waitFor("菜单未停用规则组") { !personal.busy && model.ruleStatus == "已启用 0/1" }
        guard model.rulePlan.personal.isEmpty else { throw Failure("停用组后仍有成员生效") }
        try bar.invoke(group.name, inRules: true)
        try await waitFor("启用规则组后成员状态发生变化") { !personal.busy && personal.value.rules == [group] }
        print("通过：菜单逐条启停、暂停、顺序和概览计数")
    }

    static func run() async throws {
        _ = NSApplication.shared
        try await networkRecovery()
        print("PASS network recovery, fresh TUN grant, manual stop and proxy conflict")
        try ruleSearchChecks()
        try await inheritedMissingExit()
        try await ruleMenuChecks()
        try await overviewChecks()
        try await serviceRetryChecks()
        try trafficChecks()
        try await connectionGroupChecks()
        try await connectionWindowChecks()
        try connectionExitMenuChecks()
        try await componentChecks()
        try await toggleLayouts()
        try await noticeLayouts()
        try await serverChecks()
        try await chainChecks()
        try await feedbackStates()
        try badgeStates()
        try cardLayouts()
        try await cardPreviews()
        try await exitCardStates()
        try await serviceCardStates()
        try await firstRunSheets()
        var environment = AppEnvironment.preview
        environment.makePowerSession = { PowerSession(step: .zero) {} }
        let exitSamples = ExitSamples()
        environment.inspectExit = { try await exitSamples.reply($0, path: $1) }
        let session = AppSession(environment: environment)
        let main = MainWindow(session: session)
        let model = main.testedModel
        let personal = model.personal
        let bar = WaylineMenu(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: main)
        window.contentView?.layoutSubtreeIfNeeded()
        try await waitFor("分流规则初始化超时") { !personal.busy && personal.document != nil }

        let (first, second) = ruleExamples()
        try await checkCorePresentation(session, rule: first)
        let rows = [first, second]
        try await personal.saveRules(rows, revision: personal.value.ruleSet.revision)
        personal.pauseRules()

        // A preselection in the window must not mark the menu as capturing.
        model.capture = .tun
        try bar.verifySelection(active: nil, paused: true)
        let activity = session.panel.activity
        guard activity.retainedPage == nil else { throw Failure("首次打开不应预加载其他页面") }
        window.orderBack(nil)
        try await waitFor("概览未完成首次出口检测") { model.exitIP.quality != nil }
        let detected = model.exitIP.detected
        session.navigation.destination = .proxies
        try await waitFor("进入代理时未保留概览") { activity.retainedPage == .overview }
        session.navigation.destination = .overview
        try await waitFor("返回概览时未保留代理") { activity.retainedPage == .proxies }
        session.navigation.destination = .logs
        try await waitFor("离开概览与代理后未释放隐藏页面") {
            session.navigation.destination == nil && activity.retainedPage == nil
        }
        session.navigation.destination = .proxies
        try await waitFor("从日志跳转代理失败") { session.navigation.destination == nil }
        guard activity.retainedPage == nil else { throw Failure("日志不应留在后台") }
        session.navigation.destination = .overview
        try await waitFor("再次切换时未保留代理") { activity.retainedPage == .proxies }
        try await Task.sleep(for: .milliseconds(450))
        guard exitSamples.addresses == 1, exitSamples.reports == 3, model.exitIP.detected == detected,
              model.exitIP.quality?.score == 93 else { throw Failure("切页后重复查询或丢失出口信息") }
        window.close()
        try await waitFor("主窗口关闭事件未到达共享会话") { session.panel.activity.closed }
        guard activity.retainedPage == nil else { throw Failure("关窗时未释放隐藏页面") }

        var sceneOpens = 0
        session.panel.present {
            sceneOpens += 1
            window.makeKeyAndOrderFront(nil)
        }
        session.panel.present { sceneOpens += 1 }
        guard sceneOpens == 1, window.isVisible, !activity.closed else { throw Failure("关窗后应恢复一次场景，置前时应复用窗口") }
        window.close()
        try await waitFor("再次关闭窗口未暂停") { activity.closed }
        try await bar.verifyMeasurements()
        let steps: [(String, CaptureMode, PowerSession.Phase)] = [
            ("系统代理", .system, .running), ("系统代理", .system, .localOnly),
            ("TUN 模式", .tun, .running), ("TUN 模式", .tun, .localOnly),
            ("停止本地代理", .tun, .stopped),
            ("TUN 模式", .tun, .running), ("TUN 模式", .tun, .localOnly),
            ("系统代理", .system, .running), ("系统代理", .system, .localOnly),
            ("停止本地代理", .system, .stopped)
        ]
        for (title, mode, phase) in steps {
            if title == "系统代理" || title == "TUN 模式" {
                try bar.pressCapture(title)
            } else {
                try bar.invoke(title)
            }
            try await waitFor("\(title) 后概览状态未同步") {
                model.power.phase == phase && model.capture == mode &&
                    model.settings.activeCapture == (phase == .running ? mode : nil)
            }
            let warning = session.quitWarning(reason: nil)
            guard (warning != nil) == (phase != .stopped),
                  [kAEShutDown, kAERestart, kAEReallyLogOut, kAEQuitAll].allSatisfy({ session.quitWarning(reason: $0) == nil })
            else { throw Failure("退出提醒未跟随代理状态或阻碍系统退出") }
            session.dns.simulateIndependent(true)
            guard let withDNS = session.quitWarning(reason: nil), withDNS != warning else {
                throw Failure("退出提醒未包含独立 DNS 保护")
            }
            model.settings.update { $0.general.confirmQuit = false }
            guard session.quitWarning(reason: nil) == nil else { throw Failure("关闭退出确认后仍有提醒") }
            model.settings.update { $0.general.confirmQuit = true }
            session.dns.simulateIndependent(false)
            if phase == .running && mode == .system {
                try await waitFor("网速采样未启动") { session.menuStatus.sample != nil }
                for name in [NSAppearance.Name.aqua, .darkAqua] {
                    NSApp.appearance = NSAppearance(named: name)
                    for rate in [0.000027, 0.987, 99.9, 999.0] {
                        let icon = RouteIcon(model: model, sample: (rate, rate), reduceMotion: true)
                        let image = icon.image()
                        guard image.size.width == 72, image.tiffRepresentation != nil,
                              icon.label.contains("上传"), icon.label.contains("下载") else {
                            throw Failure("双行网速宽度、渲染或辅助功能异常")
                        }
                    }
                }
                NSApp.appearance = nil
                session.menuStatus.appearance.singleLine = true
                let single = RouteIcon(model: model, sample: (99.9, 0.987), reduceMotion: true)
                guard single.image().size.width == 162 else { throw Failure("单行网速宽度异常") }
                session.menuStatus.appearance.singleLine = false
            }
            guard session.panel.activity.closed, personal.value.rules == rows, personal.paused else {
                throw Failure("\(title) 后窗口被打开或分流规则发生变化")
            }
            try bar.verifySelection(active: phase == .running ? mode : nil, paused: true)
        }

        try bar.invoke("启用分流规则", inRules: true)
        guard !personal.paused, personal.value.rules == rows else {
            throw Failure("菜单恢复分流规则后，主窗口的暂停状态或逐条设置有误")
        }
        try bar.verifySelection(active: nil, paused: false)
    }
}

private extension WaylineMenu {
    func checkSubscriptionActions() async throws {
        menuNeedsUpdate(menu)
        menuWillOpen(menu)
        defer { menuDidClose(menu) }
        guard let id = model.current?.id, let profiles = menu.items.first?.submenu,
              let update = profiles.item(withTitle: String(localized: "更新当前订阅", table: "MenuBar")),
              update.isEnabled, profiles.items.last?.title == String(localized: "管理订阅…", table: "MenuBar")
        else { throw MenuSessionTests.Failure("缺少当前订阅操作") }
        let rows = profiles.items
        let size = profiles.size
        profiles.performActionForItem(at: profiles.index(of: update))
        guard session.subscriptions.busy == [id] else { throw MenuSessionTests.Failure("更新范围错误") }
        menuNeedsUpdate(menu)
        refreshSubscription?()
        guard !update.isEnabled, profiles.items == rows, profiles.size == size, menu.items.first?.submenu === profiles
        else { throw MenuSessionTests.Failure("更新中配置菜单发生跳动") }
        try await MenuSessionTests.waitFor("更新后菜单未恢复") { session.subscriptions.busy.isEmpty && update.isEnabled }
        model.profile = ""
        try await MenuSessionTests.waitFor("无当前配置时更新未禁用") { !update.isEnabled }
        guard profiles.items == rows, profiles.size == size, menu.items.first?.submenu === profiles else {
            throw MenuSessionTests.Failure("配置变化后菜单发生跳动")
        }
    }

    func checkStatusClick() throws {
        guard let button = item.button, let window = button.window else {
            throw MenuSessionTests.Failure("未挂载状态栏按钮")
        }
        let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        // Starting menu tracking on mouse-down lets the menu consume the button's
        // mouse-up, leaving AppKit unable to dispatch subsequent Dock events.
        let observer = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: menu, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                guard NSApp.currentEvent?.type == .leftMouseUp else {
                    print("状态栏按钮尚未收到鼠标松开事件就开始跟踪菜单")
                    exit(1)
                }
                self.menu.perform(#selector(NSMenu.cancelTracking), with: nil, afterDelay: 0, inModes: [.eventTracking])
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let before = generation
        NSApp.postEvent(event(.leftMouseUp), atStart: true)
        NSApp.sendEvent(event(.leftMouseDown))
        guard generation != before, !tracking, item.menu == nil else {
            throw MenuSessionTests.Failure("左键点击未正常展开并收起状态栏菜单")
        }
    }

    func verifyEmptyRules() throws {
        menuNeedsUpdate(menu)
        guard rulesMenu == nil, model.ruleStatus == "未设置" else {
            throw MenuSessionTests.Failure("无规则时菜单入口或概览状态有误")
        }
    }

    func verifyRuleCommands() async throws {
        menuNeedsUpdate(menu)
        let personal = model.personal
        let original = personal.value.rules
        menuWillOpen(menu)
        defer { menuDidClose(menu) }
        guard let rules = rulesMenu, let parent = menu.items.first(where: { $0.submenu === rules }),
              let first = rules.item(withTitle: "Z"), let second = rules.item(withTitle: "A"),
              rules.index(of: first) < rules.index(of: second),
              first.state == .on, second.state == .off,
              let view = first.view as? MenuCommandView,
              view.accessibilityLabel()?.contains("直连") == true,
              second.view?.accessibilityLabel()?.contains("拒绝") == true,
              parent.attributedTitle?.string.hasSuffix("已启用 1/2") == true else {
            throw MenuSessionTests.Failure("菜单未按匹配顺序显示规则、勾选、出口和数量")
        }
        for (item, count) in [(first, 0), (second, 1), (first, 2), (second, 1)] {
            let previous = item.state
            if item === first {
                guard view.accessibilityPerformPress() else { throw MenuSessionTests.Failure("规则无法切换") }
            } else {
                rules.performActionForItem(at: rules.index(of: item))
            }
            let status = "已启用 \(count)/2"
            try await MenuSessionTests.waitFor("规则切换后菜单和概览未同步") {
                !personal.busy && item.state != previous && item.isEnabled && model.ruleStatus == status &&
                    parent.attributedTitle?.string.hasSuffix(status) == true
            }
            guard tracking, rulesMenu === rules, session.navigation.destination == nil,
                  personal.value.rules.map(\.id) == original.map(\.id),
                  personal.value.rules.map(\.enabled) == [first.state == .on, second.state == .on] else {
                throw MenuSessionTests.Failure("逐条切换改变了规则顺序、窗口或菜单状态")
            }
        }
    }

    // The parent uses an attributed title that includes the live rule count.
    var rulesMenu: NSMenu? {
        menu.items.compactMap(\.submenu).first { $0.item(withTitle: "启用分流规则") != nil }
    }

    func invoke(_ title: String, inRules: Bool = false) throws {
        menuNeedsUpdate(menu)
        let target = inRules ? rulesMenu : menu
        guard let target, let item = target.item(withTitle: title), item.isEnabled, !item.isHidden else {
            throw MenuSessionTests.Failure("菜单命令不可用：\(title)")
        }
        target.performActionForItem(at: target.index(of: item))
    }

    func pressCapture(_ title: String) throws {
        menuNeedsUpdate(menu)
        guard let item = menu.item(withTitle: title), item.isEnabled, !item.isHidden,
              let view = item.view as? MenuCommandView else {
            throw MenuSessionTests.Failure("缺少接管菜单动作")
        }
        item.isEnabled = false
        view.syncState()
        guard !view.accessibilityPerformPress() else { throw MenuSessionTests.Failure("禁用的接管动作可执行") }
        item.isEnabled = true
        view.syncState()
        guard view.accessibilityPerformPress() else { throw MenuSessionTests.Failure("接管动作未执行") }
    }

    func verifySelection(active: CaptureMode?, paused: Bool) throws {
        menuNeedsUpdate(menu)
        guard menu.item(withTitle: "关闭接管") == nil else {
            throw MenuSessionTests.Failure("仍有多余的关闭接管命令")
        }
        for (title, mode) in [("系统代理", CaptureMode.system), ("TUN 模式", .tun)] {
            guard let item = menu.item(withTitle: title), item.state == (active == mode ? .on : .off),
                  item.isEnabled else {
                throw MenuSessionTests.Failure("「\(title)」勾选有误")
            }
        }
        guard let enable = rulesMenu?.item(withTitle: "启用分流规则") else {
            throw MenuSessionTests.Failure("缺少「启用分流规则」菜单项")
        }
        guard enable.state == (paused ? .off : .on) else {
            throw MenuSessionTests.Failure("菜单的分流规则启用状态与概览不一致")
        }
    }
}

private extension WaylineMenu {
    func verifyMeasurements() async throws {
        let nodes = model.nodes
        let example = Subscription(name: "Example", host: "example.org", usage: .init(12, of: 40))
        guard Self.subscriptionSummary(example)?.contains("GiB") == true,
              Self.subscriptionSummary(.init(localFile: URL(fileURLWithPath: "/tmp/mock.yaml"))) == nil else {
            throw MenuSessionTests.Failure("订阅用量摘要不正确")
        }
        menuNeedsUpdate(menu)
        let snapshot = model.proxies
        let expected = snapshot.groups.map(\.id)
        let visible = menu.items.compactMap { row in
            row.submenu.flatMap { pendingGroups[ObjectIdentifier($0)]?.0.id }
        }
        guard !visible.isEmpty, expected.starts(with: visible),
              menu.items.contains(where: { !$0.isHidden && $0.title.contains("模拟 · 未接管网络") })
        else { throw MenuSessionTests.Failure("策略组顺序或模拟提示异常") }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance)
            let header = NSMenu()
            _ = header.branch("示例配置", value: "31.4/302.1 GiB · 剩余118天", style: .summary)
            _ = header.branch("选择节点", value: "示例出口")
            guard header.items.count == 2, header.items[0].toolTip == nil,
                  header.items[1].view != nil, header.items[1].submenu != nil,
                  let label = header.items[1].attributedTitle,
                  label.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .labelColor,
                  label.attribute(.foregroundColor, at: label.length - 1, effectiveRange: nil) as? NSColor == .secondaryLabelColor,
                  header.size.width < 330 else { throw MenuSessionTests.Failure("菜单摘要或出口层级不正确") }
        }
        NSApp.appearance = nil
        let list = NSMenu()
        list.autoenablesItems = false
        guard let group = model.proxies.groups.first else { throw MenuSessionTests.Failure("缺少测试组") }
        nodes.clearDelays()
        populate(list, group: group, snapshot: model.proxies)
        menuWillOpen(menu)
        defer { nodes.prepare = nil; menuDidClose(menu) }
        guard let test = list.item(withTitle: "延迟测速")?.view as? MenuCommandView,
              let retryButton = list.item(withTitle: "重测失败节点")?.view as? MenuCommandView,
              !retryButton.isAccessibilityEnabled(), list.item(withTitle: "取消测速") == nil,
              list.items.last?.title == "在代理页面中查看…",
              list.items.dropLast().last?.isSeparatorItem == true else {
            throw MenuSessionTests.Failure("缺少原位测速控件")
        }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { node in
                switch node.id {
                case "hk": return 100
                case "hk2": return 300
                case "jp1": return 301
                case "de": throw RuntimeFailure.unavailable
                case "uk": throw RuntimeFailure.communication
                case "fr": return nil
                default: try await Task.sleep(for: .milliseconds(180)); return 50
                }
            })
        }
        let initialRows = list.items.filter { !$0.isHidden }
        let initialHeight = list.size.height
        _ = test.accessibilityPerformPress()
        try await MenuSessionTests.waitFor("未逐项发布测速结果") {
            nodes.measuring && nodes.delays["hk"] == 100 && !test.isAccessibilityEnabled()
        }
        guard list.items.filter({ !$0.isHidden }) == initialRows, list.size.height == initialHeight else {
            throw MenuSessionTests.Failure("测速中菜单行或高度发生变化")
        }
        try await MenuSessionTests.waitFor("测速未完成") { !nodes.measuring }
        try await MenuSessionTests.waitFor("测速入口未恢复") { test.isAccessibilityEnabled() }
        guard list.items.filter({ !$0.isHidden }) == initialRows, list.size.height == initialHeight else {
            throw MenuSessionTests.Failure("出现失败节点后菜单行或高度发生变化")
        }
        let speed = store.settings.kernel.speedTest
        guard DelayLabel(nodes: nodes, id: "hk", speed: speed).tint == .fast,
              DelayLabel(nodes: nodes, id: "hk2", speed: speed).tint == .fast,
              DelayLabel(nodes: nodes, id: "jp1", speed: speed).tint == .medium,
              DelayLabel(nodes: nodes, id: "de", speed: speed).tint == nil,
              DelayLabel(nodes: nodes, id: "fr", speed: speed).tint == .unavailable,
              nodes.delayText("de") == "未执行", nodes.delayText("fr") == "超时", nodes.delayText("uk") == "失败",
              session.panel.activity.closed, tracking else { throw MenuSessionTests.Failure("节点结果或菜单状态不符") }
        guard let next = group.members.first(where: { $0.node != nil && $0.id != snapshot.selected(group)?.id }) else {
            throw MenuSessionTests.Failure("缺少可切换节点")
        }
        model.select(next, in: group, using: snapshot)
        try await MenuSessionTests.waitFor("切换节点未更新配置") {
            model.proxies.selected(group)?.id == next.id
        }
        guard model.proxies.recentChoices(in: group.id).first?.id == next.id else {
            throw MenuSessionTests.Failure("切换成员后最近使用记录未同步")
        }
        let reopened = NSMenu()
        populate(reopened, group: group, snapshot: model.proxies)
        guard nodes.delays["hk"] == 100, !nodes.needsRetry("de"), nodes.delayText("fr") == "超时",
              reopened.items.contains(where: { $0.accessibilityLabel()?.hasSuffix("，100 ms") == true }) else {
            throw MenuSessionTests.Failure("切换节点后代理页或重新展开的菜单丢失测速结果")
        }
        var custom = speed
        custom.fastMilliseconds = 99
        custom.slowMilliseconds = 300
        let slow = DelayLabel(nodes: nodes, id: "hk2", speed: custom)
        guard slow.tint == .slow, slow.badge() != nil,
              DelayLabel(nodes: nodes, id: "hk", speed: custom).tint == .medium,
              DelayLabel(nodes: nodes, id: "untested", speed: custom).text == "—" else {
            throw MenuSessionTests.Failure("菜单未遵循自定义阈值")
        }
        for colors in [WaylineTheme.standard.light, WaylineTheme.standard.dark] {
            guard colors.latencyColor(nodes.latencyLevel("hk2", speed: speed)) == colors.success,
                  colors.latencyColor(nodes.latencyLevel("jp1", speed: speed)) == colors.warning,
                  colors.latencyColor(nodes.latencyLevel("hk2", speed: custom)) == colors.error,
                  colors.latencyColor(nodes.latencyLevel("fr", speed: speed)) == colors.error,
                  colors.latencyColor(nodes.latencyLevel("de", speed: speed)) == colors.muted,
                  colors.latencyColor(nodes.latencyLevel("untested", speed: speed)) == colors.muted
            else { throw MenuSessionTests.Failure("节点列表延迟颜色不一致") }
        }
        nodes.prepare = { _, _ in NodeMeasurement(latency: { _ in 25 }) }
        guard retryButton.accessibilityPerformPress() else { throw MenuSessionTests.Failure("菜单重测不可用") }
        try await MenuSessionTests.waitFor("菜单重测后入口未恢复") {
            nodes.delays["uk"] == 25 && !nodes.measuring && test.isAccessibilityEnabled() && !retryButton.isAccessibilityEnabled()
        }
        guard nodes.delayText("de") == "未执行", nodes.delays["uk"] == 25, nodes.delays["fr"] == 25,
              nodes.total == 2, nodes.delays["hk"] == 100 else { throw MenuSessionTests.Failure("菜单重测范围错误") }
        nodes.prepare = { _, _ in NodeMeasurement(latency: { _ in try await Task.sleep(for: .seconds(3)); return 500 }) }
        _ = test.accessibilityPerformPress()
        try await MenuSessionTests.waitFor("测速未开始") { nodes.measuring && test.isAccessibilityEnabled() == false }
        guard nodes.latencyLevel("hk", speed: speed) == nil else { throw MenuSessionTests.Failure("测速中残留旧颜色") }
        nodes.cancelMeasurement()
        try await MenuSessionTests.waitFor("测速未取消") { !nodes.measuring }
        guard nodes.delays["hk"] == 100 else { throw MenuSessionTests.Failure("取消后覆盖了结果") }

        let targets = (0..<40).map { ProxyNode(id: "mock-\($0)", name: "Mock", region: "", source: "", transport: "") }
        nodes.prepare = { _, _ in NodeMeasurement(latency: { _ in try await Task.sleep(for: .milliseconds(100)); return 100 }) }
        let expiring = NodesViewModel(service: AppEnvironment.preview.service, cacheLifetime: 0.1)
        expiring.prepare = { _, _ in NodeMeasurement(latency: { _ in nil }) }
        _ = try await expiring.measure([targets[0]], concurrency: 1)
        guard expiring.needsRetry(targets[0].id) else { throw MenuSessionTests.Failure("未缓存超时结果") }
        try await MenuSessionTests.waitFor("过期测速仍显示在菜单或重试列表中") {
            !expiring.needsRetry(targets[0].id) && DelayLabel(nodes: expiring, id: targets[0].id, speed: speed).text == "—"
        }
        for limit in [5, speed.concurrency] {
            let start = ContinuousClock.now
            let batch = Task { try await nodes.measure(targets, concurrency: limit) }
            try await MenuSessionTests.waitFor("测速并发数未达到设置值") { nodes.active.count == limit }
            guard try await batch.value == targets.count else { throw MenuSessionTests.Failure("未完成整组测速") }
            print("40 个模拟节点，并发 \(limit)，耗时 \(start.duration(to: .now))")
        }
    }
}

private extension WaylineMenu {
    func verifyMemberMenu(chain: ProxyNode) throws {
        let hk = ProxyNode(id: "first", name: "🇭🇰 香港示例节点 01", region: "", source: "A", transport: "ss")
        let added = ProxyNode(id: "second", name: hk.name, region: "", source: "B", transport: "ss")
        let group = ProxyGroup(id: "menu", name: "选择节点",
                               members: [.node(hk), .direct, .node(chain), .node(added)],
                               currentID: chain.id, addedIDs: [chain.id, added.id])
        let snapshot = ProxySelection(profile: "sample", groups: [group], state: SessionState())
        let parent = NSMenu()
        let originalSize = ExitFlag.image(for: "US")?.size
        add(group, to: parent, snapshot: snapshot)
        guard let main = parent.items.first, let list = main.submenu,
              let text = main.attributedTitle, text.containsAttachments,
              text.string.hasSuffix(chain.name) else {
            throw MenuSessionTests.Failure("主菜单未展示当前代理链的出口旗帜")
        }
        menuNeedsUpdate(list)
        let rows = list.items.filter { $0.image != nil }
        guard rows.count == 3,
              rows[0].state == .on, rows[0].image?.accessibilityDescription == ServerRegion.country("US").regionLabel,
              rows[0].image?.size.width == 15, ExitFlag.image(for: "US")?.size == originalSize,
              rows[1].attributedTitle?.string.hasPrefix("香港示例节点 01 · B\t") == true,
              rows[2].attributedTitle?.string.hasPrefix("香港示例节点 01 · A\t") == true,
              rows[2].image?.accessibilityDescription == ServerRegion.country("HK").regionLabel,
              list.item(withTitle: ProxyMember.direct.name)?.image == nil,
              list.items.last?.title == String(localized: "在代理页面中查看…", table: "MenuBar") else {
            throw MenuSessionTests.Failure("策略组菜单的置顶、选中、同名来源或地区图标有误")
        }
        let flag = rows[0].image
        let batch = MeasurementMenu(NSMenu(), model: model, targets: [chain])
        batch.append(rows[0], name: chain.name, id: chain.id)
        batch.refresh()
        guard rows[0].image === flag, rows[0].state == .on,
              rows[0].attributedTitle?.containsAttachments == true else {
            throw MenuSessionTests.Failure("刷新测速徽章丢失菜单旗帜或勾选状态")
        }
        for row in rows { try MenuSessionTests.verifyVisibleIcon(row) }

        globalMenu(GlobalRoute(selection: snapshot, sources: [], library: model.personal.catalog,
                               primary: "group:" + group.id, pin: nil))
        guard let exits = menu.items.last?.submenu, let automatic = exits.items.first, automatic.state == .on,
              let personal = exits.item(withTitle: String(localized: "我的代理"))?.submenu?.item(withTitle: chain.name)
        else { throw MenuSessionTests.Failure("全局出口缺少跟随主要出口或个人代理链") }
        try MenuSessionTests.verifyVisibleIcon(automatic)
        try MenuSessionTests.verifyVisibleIcon(personal)
    }
}
