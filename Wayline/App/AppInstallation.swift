import AppKit
import Foundation
import Observation
import UserNotifications
import WaylineApplication
import WaylineDomain
import WaylineSystemProxy

@MainActor @Observable
final class AppInstallation {
    private(set) var authorizing = false
    var servicePrepared: Bool { !preview && ServiceFiles.installation(owner: getuid()) != nil }
    var canRefreshService: Bool { !preview && !removed && !busy && watched?.isOriginal == true }

    private(set) var proxyStateBeforeUpdate: SessionState.ProxyState?

    let preview: Bool
    private let record: SetupRecord?
    private let root: URL?
    var presenting: Bool
    let firstLaunch: Bool
    private(set) var reauthorizing: Bool
    var startupTiming: SettingsStore.StartupTiming {
        guard presenting else { return .immediate }
        return reauthorizing ? .afterAuthorization : .disabled
    }
    private(set) var mode: SetupMode
    private(set) var busy = false
    private(set) var removed = false
    private(set) var notifications = false
    var message: String?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var approval: Task<Void, Never>?

    @ObservationIgnored private var watched: InstalledFile?

    static func live(_ root: URL, helper: HelperClient) -> AppInstallation? {
        #if DEBUG
        return nil
        #else
        guard Bundle.main.bundlePath == HelperIdentity.app else { return nil }
        let current = InstalledFile(path: HelperIdentity.app).installationID
        let installation = AppInstallation(preview: false, root: root, installation: current)
        installation.checkLaunchService(helper.registration, arguments: CommandLine.arguments)
        return installation
        #endif
    }

    func checkLaunchService(_ registration: ServiceRegistration, arguments: [String]) {
        guard !presenting else { return }
        let installed: UUID?
        switch registration {
        case .eligible(let id), .pending(let id), .unconfirmed(let id): installed = id
        case .absent, .incomplete: installed = nil
        }
        if !UpdateLaunch.matchesService(arguments, installed: installed) {
            // A different, already installed service must not silently inherit the prior lease.
            presenting = true
            reauthorizing = installed == nil
        } else {
            let pinned = UpdateLaunch.pinsService(arguments)
            switch registration {
            case .pending where mode == .system || pinned, .unconfirmed where pinned:
                presenting = true
                reauthorizing = true
            default: break
            }
        }
    }

    init(preview: Bool, root: URL? = nil, installation: UUID? = nil) {
        self.preview = preview
        self.root = root
        let setup = root.flatMap { dir in installation.map { SetupRecord(root: dir, installation: $0) } }
        record = setup
        let completed = setup?.completed
        mode = completed ?? .system
        presenting = completed == nil
        let reauthorize = completed == nil && setup?.requiresReauthorization == true
        reauthorizing = reauthorize
        firstLaunch = completed == nil && !reauthorize
        notifications = !preview && UserDefaults.standard.bool(forKey: "Wayline.networkAlerts")
    }

    func remember(_ selection: SetupMode) throws {
        try record?.finish(selection)
        stopApprovalWatch()
        mode = selection
    }

    func finishSetup(_ selection: SetupMode, in session: AppSession, preferred: CaptureMode? = nil) throws {
        guard presenting else { return }
        // Only the simulated setup preview has neither a runtime nor a service.
        if selection == .system && !(preview && session.overview.local == nil) {
            guard let capture = session.overview.local?.capture, capture.connected, !capture.uncertain,
                  !capture.needsApproval, !capture.managing else { return }
        }
        // The guide starts the requested mode after dismissal so startup alerts can be presented.
        try session.overview.saveSetupPreference(selection, preferred: preferred)
        presenting = false
        reauthorizing = false
        if selection == .system { session.overview.settings.completeAuthorization() }
        else { session.overview.settings.cancelDeferredStartup() }
        if selection == .system || session.dns.settings.scope == "core" { session.dns.restoreIfNeeded() }
    }

    // A user can install the service later or turn on capture directly from the menu.
    func verifiedSystemService() {
        guard !presenting, mode == .local else { return }
        do { try remember(.system) }
        catch { message = String(localized: "无法保存设置，请检查应用数据目录权限。", table: "Settings") }
    }

