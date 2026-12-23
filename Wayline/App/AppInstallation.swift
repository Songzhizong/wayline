import AppKit
import Foundation
import Observation
import UserNotifications
import WaylineApplication
import WaylineSystemProxy

@MainActor @Observable
final class AppInstallation {
    private(set) var authorizing = false
    var servicePrepared: Bool { !preview && ServiceFiles.installation(owner: getuid()) != nil }
    var canRefreshService: Bool { !preview && !removed && !busy && watched?.isOriginal == true }

    private(set) var resumeSystemOnExit = false
    var resumeUpdatedSystem: Bool {
        guard !preview, !presenting, let id = ServiceFiles.installation(owner: getuid()) else { return false }
        return CommandLine.arguments.suffix(2).elementsEqual(["-WaylineResumeSystem", id.uuidString])
    }

    let preview: Bool
    private let record: SetupRecord?
    private let root: URL?
    var presenting: Bool
    private(set) var mode: SetupMode
    private(set) var busy = false
    private(set) var removed = false
    private(set) var notifications = false
    var message: String?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var approval: Task<Void, Never>?

    @ObservationIgnored private var watched: InstalledFile?

    static func live(_ root: URL) -> AppInstallation? {
        #if DEBUG
        return nil
        #else
        guard Bundle.main.bundlePath == HelperIdentity.app else { return nil }
        return AppInstallation(preview: false, root: root,
                               installation: InstalledFile(path: HelperIdentity.app).installationID)
        #endif
    }

    init(preview: Bool, root: URL? = nil, installation: UUID? = nil) {
        self.preview = preview
        self.root = root
        let setup = root.flatMap { dir in installation.map { SetupRecord(root: dir, installation: $0) } }
        record = setup
        mode = setup?.completed ?? .system
        presenting = setup?.completed == nil
        notifications = !preview && UserDefaults.standard.bool(forKey: "Wayline.networkAlerts")
    }

    func remember(_ selection: SetupMode) throws {
        try record?.finish(selection)
        stopApprovalWatch()
        mode = selection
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
                await stop(session)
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

    private func stopApprovalWatch() {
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

    func notifyFailure() {
        guard notifications, !preview, !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "请检查 Wayline 网络状态", table: "Settings")
        content.body = String(localized: "系统代理或本地监听未通过检查，请打开 Wayline 查看。", table: "Settings")
        let request = UNNotificationRequest(identifier: "network-status", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    private func stop(_ session: AppSession) async {
        session.overview.settings.cancelPortCheck()
        let power = session.overview.power
        await power.waitUntilStopped()
        power.stop()
        await power.waitUntilStopped()
        await session.overview.local?.capture?.stop()
    }

    func maintain(_ session: AppSession, uninstall: Bool, deleteData: Bool, reviewBackground: Bool = false, update: PreparedUpdate? = nil) async {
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
                reusableService = try await Task.detached { try ServiceFiles.reusableInstallation(for: verified) }.value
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
            let wasCapturing = session.overview.power.capturing && !session.overview.power.stopping
            try await InstallationCleanup.perform {
                await self.stop(session)
                guard !capture.uncertain, session.overview.power.phase == .stopped else { throw HelperFailure.recovery }
            } unregister: {
                guard reusableService == nil else { return }
                stage = String(localized: "注销系统代理服务", table: "Settings")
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
            if let candidate {
                stage = String(localized: "安装新版 Wayline", table: "Settings")
                guard watched?.isOriginal == true, !session.hasChanges else { throw HelperFailure.changed }
                if let reusableService {
                    guard try ServiceFiles.reusableInstallation(for: candidate) == reusableService else { throw HelperFailure.changed }
                }
                let resume = wasCapturing ? reusableService : nil
                let completed = record?.completed
                try OnlineUpdate.replace(Bundle.main.bundleURL, with: candidate, resumeSystem: resume)
                if reusableService != nil, let completed {
                    let next = InstalledFile(path: Bundle.main.bundlePath).installationID
                    try? SetupRecord(root: root, installation: next).finish(completed)
                }
                resumeSystemOnExit = resume != nil
                monitor?.cancel()
            }
            busy = false
            if uninstall {
                if reviewBackground { session.startup.openLoginItems() }
                await exitAfterDismissal()
            } else { ApplicationExit.requestExit() }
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
