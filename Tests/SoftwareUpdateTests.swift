
import WaylineMock
import WaylineSystemProxy

enum UpdateLaunchFixture {
    static func sync(_ app: URL, _ service: UUID) throws {
        let dir = app.deletingLastPathComponent()
        let expected = try String(contentsOf: dir.appending(path: "service"), encoding: .utf8)
        guard service.uuidString == expected else { throw CocoaError(.fileReadCorruptFile) }
        let id = InstalledFile(path: app.path).installationID
        try Data(id.uuidString.utf8).write(to: dir.appending(path: "synced"))
        if FileManager.default.fileExists(atPath: app.appending(path: "reject").path) { throw CancellationError() }
    }

    static func check(_ launcher: Process, app: URL, service: UUID?) throws {
        let args = UpdateLaunch.arguments(for: app, service: service)
        guard launcher.arguments?.suffix(args.count).elementsEqual(args) == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if app.lastPathComponent == "Rollback.app" { throw CancellationError() }
    }
}

// Compiled with the native menu to verify the status row in place.
private extension MenuSessionTests {
    actor TransferFixture {
        var requests = 0
        var proceed = false
        var release = ReleaseInfo(.failed)
        func publish(_ value: ReleaseInfo) { release = value }

        func fetch(_ directory: URL, progress: @Sendable (Int?) -> Void) async throws {
            requests += 1
            progress(64)
            while !proceed { try await Task.sleep(for: .milliseconds(10)) }
            if requests == 2 { throw URLError(.networkConnectionLost) }
            try Data("fixture".utf8).write(to: directory.appending(path: "Update.dmg"))
        }

        func finish() { proceed = true }
    }

