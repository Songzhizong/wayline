
// Compiled with the native menu to verify the status row in place.
private extension MenuSessionTests {
    actor TransferFixture {
        var requests = 0
        var proceed = false

        func fetch(_ directory: URL, progress: @Sendable (Int?) -> Void) async throws {
            requests += 1
            progress(64)
            while !proceed { try await Task.sleep(for: .milliseconds(10)) }
            if requests == 2 { throw URLError(.networkConnectionLost) }
            try Data("fixture".utf8).write(to: directory.appending(path: "Update.dmg"))
        }

        func finish() { proceed = true }
    }

    static func softwareUpdateChecks() async throws {
        let cache = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = "local.wayline.update-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: cache)
            defaults.removePersistentDomain(forName: suite)
        }
        let fixture = TransferFixture()
        let image = "Wayline-9.0.0-1-" + WaylineReleases.chip + ".dmg"
        let update = SoftwareUpdate(check: { _ in ReleaseInfo(.installable(tag: "v9.0.0", image: image)) },
                                    cache: cache, defaults: defaults, version: "1.0.0",
                                    fetch: { _, _, directory, progress in try await fixture.fetch(directory, progress: progress) },
                                    verify: { _, _, disk, _ in
                                        guard try Data(contentsOf: disk) == Data("fixture".utf8) else { throw Failure("安装包内容有误") }
                                        return disk
                                    })
        var environment = AppEnvironment.preview
        environment.makeSoftwareUpdate = { _ in update }
        let session = AppSession(environment: environment)
        let bar = WaylineMenu(session: session)
        guard let row = bar.updateTestRow(), row.isHidden, update.status == nil, !update.automatic else { throw Failure("空闲状态或菜单位置有误") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 890, height: 640),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: HStack {
            MainSidebar(updates: update, selection: .constant(.settings)).frame(width: 176)
            AboutSettingsView(session: session)
        }.waylineTheme(.standard))
        window.orderBack(nil)
        func cancelOffer() {
            let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
                let dismissed = MainActor.assumeIsolated {
                    guard NSApp.modalWindow != nil else { return false }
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
        guard update.result == .installable(tag: "v9.0.0", image: image), update.phase == .idle,
              await fixture.requests == 0 else { throw Failure("取消提示后不应下载") }

        update.setAutomatic(true)
        try await waitFor("下载进度没有同步到菜单") {
            update.phase == .downloading(64) && row.title == update.status && !row.isHidden
        }
        guard row.title.contains("64%"), !row.isEnabled else { throw Failure("下载行百分比或可用状态有误") }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        update.setAutomatic(false)
        try await waitFor("取消后菜单行没有隐藏") { update.phase == .idle && row.isHidden }
        await fixture.finish()
        update.download()
        try await waitFor("下载失败没有可重试状态") { update.phase == .failed && row.isEnabled }
        update.activate()
        try await waitFor("验证完成后未等待手动重启") { update.phase == .ready && row.title == update.status && row.isEnabled }
        let restored = SoftwareUpdate(cache: cache, defaults: defaults, version: "1.0.0")
        guard await fixture.requests == 3, restored.phase == .ready, !restored.automatic else {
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
