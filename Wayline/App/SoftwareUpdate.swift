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
    private var manualCheck = false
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
    var status: String? {
        switch phase {
        case .idle: nil
        case .downloading(let percent):
            if let percent { String(localized: "正在下载 \(tag) · \(percent)%", table: "Settings") }
            else { String(localized: "正在下载 \(tag)…", table: "Settings") }
        case .verifying: String(localized: "正在验证 \(tag)…", table: "Settings")
        case .ready: String(localized: "重启并更新至 \(tag)…", table: "Settings")
        case .failed: String(localized: "更新下载失败，重试", table: "Settings")
        case .installing: String(localized: "正在安装 \(tag)…", table: "Settings")
        }
    }

    func setAutomatic(_ enabled: Bool) {
        guard canDownload, automatic != enabled else { return }
        automatic = enabled
        defaults?.set(enabled, forKey: "Wayline.automaticSoftwareUpdate")
        if enabled { nextCheck = .distantPast; checkIfDue() }
        else if automaticTransfer { cancel() }
    }

    func checkIfDue() {
        guard automatic, phase == .idle || phase == .failed, !checking, Date() >= nextCheck,
              session != nil, session?.installation?.removed != true, session?.installation?.busy != true else { return }
        checkNow(manual: false)
    }

    func checkNow(manual: Bool = true) {
        guard !stopped, phase == .idle || phase == .failed else { return }
        manualCheck = manualCheck || manual
        guard !checking else { return }
        checking = true
        Task {
            let release = await check(version)
            guard !stopped else { return }
            notes = release.notes
            let outcome = release.result
            result = outcome
            phase = .idle
            let requested = manualCheck
            manualCheck = false
            checking = false
            let interval: TimeInterval = outcome == .failed ? 3600 : 86400
            nextCheck = Date().addingTimeInterval(interval)
            defaults?.set(nextCheck, forKey: "Wayline.nextSoftwareCheck")
            guard let session, session.installation?.removed != true else { return }
            switch outcome {
            case .current: session.log(.releaseCurrent)
            case .newer, .installable:
                session.log(.releaseAvailable)
                if requested { offer() }
                else if automatic { download(automatically: true) }
            case .rateLimited: session.log(.releaseFailed, reason: .rateLimited)
            case .invalidVersion: session.log(.releaseFailed, reason: .invalid)
            case .unavailable: session.log(.releaseFailed, reason: .unavailable)
            case .failed: session.log(.releaseFailed, reason: .network)
            }
        }
    }

    func offer() {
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
        if downloadable { download() }
        else { NSWorkspace.shared.open(WaylineReleases.page) }
    }

    private var automaticTransfer = false

    func download(automatically: Bool = false) {
        guard !stopped, !checking, transfer == nil, phase == .idle || phase == .failed, let cache,
              case let .installable(tag, image) = result else { return }
        self.tag = tag
        self.image = image
        automaticTransfer = automatically
        phase = .downloading(nil)
        let id = UUID()
        transferID = id
        transfer = Task { [self] in
            let fm = FileManager.default
            defer { transfer = nil; transferID = nil; automaticTransfer = false }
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
            } catch { phase = Task.isCancelled ? .idle : .failed }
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

    func activate() {
        if phase == .failed { download(); return }
        guard phase == .ready, let cache, let session, let installation = session.installation,
              !installation.busy, !installation.removed else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "重启并更新至 \(tag)…", table: "Settings")
        alert.informativeText = String(localized: "Wayline 将备份当前版本并重启，正在使用的代理连接会短暂中断。", table: "Settings")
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