    static func replacementChecks() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        for (mode, service, rollback, updateCore): (SetupMode, UUID?, Bool, Bool) in [
            (.system, UUID(), true, false), (.system, UUID(), false, false), (.system, nil, false, false),
            (.local, nil, false, false), (.system, UUID(), false, true), (.system, UUID(), true, true)
        ] {
            let dir = root.appending(path: UUID().uuidString)
            let app = dir.appending(path: rollback ? "Rollback.app" : "Wayline.app")
            let staged = dir.appending(path: "Update.app")
            try files.createDirectory(at: app, withIntermediateDirectories: true)
            try files.createDirectory(at: staged, withIntermediateDirectories: true)
            let old = InstalledFile(path: app.path).installationID
            let new = InstalledFile(path: staged.path).installationID
            let setup = SetupRecord(root: dir, installation: old)
            try setup.finish(mode)
            var sync: UpdateLaunch.CoreSync?
            if updateCore, let service {
                sync = .init(installation: service, appRequirement: "fixture")
                try Data(service.uuidString.utf8).write(to: dir.appending(path: "service"))
                if rollback { try Data().write(to: staged.appending(path: "reject")) }
            }
            do {
                try OnlineUpdate.replace(app, with: staged, setup: setup, service: service, sync: sync)
                if rollback { throw Failure("更新启动失败后未回滚") }
            } catch is CancellationError where rollback {}
            let current = InstalledFile(path: app.path).installationID
            let synced = try? String(contentsOf: dir.appending(path: "synced"), encoding: .utf8)
            guard synced == (updateCore ? current.uuidString : nil) else { throw Failure("托管内核与更新后的应用不一致") }
            let expected = mode == .system && service == nil ? nil : mode
            guard current == (rollback ? old : new), SetupRecord(root: dir, installation: current).completed == expected else {
                throw Failure("更新后首次设置记录与安装或服务状态不符")
            }
        }
    }

    static func deferFirstSetupChecks() async throws {
        let installation = AppInstallation(preview: true)
        var environment = AppEnvironment.preview
        environment.installation = installation
        let proxy = ProxySettings()
        environment.portChecker = MockPortChecker([proxy.mixedPort.port: .occupied])
        let session = AppSession(environment: environment)
        let view = NSHostingView(rootView: FirstRunView(session: session, installation: installation).waylineTheme(.standard))
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                             styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = view
        panel.orderBack(nil)
        try await Task.sleep(for: .milliseconds(350))
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53),
              view.performKeyEquivalent(with: escape) else { throw Failure("首次设置无法使用 Esc 稍后设置") }
        try await waitFor("稍后设置未进入本地模式") { !installation.presenting && installation.mode == .local }
        guard session.overview.settings.settings.proxy == proxy else { throw Failure("稍后设置修改了代理端口") }
    }

    static func updateAuthorizationChecks() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let app = root.appending(path: "Wayline.app")
        let staged = root.appending(path: "Update.app")
        try files.createDirectory(at: app, withIntermediateDirectories: true)
        try files.createDirectory(at: staged, withIntermediateDirectories: true)
        func installation() -> AppInstallation {
            AppInstallation(preview: true, root: root, installation: InstalledFile(path: app.path).installationID)
        }
        func session(_ installation: AppInstallation, _ capture: SystemCapture) -> AppSession {
            var environment = AppEnvironment.isolatedRuntime(capture: capture)
            environment.installation = installation
            environment.settingsRepository = SettingsFiles(directory: root)
            environment.portChecker = installation.reauthorizing ? MockPortChecker([ProxySettings().mixedPort.port: .occupied]) : MockPortChecker()
            let result = AppSession(environment: environment)
            result.overview.power.connectLocal {} stop: {}
            result.overview.power.acquire = {}
            return result
        }
        let setup = SetupRecord(root: root, installation: InstalledFile(path: app.path).installationID)
        try setup.finish(.local)
        let original = installation()
        let capture = SystemCapture(client: IsolatedCaptureClient())
        let before = session(original, capture)
        try await waitFor("服务检查未完成") { capture.connected && !capture.managing }
        await capture.manage(.register)
        guard setup.completed == .system else { throw Failure("补装服务后未更新设置记录") }
        let id = UUID()
        let launch = UpdateLaunch.arguments(for: app, service: id)
        let mismatched = installation()
        mismatched.checkLaunchService(.eligible(UUID()), arguments: launch)
        let pending = installation()
        pending.checkLaunchService(.pending(id), arguments: launch)
        guard mismatched.startupTiming == .disabled, pending.startupTiming == .afterAuthorization else {
            throw Failure("未区分服务身份变化和等待后台批准")
        }
        let unknown = SystemCapture(client: IsolatedCaptureClient(registration: .unconfirmed(id)))
        let unconfirmed = session(pending, unknown)
        try await waitFor("后台权限未确认时误判为可接管") {
            unknown.lastFailure == .permissionUnknown && !unknown.managing
        }
        guard unconfirmed.overview.power.phase == .stopped else { throw Failure("后台权限未确认时提前启动") }
        // Older versions could retain the initial local choice even after enabling capture.
        try setup.finish(.local)
        before.overview.power.toggle()
        try await waitFor("更新前未开启模拟代理") { before.overview.power.capturing }
        try await original.testPreparation(before, hadService: true)
        guard original.proxyStateBeforeUpdate == .running, before.overview.power.phase == .stopped,
              setup.completed == nil, setup.requiresReauthorization else { throw Failure("手动准备更新丢失接管记录") }
        before.overview.settings.recordNormalExit(original.proxyStateBeforeUpdate)
        try OnlineUpdate.replace(app, with: staged, setup: setup, service: nil)
        let next = installation()
        let client = IsolatedCaptureClient()
        await client.failHealth(.installation)
        let service = SystemCapture(client: client)
        let reopened = session(next, service)
        let power = reopened.overview.power
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 640),
                             styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = NSHostingView(rootView: MainWindow(session: reopened))
        panel.orderBack(nil)
        try await waitFor("更新后没有等待授权") {
            panel.attachedSheet != nil && next.reauthorizing && service.lastFailure == .installation && !service.managing
        }
        await client.cancelNextInstall()
        await service.manage(.register)
        try next.finishSetup(.system, in: reopened)
        guard next.presenting, power.phase == .stopped else { throw Failure("取消管理员授权后提前启动") }
        await client.failHealth(.approval)
        await service.manage(.check)
        guard service.needsApproval, power.phase == .stopped else { throw Failure("等待后台批准时提前启动") }
        await client.failHealth(nil)
        await service.manage(.check)
        guard service.connected else { throw Failure("后台批准后核验失败") }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: appearance)
            panel.setContentSize(appearance == .aqua ? NSSize(width: 1100, height: 720) : NSSize(width: 900, height: 560))
            panel.attachedSheet?.selectNextKeyView(nil)
            try await Task.sleep(for: .milliseconds(100))
            guard let sheet = panel.attachedSheet, sheet.frame.width <= panel.frame.width,
                  sheet.frame.height <= panel.frame.height else { throw Failure("重新授权提示超出窗口范围") }
        }
        try await waitFor("重新授权后没有按上次状态启动") {
            !next.presenting && panel.attachedSheet == nil && power.capturing
        }
        guard reopened.overview.settings.settings.proxy == before.overview.settings.settings.proxy else {
            throw Failure("重新授权修改了代理端口")
        }
        guard !installation().presenting else { throw Failure("授权成功后仍重复引导") }
        power.stop()
        await power.waitUntilStopped()
    }

    static func softwareUpdateChecks() async throws {
        try await deferFirstSetupChecks()
        try await updateAuthorizationChecks()
        try replacementChecks()
        let cache = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = "local.wayline.update-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: cache)
            defaults.removePersistentDomain(forName: suite)
        }
        let fixture = TransferFixture()
        let image = "Wayline-9.0.0-1-" + WaylineReleases.chip + ".dmg"
        let earlier = image.replacingOccurrences(of: "9.0.0", with: "8.0.0")
        await fixture.publish(ReleaseInfo(.installable(tag: "v8.0.0", image: earlier)))
        let update = SoftwareUpdate(check: { _ in await fixture.release },
                                    cache: cache, defaults: defaults, version: "1.0.0",
                                    fetch: { tag, asset, directory, progress in
                                        guard tag == "v9.0.0", asset == image else { throw Failure("下载了中间版本") }
                                        try await fixture.fetch(directory, progress: progress)
                                    },
                                    verify: { _, _, disk, _ in
                                        guard try Data(contentsOf: disk) == Data("fixture".utf8) else { throw Failure("安装包内容有误") }
                                        return disk
                                    })
        var environment = AppEnvironment.preview
        environment.installation = AppInstallation(preview: true)
        environment.makeSoftwareUpdate = { _ in update }
        let session = AppSession(environment: environment)
        let bar = WaylineMenu(session: session)
        guard let row = bar.updateTestRow(), row.isHidden, update.status == nil, !update.automatic else { throw Failure("空闲状态或菜单位置有误") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 890, height: 640),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var selections = [Destination]()
        let selection = Binding<Destination>(get: { .overview }, set: { selections.append($0) })
        window.contentView = NSHostingView(rootView: HStack {
            MainSidebar(session: session, search: GlobalSearch(), selection: selection) { _ in }.frame(width: 176)
            AboutSettingsView(session: session)
        }.waylineTheme(.standard).background(Color(nsColor: .windowBackgroundColor)))
        window.makeKeyAndOrderFront(nil)
        func clickFooter(_ x: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 29), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                NSApp.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(120))
        }
        var alertText = ""
        func cancelOffer() {
            alertText = ""
            let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
                let dismissed = MainActor.assumeIsolated {
                    guard let content = NSApp.modalWindow?.contentView else { return false }
                    var views = [content]
                    while let view = views.popLast() {
                        if let field = view as? NSTextField { alertText += field.stringValue }
                        views += view.subviews
                    }
                    NSApp.stopModal(withCode: .alertSecondButtonReturn)
                    return true
                }
                if dismissed { timer.invalidate() }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
        }
        cancelOffer()
        update.checkNow()
        try await waitFor("手动检查未完成") { !update.checking }
        guard update.result == .installable(tag: "v8.0.0", image: earlier), update.phase == .idle,
              await fixture.requests == 0 else { throw Failure("取消提示后不应下载") }

        update.setAutomatic(true)
        try await waitFor("后台检查没有显示可用更新") {
            !update.checking && row.isEnabled && !row.isHidden && row.title.contains("v8.0.0")
        }
        guard update.phase == .idle, await fixture.requests == 0 else { throw Failure("后台检查不应下载") }
        func inspectSidebar(_ state: String) async throws {
            guard let host = window.contentView else { throw Failure("侧栏窗口缺失") }
            for (appearance, width) in [(NSAppearance.Name.aqua, 890.0), (.darkAqua, 720.0)] {
                window.appearance = NSAppearance(named: appearance)
                window.setContentSize(.init(width: width, height: 640))
                try await Task.sleep(for: .milliseconds(250))
                host.layoutSubtreeIfNeeded()
                guard host.bounds.width <= width + 1 else { throw Failure("更新界面超出窗口") }
                if let folder = ProcessInfo.processInfo.environment["WAYLINE_UPDATE_PREVIEW"],
                   let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let language = Bundle.main.preferredLocalizations.first ?? "unknown"
                    try rep.representation(using: .png, properties: [:])?.write(
                        to: URL(fileURLWithPath: folder).appendingPathComponent("update-\(state)-\(language)-\(Int(width)).png"))
                }
            }
        }
        try await inspectSidebar("available")
        try await clickFooter(60)
        guard selections == [.settings], update.phase == .idle else { throw Failure("设置区域误触更新") }
        await fixture.publish(ReleaseInfo(.installable(tag: "v9.0.0", image: image)))
        try await clickFooter(147)
        try await waitFor("下载进度没有同步到菜单") {
            update.phase == .downloading(64) && row.title == update.status && !row.isHidden
        }
        guard row.title.contains("64%"), !row.isEnabled else { throw Failure("下载行百分比或可用状态有误") }
        try await inspectSidebar("download")
        update.setAutomatic(false)
        guard update.phase == .downloading(64) else { throw Failure("关闭自动检查中断了用户下载") }
        try await clickFooter(147)
        try await waitFor("取消后未恢复更新入口") { update.phase == .idle && row.isEnabled && row.title.contains("v9.0.0") }
        await fixture.finish()
        update.activate()
        try await waitFor("下载失败没有可重试状态") { update.phase == .failed && row.isEnabled }
        update.activate()
        try await waitFor("验证完成后未等待手动重启") { update.phase == .ready && row.title == update.status && row.isEnabled }
        try await inspectSidebar("ready")
        cancelOffer()
        try await clickFooter(147)
        try await waitFor("侧栏安装按钮未弹出重启确认") { alertText.contains("v9.0.0") }
        guard selections == [.settings], update.showsInstallAction else { throw Failure("侧栏更新误触设置或丢失安装入口") }
        let latest = image.replacingOccurrences(of: "9.0.0", with: "10.0.0")
        await fixture.publish(ReleaseInfo(.installable(tag: "v10.0.0", image: latest)))
        update.setAutomatic(true)
        try await waitFor("已下载时没有继续检查") { !update.checking && !update.showsInstallAction && row.title.contains("v10.0.0") }
        cancelOffer()
        update.activate()
        try await waitFor("复查新版未完成") { !update.checking }
        guard alertText.contains("v10.0.0"), update.phase == .ready, update.tag == "v9.0.0" else { throw Failure("取消新版后丢失原缓存") }
        await fixture.publish(ReleaseInfo(.failed))
        cancelOffer()
        update.activate()
        try await waitFor("离线复查未完成") { !update.checking }
        guard alertText.contains("v9.0.0"), alertText.contains(String(localized: "无法确认最新版本。仍要安装已下载的版本吗？", table: "Settings")),
              update.phase == .ready else { throw Failure("离线应提示确认安装缓存版本") }
        let restored = SoftwareUpdate(cache: cache, defaults: defaults, version: "1.0.0")
        guard await fixture.requests == 3, restored.phase == .ready, restored.automatic else {
            throw Failure("跨启动状态或重试次数有误")
        }
        let upgraded = SoftwareUpdate(cache: cache, defaults: defaults, version: "9.0.0")
        guard upgraded.phase == .idle, !FileManager.default.fileExists(atPath: cache.path) else {
            throw Failure("更新成功后没有清理旧包")
        }
    }
}

private extension WaylineMenu {
    func updateTestRow() -> NSMenuItem? {
        menuNeedsUpdate(menu)
        guard let updateRow, let settings = menu.item(withTitle: String(localized: "设置…")),
              menu.index(of: updateRow) == menu.index(of: settings) + 1 else { return nil }
        return updateRow
    }
}
