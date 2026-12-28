import AppKit
import Observation
import WaylineApplication

struct PreparedUpdate: Sendable {
    let tag: String
    let image: String
    let diskImage: URL
}

@MainActor @Observable
final class SoftwareUpdate {
    enum Phase: Equatable {
        case idle, downloading(Int?), verifying, ready, failed, installing
    }

    private(set) var phase = Phase.idle
    private(set) var result: ReleaseCheck?
    private(set) var checking = false
    private(set) var automatic = false
    private(set) var tag = ""
    private var image = ""
    private weak var session: AppSession?
    typealias Fetch = @Sendable (String, String, URL, @escaping @Sendable (Int?) -> Void) async throws -> Void
    typealias Verify = @Sendable (String, String, URL, URL) throws -> URL
    private let fetch: Fetch
    private let verify: Verify
    private let check: @Sendable (String) async -> ReleaseInfo
    private var notes: String?
    private let version: String
    private let cache: URL?
    private let defaults: UserDefaults?
    private var nextCheck: Date
    private var transfer: Task<Void, Never>?
    private var transferID: UUID?
    private enum Intent { case background, manual, download, install }
    private var stopped = false

    init(check: @escaping @Sendable (String) async -> ReleaseInfo = { _ in .init(.unavailable) },
         cache: URL? = nil, defaults: UserDefaults? = nil,
         version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
         fetch: @escaping Fetch = OnlineUpdate.download, verify: @escaping Verify = OnlineUpdate.extract) {
        self.version = version
        self.check = check
        self.cache = cache
        self.defaults = defaults
        self.fetch = fetch
        self.verify = verify
        automatic = defaults?.bool(forKey: "Wayline.automaticSoftwareUpdate") ?? false
        nextCheck = defaults?.object(forKey: "Wayline.nextSoftwareCheck") as? Date ?? .distantPast
        if let cache, let receipt = try? Data(contentsOf: cache.appending(path: "release.json")),
           case let .installable(tag, image) = ReleaseCheck.evaluate(local: version, status: 200, data: receipt, chip: WaylineReleases.chip),
           FileManager.default.fileExists(atPath: cache.appending(path: "Update.dmg").path) {
            self.tag = tag
            self.image = image
            result = .installable(tag: tag, image: image)
            phase = .ready
        } else if let cache { try? FileManager.default.removeItem(at: cache) }
    }

    func attach(_ session: AppSession) { self.session = session }

    var canDownload: Bool { cache != nil }
    var canCheck: Bool {
        !stopped && !checking && (phase == .idle || phase == .failed || phase == .ready)
    }

    private var available: String? {
        guard canDownload else { return nil }
        switch result {
        case let .installable(version, asset):
            if phase == .ready && version == tag && asset == image { return nil }
            return String(localized: "更新至 \(version)…", table: "Settings")
        case .newer(let version): return String(localized: "发现新版本 \(version)", table: "Settings")
        default: return nil
        }
    }

    var showsInstallAction: Bool { phase == .ready && available == nil }

    var status: String? {
        if checking && (phase != .idle || available != nil) {
            return String(localized: "正在检查更新…", table: "Settings")
        }
        return switch phase {
        case .idle: available
        case .downloading(let percent):
            if let percent { String(localized: "正在下载 \(tag) · \(percent)%", table: "Settings") }
            else { String(localized: "正在下载 \(tag)…", table: "Settings") }
        case .verifying: String(localized: "正在验证 \(tag)…", table: "Settings")
        case .ready: available ?? String(localized: "重启并更新至 \(tag)…", table: "Settings")
        case .failed: String(localized: "更新失败，重试", table: "Settings")
        case .installing: String(localized: "正在安装 \(tag)…", table: "Settings")
        }
    }

    func setAutomatic(_ enabled: Bool) {
        guard canDownload, automatic != enabled else { return }
        automatic = enabled
        defaults?.set(enabled, forKey: "Wayline.automaticSoftwareUpdate")
        if enabled { nextCheck = .distantPast; checkIfDue() }
    }

    func checkIfDue() {
        guard automatic, canCheck, Date() >= nextCheck,
              session != nil, session?.installation?.removed != true, session?.installation?.busy != true else { return }
        refresh(.background)
    }

    func checkNow() { refresh(.manual) }

    func activate() {
        guard canCheck else { return }
        if !canDownload { offer() }
        else if phase == .ready { refresh(.install) }
        else if case .newer = result { offer() }
        else { refresh(.download) }
    }