    func observe(_ session: AppSession) {
        guard !preview, let executable = Bundle.main.executablePath else { return }
        watched = InstalledFile(path: executable)
        session.overview.local?.capture?.notify = { [weak self] in self?.notifyFailure() }
        monitor = Task { [weak self, weak session] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, let session, !Task.isCancelled else { return }
                guard !busy, !removed, watched?.isOriginal == false else { continue }
                // Finder may have moved the bundle. Only release this session.
                // Do not remove any files at the original path.
                busy = true
                stopApprovalWatch()
                _ = await stop(session)
                // Moving the GUI does not confer permission to remove a system
                // daemon. Its lease still protects a client that exits abruptly.
                busy = false
                ApplicationExit.requestExit()
                return
            }
        }
    }

    func manageService(_ action: SystemCapture.Action, in session: AppSession) async {
        guard !preview, !busy, !removed, watched?.isOriginal == true,
              let capture = session.overview.local?.capture, !capture.managing else { return }
        message = nil
        stopApprovalWatch()
        busy = true
        authorizing = !servicePrepared || action == .activate || action == .reinstall
        defer { busy = false; authorizing = false }
        await capture.manage(action)
        if capture.needsApproval { openApproval(session) }
    }

    func exitAfterDismissal() async {
        guard await ApplicationExit.waitForDismissal() else {
            message = removed ? String(localized: "卸载完成。请关闭对话框后退出 Wayline。", table: "Settings") : String(localized: "请关闭当前对话框，再退出 Wayline 并从“应用程序”重新打开。", table: "Settings")
            return
        }
        ApplicationExit.requestExit()
    }

    func stopApprovalWatch() {
        approval?.cancel()
        approval = nil
    }

    func openApproval(_ session: AppSession) {
        guard !preview else { return }
        session.startup.openLoginItems()
        awaitApprovalIfNeeded(session)
    }

    // Only observe the public status of this installation. No authorization,
    // registration, command line tools or service repair from this task.
    func awaitApprovalIfNeeded(_ session: AppSession) {
        guard approval == nil, servicePrepared, !removed,
              let capture = session.overview.local?.capture, capture.needsApproval else { return }
        approval = Task { [weak self, weak capture] in
            defer { if !Task.isCancelled { self?.approval = nil } }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, let capture, canRefreshService, capture.needsApproval else { return }
                await capture.refreshApproval()
                if !capture.needsApproval { return }
            }
        }
    }

    func refreshOnActivation(_ session: AppSession) async {
        guard canRefreshService, let capture = session.overview.local?.capture else { return }
        await capture.refreshApproval()
        if presenting && capture.needsApproval { awaitApprovalIfNeeded(session) }
    }

    func setNotifications(_ enabled: Bool) async {
        guard !preview else { return }
        if enabled {
            guard (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true else {
                message = String(localized: "通知未获允许。可在系统设置的“通知”中为 Wayline 开启提醒。", table: "Settings")
                return
            }
        }
        notifications = enabled
        UserDefaults.standard.set(enabled, forKey: "Wayline.networkAlerts")
    }

    func allowSubscriptionReminders() async -> Bool {
        guard !preview else { return true }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
    }

    func sendReminder(_ item: Subscription, _ reminder: Subscription.Reminder) async -> Bool {
        guard !preview, !removed else { return false }
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return false }
        let content = UNMutableNotificationContent()
        content.title = safeSourceName(item.name) ? item.name : String(localized: "订阅提醒", table: "Subscriptions")
        content.sound = .default
        let kind: String
        switch reminder {
        case .usage(let percent):
            kind = "usage"
            content.body = String(localized: "订阅流量已用至少 \(percent)%。", table: "Subscriptions")
        case .expiry(let date, _):
            kind = "expiry"
            content.body = date <= .now ? String(localized: "订阅已到期。", table: "Subscriptions") :
                String(localized: "订阅将于 \(date.formatted(date: .abbreviated, time: .shortened)) 到期。", table: "Subscriptions")
        }
        do {
            let id = "subscription-" + item.id.uuidString + "-" + kind
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            return true
        } catch { return false }
    }

    func notifyFailure() {
        guard notifications, !preview, !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "请检查 Wayline 网络状态", table: "Settings")
        content.body = String(localized: "系统代理或本地监听未通过检查，请打开 Wayline 查看。", table: "Settings")
        let request = UNNotificationRequest(identifier: "network-status", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    private func stop(_ session: AppSession) async -> SessionState.ProxyState {
        session.overview.settings.cancelPortCheck()
        await session.dns.stop()
        let power = session.overview.power
        await power.waitUntilStopped()
        let previous = session.overview.settings.proxyStateAtExit
        power.stop()
        await power.waitUntilStopped()
        await session.overview.local?.capture?.stop()
        return previous
    }

    func maintain(_ session: AppSession, uninstall: Bool, deleteData: Bool, update: PreparedUpdate? = nil) async {
        guard !busy, !removed, !preview, let capture = session.overview.local?.capture, !capture.managing,
              let root else { return }
        guard !session.hasChanges else { message = String(localized: "请先保存或放弃未保存的设置。", table: "Settings"); return }
        busy = true
        message = nil
        stopApprovalWatch()
        defer { busy = false }
        var staging: URL?
        var candidate: URL?
        var reusableService: UUID?
        defer {
            if let staging { try? FileManager.default.removeItem(at: staging) }
        }
        if let update {
            do {
                guard FileManager.default.isWritableFile(atPath: Bundle.main.bundleURL.deletingLastPathComponent().path) else {
                    message = String(localized: "请从发布页下载安装包，并在访达中替换 Wayline。", table: "Settings")
                    return
                }
                let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                            appropriateFor: Bundle.main.bundleURL, create: true)
                staging = directory
                let verified: URL
                do {
                    verified = try await Task.detached(priority: .utility) {
                        try OnlineUpdate.extract(tag: update.tag, image: update.image, diskImage: update.diskImage, directory: directory)
                    }.value
                } catch {
                    session.softwareUpdate.discardInvalidPackage()
                    throw error
                }
                reusableService = try await Task.detached { try ServiceFiles.reusableInstallation(for: verified)?.id }.value
                candidate = verified
                guard !session.hasChanges else {
                    message = String(localized: "请先保存或放弃未保存的设置。", table: "Settings")
                    return
                }
            } catch {
                message = String(localized: "下载或验证更新失败，请重试或从发布页下载安装。", table: "Settings")
                return
            }
        }
        if !uninstall {
            do {
                guard watched?.isOriginal == true else { throw HelperFailure.installation }
                let requirement = try HelperIdentity.requirement(client: true)
                let app = Bundle.main.bundleURL
                try await Task.detached(priority: .utility) {
                    try UpdateArchive.save(app: app, root: root, requirement: requirement)
                }.value
            } catch {
                message = String(localized: "无法验证或备份当前应用。请检查签名和磁盘空间，原有备份已保留。", table: "Settings")
                return
            }
        }
        if update != nil, session.hasChanges {
            message = String(localized: "请先保存或放弃未保存的设置。", table: "Settings")
            return
        }
        var stage = String(localized: "恢复系统代理", table: "Settings")
        do {
            let hadService = !ServiceFiles.absent
            var previous: SessionState.ProxyState = .stopped
            try await InstallationCleanup.perform {
                previous = await self.stop(session)
                guard !capture.uncertain, session.overview.power.phase == .stopped else { throw HelperFailure.recovery }
            } unregister: {
                guard reusableService == nil else { return }
                stage = String(localized: "注销系统服务", table: "Settings")
                try await capture.unregisterForRemoval()
            } login: {
                guard reusableService == nil else { return }
                stage = String(localized: "确认后台服务已退出", table: "Settings")
                try await RemovalChecks.waitForExit()
                guard ServiceFiles.absent else { throw HelperFailure.incomplete }
                guard uninstall else { return }
                stage = String(localized: "关闭登录启动项", table: "Settings")
                try await session.startup.removeLoginItem()
            } remove: {
                guard uninstall, self.watched?.isOriginal == true else {
                    if uninstall { throw HelperFailure.installation }
                    return
                }
                stage = String(localized: "核对后台服务和登录项", table: "Settings")
                guard ServiceFiles.absent else { throw HelperFailure.incomplete }
                session.startup.refresh()
                guard !session.startup.loginStatus.registered, !session.startup.missingExpectedLoginItem else {
                    throw HelperFailure.service
                }
                stage = String(localized: "移除应用和安装记录", table: "Settings")
                guard Bundle.main.bundlePath == HelperIdentity.app, self.watched?.isOriginal == true else {
                    throw HelperFailure.installation
                }
                try FileManager.default.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil)
                guard Self.bundleMissing, ServiceFiles.absent else { throw HelperFailure.installation }
            }
            if uninstall {
                removed = true
                monitor?.cancel()
                session.pauseUpdates()
                await session.softwareUpdate.stop(discardPackage: true)
                if let disk = session.logs.disk { _ = await disk.finish() }
                UNUserNotificationCenter.current().removeAllDeliveredNotifications()
                UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
                if deleteData {
                    do {
                        try Self.removeUserData(root)
                        UserDefaults.standard.removePersistentDomain(forName: "local.wayline.app")
                    } catch {
                        let alert = NSAlert()
                        alert.messageText = String(localized: "应用已卸载，部分本机数据未清理", table: "Settings")
                        alert.informativeText = String(localized: "请在个人资源库的 Application Support/Wayline 目录中检查残留文件。", table: "Settings")
                        alert.runModal()
                    }
                } else {
                    session.overview.settings.recordNormalExit()
                }
            }
            if !uninstall {
                stage = String(localized: "安装新版 Wayline", table: "Settings")
                try finishUpdate(session, previous: previous, hadService: hadService,
                                 reusableService: reusableService, candidate: candidate)
            }
            busy = false
            if uninstall { await exitAfterDismissal() }
            else { ApplicationExit.requestExit() }
        } catch is CancellationError {
            message = String(localized: "已取消管理员授权，应用和数据已保留。", table: "Settings")
        } catch {
            let reason: String
            if let failure = error as? RemovalChecks.Failure { reason = failure.localizedDescription }
            else if uninstall, error as? HelperFailure == .approval {
                reason = String(localized: "请先在“登录项与扩展”允许 Wayline 完成恢复检查，卸载后再关闭授权。", table: "Settings")
            } else if let retired = error as? RetiredServiceError {
                reason = retired.localizedDescription
            } else { reason = (error as? HelperFailure)?.localizedDescription ?? String(localized: "请检查授权状态后重试。", table: "Settings") }
            message = String(localized: "未能完成“\(stage)”。\(reason) 个人数据已保留。", table: "Settings")
        }
    }

    private func finishUpdate(_ session: AppSession, previous: SessionState.ProxyState, hadService: Bool,
                              reusableService: UUID?, candidate: URL?) throws {
        // The original setup choice can still be local after installing a service later.
        if reusableService == nil, hadService || record?.completed == .system {
            try record?.requireReauthorization()
        }
        if let candidate {
            guard watched?.isOriginal == true, !session.hasChanges else { throw HelperFailure.changed }
            var sync: UpdateLaunch.CoreSync?
            if let reusableService {
                guard let current = try ServiceFiles.reusableInstallation(for: candidate),
                      current.id == reusableService else { throw HelperFailure.changed }
                if current.updateCore {
                    sync = try .init(installation: current.id, appRequirement: HelperIdentity.requirement(client: true))
                }
            }
            try OnlineUpdate.replace(Bundle.main.bundleURL, with: candidate, setup: record,
                                     service: reusableService, sync: sync)
            monitor?.cancel()
        }
        // Manual preparation exits without a staged candidate.
        proxyStateBeforeUpdate = previous
    }

    private static func removeUserData(_ root: URL) throws {
        let base = URL.applicationSupportDirectory
        guard root == base.appending(path: "Wayline"),
              root.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path ==
              base.resolvingSymlinksInPath().standardizedFileURL.path,
              try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              FileManager.default.fileExists(atPath: root.appending(path: "Data/storage-v2").path) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileManager.default.removeItem(at: root)
    }

    private static var bundleMissing: Bool {
        var info = stat()
        return lstat(HelperIdentity.app, &info) != 0 && errno == ENOENT
    }

}

@MainActor enum ApplicationExit {
    static func waitForDismissal() async -> Bool {
        for _ in 0..<100 {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            if NSApp.modalWindow == nil && !NSApp.windows.contains(where: { $0.attachedSheet != nil }) {
                return true
            }
        }
        return false
    }

    // terminateLater spins a modal loop. Exiting inside a main-queue Task can
    // prevent the delegate's asynchronous finish task from ever running.
    static func requestExit() {
        RunLoop.main.perform {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
    }
}
