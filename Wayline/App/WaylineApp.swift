import WaylineSystemProxy
import SwiftUI
import Security
import UserNotifications
import WaylineDomain
import WaylineApplication
import WaylinePersistence

@MainActor
final class AppSession {
    let dns: DNSModel
    let traffic: TrafficMonitor
    var analysis: AnalysisNavigation { traffic.analysis }
    let logs: LogJournal
    var logOperation = UUID()
    let navigation = SettingsNavigation()
    let softwareUpdate: SoftwareUpdate
    let maintenance: MaintenanceFiles?
    let startup: StartupPreferences
    let language: LanguagePreferences
    let installation: AppInstallation?
    let dock: DockPreferences
    let panel: MacPanel
    private let addresses: any LANAddressProviding
    private let makeDrafts: () -> SettingsDrafts
    private var existingDrafts: SettingsDrafts?
    lazy var lanNetworks = LANNetworks(provider: addresses)
    lazy var feedback = SettingsFeedback(drafts: drafts, navigation: navigation)
    var hasChanges: Bool { existingDrafts?.changed.isEmpty == false }
    var drafts: SettingsDrafts {
        if let existingDrafts { return existingDrafts }
        let editors = makeDrafts()
        existingDrafts = editors
        return editors
    }
    var kernelEditor: KernelEditor { drafts.kernel }
    var captureEditor: CaptureEditor { drafts.capture }
    var proxyEditor: ProxyEditor { drafts.proxy }
    let overview: OverviewModel
    let subscriptions: SubscriptionStore

    let menuStatus: MenuBarStatus
    private var networkObserver: MacProxyObserver?
    private var wakeTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?

    // Quit, update and removal must withdraw both recovery requests before
    // waiting on DNS, updates or any in-flight launch.
    func stopNetworking() async -> SessionState.ProxyState {
        overview.serviceAccess?.cancel()
        overview.settings.cancelPortCheck()
        dns.suspendRecovery()
        let power = overview.power
        await power.waitUntilStopped()
        let previous = overview.settings.proxyStateAtExit
        overview.settings.cancelDeferredStartup()
        if power.localRuntime { power.stop() }
        await dns.stop()
        await power.waitUntilStopped()
        await overview.local?.capture?.stop()
        return previous
    }

    var networkReleased: Bool {
        !dns.releaseUnconfirmed && overview.local?.capture?.uncertain != true &&
            overview.local?.capture?.hasLease != true && (!overview.power.localRuntime || overview.power.phase == .stopped)
    }