    private func refresh(_ intent: Intent) {
        guard canCheck else { return }
        checking = true
        Task {
            let release = await check(version)
            guard !stopped else { return }
            let outcome = release.result
            let cached = phase == .ready
            checking = false
            let interval: TimeInterval = outcome == .failed ? 3600 : 86400
            nextCheck = Date().addingTimeInterval(interval)
            defaults?.set(nextCheck, forKey: "Wayline.nextSoftwareCheck")
            guard let session, session.installation?.removed != true else { return }
            switch outcome {
            case .current:
                session.log(.releaseCurrent)
                if cached, let cache { try? FileManager.default.removeItem(at: cache) }
                phase = .idle
                result = outcome
                return
            case .newer, .installable:
                session.log(.releaseAvailable)
                notes = release.notes
                result = outcome
                if !cached { phase = .idle }
                guard intent != .background else { return }
                if cached && outcome == .installable(tag: tag, image: image) {
                    confirmInstall()
                } else if intent == .download, case .installable = outcome {
                    download()
                } else {
                    offer()
                }
                return
            case .rateLimited: session.log(.releaseFailed, reason: .rateLimited)
            case .invalidVersion: session.log(.releaseFailed, reason: .invalid)
            case .unavailable: session.log(.releaseFailed, reason: .unavailable)
            case .failed: session.log(.releaseFailed, reason: .network)
            }
            if cached && (intent == .install || intent == .download) {
                confirmInstall(offline: true)
                return
            }
            if intent == .background && (cached || available != nil) { return }
            if intent == .download { phase = .failed }
            result = outcome
        }
    }

    private func offer() {
        let release: String
        let downloadable: Bool
        switch result {
        case let .installable(tag, _): release = tag; downloadable = canDownload
        case let .newer(tag): release = tag; downloadable = false
        default: return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "发现新版本 \(release)", table: "Settings")
        alert.informativeText = downloadable ? String(localized: "后台下载并验证更新，准备就绪后由你决定何时重启。", table: "Settings") :
            String(localized: "请前往发布页查看适用的安装包。", table: "Settings")
        if let notes { alert.informativeText = notes + "\n\n" + alert.informativeText }
        alert.addButton(withTitle: downloadable ? String(localized: "更新", table: "Settings") : String(localized: "发布页 ↗", table: "Settings"))
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if downloadable { refresh(.download) }
        else { NSWorkspace.shared.open(WaylineReleases.page) }
    }

    private func download() {
        guard !stopped, !checking, transfer == nil, let cache,
              case let .installable(tag, image) = result else { return }
        let previous = phase == .ready ? (self.tag, self.image) : nil
        self.tag = tag
        self.image = image
        phase = .downloading(nil)
        let id = UUID()
        transferID = id
        transfer = Task { [self] in
            let fm = FileManager.default
            defer { transfer = nil; transferID = nil }
            do {
                try Task.checkCancellation()
                try fm.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let work = cache.appending(path: UUID().uuidString)
                try fm.createDirectory(at: work, withIntermediateDirectories: false)
                defer { try? fm.removeItem(at: work) }
                try await fetch(tag, image, work) { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.transferID == id, case .downloading(let old) = self.phase, old != value else { return }
                        self.phase = .downloading(value)
                    }
                }
                try Task.checkCancellation()
                phase = .verifying
                let disk = work.appending(path: "Update.dmg")
                _ = try await Task.detached(priority: .utility) { [verify] in
                    try verify(tag, image, disk, work)
                }.value
                try Task.checkCancellation()
                let receipt = try JSONSerialization.data(withJSONObject: ["tag_name": tag, "draft": false, "prerelease": false, "assets": [["name": image]]])
                let target = cache.appending(path: "Update.dmg")
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.moveItem(at: disk, to: target)
                try receipt.write(to: cache.appending(path: "release.json"), options: .atomic)
                phase = .ready
            } catch {
                if let previous, Task.isCancelled {
                    (self.tag, self.image) = previous
                    phase = .ready
                } else {
                    phase = Task.isCancelled ? .idle : .failed
                }
            }
        }
    }

    func cancel() { transfer?.cancel() }

    func stop(discardPackage: Bool = false) async {
        stopped = true
        transfer?.cancel()
        await transfer?.value
        if discardPackage, let cache { try? FileManager.default.removeItem(at: cache) }
    }

    func discardInvalidPackage() {
        if let cache { try? FileManager.default.removeItem(at: cache) }
        phase = .failed
    }

    private func confirmInstall(offline: Bool = false) {
        guard phase == .ready, let cache, let session, let installation = session.installation,
              !installation.busy, !installation.removed else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "重启并更新至 \(tag)…", table: "Settings")
        alert.informativeText = String(localized: "Wayline 将备份当前版本并重启，正在使用的代理连接会短暂中断。", table: "Settings")
        if offline {
            alert.informativeText = String(localized: "无法确认最新版本。仍要安装已下载的版本吗？", table: "Settings") + "\n\n" + alert.informativeText
        }
        alert.addButton(withTitle: String(localized: "重启并更新", table: "Settings"))
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        phase = .installing
        Task {
            let update = PreparedUpdate(tag: tag, image: image, diskImage: cache.appending(path: "Update.dmg"))
            await installation.maintain(session, uninstall: false, deleteData: false, update: update)
            if let message = installation.message {
                let failure = NSAlert()
                failure.messageText = message
                failure.runModal()
            }
            if phase == .installing { phase = .ready }
        }
    }
}