    init(environment: AppEnvironment) {
        language = environment.makeLanguage()
        installation = environment.installation
        softwareUpdate = environment.makeSoftwareUpdate(environment.installation?.preview == false)
        maintenance = environment.maintenance
        traffic = TrafficMonitor(history: environment.history, runtime: environment.runtime)
        logs = LogJournal(repository: environment.maintenance)
        let settings = SettingsStore(repository: environment.settingsRepository, checker: environment.portChecker,
                                     services: environment.networkServices)
        dock = DockPreferences(store: settings, apply: environment.showDockIcon)
        subscriptions = environment.makeSubscriptions()
        panel = MacPanel(dock: dock, navigation: navigation, subscriptions: subscriptions)
        navigation.openPanel = { [weak panel] in panel?.present() }
        logs.record(.launched, preferences: settings.settings.advanced)
        settings.logEvent = { [weak logs, weak settings] event in
            guard let settings else { return }
            logs?.record(event, preferences: settings.settings.advanced)
        }
        let power = environment.makePowerSession()
        addresses = environment.lanAddresses
        makeDrafts = { [services = environment.networkServices, interfaces = environment.interfaceNames] in
            SettingsDrafts(store: settings, services: services, interfaces: interfaces)
        }
        overview = OverviewModel(core: environment.core, data: environment.dashboard, nodes: NodesViewModel(service: environment.service, initialDelays: environment.sampleDelays),
                                 connections: environment.connectionStore { [weak logs, weak settings] row in
                                     guard let settings else { return }
                                     logs?.recordMockConnection(row, preferences: settings.settings.advanced)
                                 },
                                 power: power, settings: settings, ruleApplications: environment.ruleApplications)
        dns = DNSModel(environment, overview: overview)
        overview.installation = installation
        overview.exitIP.fetch = environment.inspectExit
        overview.geography = environment.countryDatabase.map(GeographyModel.init)
        overview.geography?.observe(settings)
        overview.personal.lookup = environment.lookupCountries
        overview.personal.configure(environment.personalFiles, sources: subscriptions, preview: environment.previewLibrary)
        if let engine = environment.runtime {
            let local = LocalProxy(engine, overview, subscriptions, logs, capture: environment.capture)
            local.traffic = traffic
            overview.local = local
            if let bridge = environment.tunBridge {
                local.connectTUN(bridge, dns: dns)
                if let files = environment.personalFiles {
                    overview.serviceLibrary = ServiceLibraryModel(files: files, bridge: bridge, model: overview)
                }
            }
            let makeMeasurement = environment.makeMeasurement
            overview.nodes.prepareChains = { [weak local] nodes, test, drafts in
                guard let local else { throw CancellationError() }
                return try await local.measurement(nodes, test: test, drafts: drafts, make: makeMeasurement)
            }
            overview.nodes.prepare = { [weak local] nodes, test in
                guard let local else { throw CancellationError() }
                return try await local.measurement(nodes, test: test, make: makeMeasurement)
            }
        }
        overview.connect(subscriptions)
        startup = StartupPreferences(store: settings, service: environment.makeLoginItem(), power: power,
                                     timing: installation?.startupTiming ?? .immediate)
        menuStatus = MenuBarStatus(model: overview)
        softwareUpdate.attach(self)
        connectLogs()
        installation?.observe(self)
        dns.restoreIfNeeded()
        if let capture = environment.capture {
            overview.serviceAccess = ServiceAccess(session: self, capture: capture)
            overview.exitIP.readNetworkPath = environment.exitPath
            if let state = try? MacDNS.current() { dns.observeNetwork(state) }
            networkObserver = MacProxyObserver(dnsChanged: { [weak self] in
                Task { @MainActor in await self?.overview.local?.tunDNSChanged() }
            }) { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.existingDrafts?.capture.system.refresh()
                    let network = self.overview.exitIP.network
                    self.overview.exitIP.invalidatePath(onlyIfChanged: true)
                    if let state = try? MacDNS.current() {
                        self.dns.observeNetwork(state, pathChanged: network != self.overview.exitIP.network)
                    } else if network != self.overview.exitIP.network {
                        self.overview.local?.networkChanged()
                    }
                    await capture.verify()
                }
            }
            wakeTask = Task { [weak self] in
                for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
                    guard self != nil else { return }
                    self?.existingDrafts?.capture.system.refresh()
                    await capture.verify()
                }
            }
        }
        if let installation, !installation.preview {
            subscriptions.notify = { [weak installation] item, reminder in
                await installation?.sendReminder(item, reminder) ?? false
            }
        }
        updateTask = Task { [weak subscriptions, weak logs, weak softwareUpdate] in
            while !Task.isCancelled, subscriptions != nil {
                softwareUpdate?.checkIfDue()
                logs?.disk?.checkRetention()
                subscriptions?.refreshDue(at: .now)
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func quitWarning(reason: AEEventID?) -> String? {
        guard overview.settings.settings.general.confirmQuit, installation?.proxyStateBeforeUpdate == nil else { return nil }
        // The system sends a quit Apple event when ending the login session.
        if let reason, [kAEQuitAll, kAEShutDown, kAERestart, kAEReallyLogOut, kAELogOut].contains(reason) { return nil }
        let power = overview.power
        switch (power.capturing || power.retainingLocal, dns.running) {
        case (true, true): return String(localized: "退出将停止代理服务和 DNS 保护，可能中断现有连接。", table: "Settings")
        case (true, false): return String(localized: "退出将停止代理服务，可能中断现有连接。", table: "Settings")
        case (false, true): return String(localized: "退出将停止独立 DNS 保护。", table: "Settings")
        case (false, false): return nil
        }
    }

    func pauseUpdates() { updateTask?.cancel() }

    deinit {
        updateTask?.cancel()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        notification.request.identifier.hasPrefix("subscription-") ? [.banner, .sound] : []
    }

    weak var session: AppSession?
    private var confirming = false
    var launchSilently = false
    private var menu: WaylineMenu?

    func applicationWillFinishLaunching(_ notification: Notification) {
        session?.dock.windowChanged(open: !launchSilently)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if session?.installation?.preview == false { UNUserNotificationCenter.current().delegate = self }
        if let session { menu = WaylineMenu(session: session) }
        if !launchSilently { NSApp.activate(ignoringOtherApps: true) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !confirming else { return .terminateCancel }
        guard let session else { return .terminateNow }
        if session.installation?.busy == true { return .terminateCancel }
        if session.installation?.removed == true { return .terminateNow }
        let reason = NSAppleEventManager.shared().currentAppleEvent?.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.typeCodeValue
        let warning = session.quitWarning(reason: reason)
        let changes = session.hasChanges
        guard changes || warning != nil else { return finish(sender, session) }
        confirming = true

        sender.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        if changes {
            alert.messageText = String(localized: "退出 Wayline 前要保存更改吗？")
            let names = session.drafts.changed.map(\.localizedTitle).formatted(.list(type: .and))
            alert.informativeText = String(localized: "\(names)有未保存的更改。如果不保存，这些更改将会丢失。")
            alert.addButton(withTitle: String(localized: "保存并退出"))
        } else {
            alert.messageText = String(localized: "确定退出 Wayline 吗？", table: "Settings")
            alert.addButton(withTitle: String(localized: "退出"))
        }
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\u{1b}"
        if changes { alert.addButton(withTitle: String(localized: "不保存")).hasDestructiveAction = true }
        if let warning {
            let hint = changes ? alert.informativeText : String(localized: "只想关闭窗口？请按 ⌘W，Wayline 会继续在后台运行。", table: "Settings")
            alert.informativeText = warning + "\n\n" + hint
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = String(localized: "不再询问", table: "Settings")
        }
        let response = alert.runModal()
        let suppress = warning != nil && alert.suppressionButton?.state == .on
        func proceed() -> NSApplication.TerminateReply {
            if suppress { session.overview.settings.update { $0.general.confirmQuit = false } }
            return finish(sender, session)
        }
        switch response {
        case .alertFirstButtonReturn:
            guard changes else { return proceed() }
            Task { @MainActor in
                let approved = await session.feedback.saveAll(exiting: true)
                confirming = false
                if approved, proceed() == .terminateLater { return }
                sender.reply(toApplicationShouldTerminate: approved)
            }
            return .terminateLater
        case .alertThirdButtonReturn:
            confirming = false
            session.drafts.discard()
            return proceed()
        default:
            confirming = false
            return .terminateCancel
        }
    }

    private func finish(_ sender: NSApplication, _ session: AppSession) -> NSApplication.TerminateReply {
        confirming = true
        // Do not let a pending setup completion start the proxy while quitting.
        session.installation?.presenting = false
        Task {
            let previous = await session.stopNetworking()
            await session.softwareUpdate.stop()
            if session.networkReleased {
                session.overview.settings.recordNormalExit(session.installation?.proxyStateBeforeUpdate ?? previous)
            }
            await session.traffic.stop()
            session.log(.terminated)
            if let disk = session.logs.disk, !(await disk.finish()) {
                NSLog(String(localized: "Wayline 应用日志退出写入超时，部分事件可能未保存"))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let session else { return true }
        session.panel.presentFromMenu()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

// Run the signed maintenance command without creating a window, app session
// or a second proxy instance while the old GUI is finishing an online update.
@main
enum WaylineEntry {
    @MainActor static func main() {
        #if !DEBUG
        if CommandLine.arguments.dropFirst().first == UpdateLaunch.syncKey {
            guard CommandLine.arguments.count == 3, let id = UUID(uuidString: CommandLine.arguments[2]) else { exit(64) }
            Task.detached {
                do {
                    try await HelperClient.synchronizeCore(installation: id)
                    exit(EXIT_SUCCESS)
                } catch { exit(EXIT_FAILURE) }
            }
            dispatchMain()
        }
        #endif
        WaylineApp.main()
    }
}

struct WaylineApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    private let session: AppSession
    private let initialPage: Destination

    init() {
        #if !DEBUG
        if Bundle.main.bundlePath != HelperIdentity.app {
            let alert = NSAlert()
            alert.messageText = String(localized: "请先将 Wayline 拖到“应用程序”")
            alert.informativeText = String(localized: "在磁盘映像中将 Wayline 拖到 Applications 文件夹，然后从“应用程序”打开 Wayline。")
            alert.addButton(withTitle: String(localized: "退出"))
            alert.runModal()
            exit(EXIT_SUCCESS)
        }
        #endif
        #if DEBUG
        if CommandLine.arguments.dropFirst() == ["-ProfileTUN"] {
            Task { @MainActor in await AppEnvironment.verifyProfileTUN() }
            dispatchMain()
        }
        if CommandLine.arguments.dropFirst() == ["-SingleTargetTUN"] || CommandLine.arguments.dropFirst() == ["-DualTargetTUN"] {
            Task.detached { await AppEnvironment.verifySingleTarget() }
            dispatchMain()
        }
        if CommandLine.arguments.contains("-SetupPreview") {
            var environment = AppEnvironment.subscriptionPreview(0)
            environment.installation = AppInstallation(preview: true)
            session = AppSession(environment: environment)
            initialPage = .overview
            delegate.session = session
            delegate.launchSilently = false
            return
        }
        if CommandLine.arguments.contains("-RuntimePreview") {
            session = AppSession(environment: .localTest)
            initialPage = CommandLine.arguments.contains("-OpenProxies") ? .proxies : .overview
            delegate.session = session
            delegate.launchSilently = false
            return
        }
        #endif
        if let count = UserDefaults.standard.object(forKey: "MockSubscriptionCount") as? String,
           let number = Int(count), (0...3).contains(number) {
            session = AppSession(environment: .subscriptionPreview(number))
            if CommandLine.arguments.contains("-OpenAnalysis") {
                initialPage = .analysis
                #if DEBUG
                if let tab = AnalysisTab.allCases.first(where: { CommandLine.arguments.contains("-Analysis" + String(describing: $0).capitalized) }) {
                    session.analysis.query.field = tab.field
                    session.analysis.query.detail = tab == .apps ? .target : tab == .services ? .site : .app
                }
                if !CommandLine.arguments.contains("-AnalysisEmpty") {
                    Task { [monitor = session.traffic] in
                        try await monitor.history.previewAnalytics()
                        await monitor.refresh()
                    }
                }
                #endif
            } else if CommandLine.arguments.contains("-OpenLogs") {
                session.previewLogs()
                initialPage = .logs
            } else if CommandLine.arguments.contains("-OpenDNS") {
                initialPage = .dns
            } else if CommandLine.arguments.contains("-OpenRules") {
                initialPage = .rules
            } else if CommandLine.arguments.contains("-OpenConnections") {
                initialPage = .connections
                session.overview.capture = .tun
                session.overview.togglePower()
            } else {
                initialPage = CommandLine.arguments.contains("-OpenProxies") ? .proxies : .subscriptions
            }
        } else {
            Self.prepareStorage()
            session = AppSession(environment: .live)
            initialPage = CommandLine.arguments.contains("-OpenSubscriptions") ? .subscriptions :
                (session.overview.settings.loadError == nil ? .overview : .settings)
        }
        delegate.session = session
        delegate.launchSilently = launchSilently
    }

    private static func prepareStorage() {
        let paths = AppPaths.current
        while true {
            do {
                try StorageMigration.prepare(root: paths.root) { suffix, id in
                    let query: [CFString: Any] = [
                        kSecClass: kSecClassGenericPassword, kSecAttrService: paths.legacyService + suffix,
                        kSecAttrAccount: id.uuidString, kSecReturnData: true
                    ]
                    var result: CFTypeRef?
                    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                          let bytes = result as? Data else { throw CocoaError(.fileReadNoPermission) }
                    return bytes
                }
                return
            } catch {
                let alert = NSAlert()
                alert.messageText = String(localized: "无法准备本地数据")
                alert.informativeText = String(localized: "原有数据已保留。请检查数据目录权限和旧版数据的访问授权，关闭其他 Wayline 实例后重试。")
                alert.addButton(withTitle: String(localized: "重试"))
                alert.addButton(withTitle: String(localized: "退出")).keyEquivalent = "\u{1b}"
                if alert.runModal() != .alertFirstButtonReturn { exit(EXIT_FAILURE) }
            }
        }
    }

    private var compactPreview: Bool {
        #if DEBUG
        session.overview.local == nil && CommandLine.arguments.contains("-PreviewServiceLibrary")
        #else
        false
        #endif
    }

    private var launchSilently: Bool {
        session.installation?.presenting != true && session.startup.silentLaunch && initialPage == .overview
    }

    var body: some Scene {
        Window("Wayline", id: "main") {
            MainWindow(session: session, initialPage: initialPage)
                .waylineAppearance(session.menuStatus.appearance)
        }
        // WaylinePageHeader supplies the title. Keep the full 52 pt native toolbar.
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultLaunchBehavior(launchSilently ? .suppressed : .presented)
        .restorationBehavior(launchSilently ? .disabled : .automatic)
        .defaultSize(width: compactPreview ? 900 : 1140, height: compactPreview ? 560 : 740)
        .onChange(of: session.navigation.reopen, initial: true) { _, requested in
            guard requested else { return }
            session.navigation.reopen = false
            session.panel.present { openWindow(id: "main") }
        }
        .commands {
            AboutCommands(navigation: session.navigation, panel: session.panel)
            GlobalSearchCommands(session: session)
        }
    }
}
