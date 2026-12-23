import Foundation
import WaylineDomain
import WaylineApplication

public struct MaintenanceFiles: Sendable {
    public let root: URL
    let logIndex = LogIndex()
    private let secrets: any SubscriptionSecrets
    private let personal: PersonalFiles
    private let sources: SubscriptionFiles
    private var data: URL { root.appending(path: "Data") }
    private var directory: URL { root.appending(path: "Subscriptions") }
    private var favorites: URL { data.appending(path: "favorites.json") }
    private var fm: FileManager { .default }

    public init(root: URL) {
        self.init(root: root, secrets: SourceFiles(directory: root.appending(path: "Subscriptions")))
    }

    init(root: URL, secrets: any SubscriptionSecrets) {
        personal = PersonalFiles(directory: root.appending(path: "Data"))
        self.root = root
        self.secrets = secrets
        sources = SubscriptionFiles(data: root.appending(path: "Data"),
            subscriptions: root.appending(path: "Subscriptions"), secrets: secrets, download: SubscriptionHTTP.download)
    }

    private func optional(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    public func snapshot(_ settings: AppSettings, state: SessionState?, login: ProxyLogin?,
                         includeSources: Bool) throws -> SettingsArchive {
        var archive = SettingsArchive(settings: settings, state: state, login: login)
        if state != nil, let bytes = try optional(favorites) {
            try SettingsArchive.validateFavorites(bytes)
            archive.favorites = bytes
        }
        if includeSources {
            // Capture the manifest and its files in one revision.
            // YAML validation and archive encryption run after releasing the lock.
            try sources.withWriter {
                let (library, digest) = try personal.load()
                if digest != nil { archive.personal = library }
                for item in try sources.load() {
                    let folder = directory.appending(path: item.id.uuidString)
                    let cache = try item.cacheID.map { try Data(contentsOf: sources.cache(item.id, $0, local: item.isLocal)) }
                    let source = try ArchivedSource(item: item, secret: secrets.read(item.id), cache: cache,
                        overrides: optional(folder.appending(path: "overrides.json")),
                        baseline: optional(folder.appending(path: item.isLocal ? "edited-baseline.json" : "edited-baseline.yaml")))
                    archive.sources.append(source)
                }
            }
        }
        return archive
    }

    public enum RestoreFailure: Error { case incompleteRollback }

    // Only stage new IDs. A failed settings commit must not remove any existing source or secret.
    @MainActor public func restore(_ archive: SettingsArchive, store: SettingsStore) throws -> Int {
        if archive.containsPersonal {
            return try sources.withWriter { try personal.withWriter { try restoreLocked(archive, store: store) } }
        }
        if archive.sources.isEmpty { return try restoreLocked(archive, store: store) }
        return try sources.withWriter { try restoreLocked(archive, store: store) }
    }

    @MainActor private func restoreLocked(_ archive: SettingsArchive, store: SettingsStore) throws -> Int {
        let existing = archive.sources.isEmpty ? [] : try sources.load()
        let ids = Set(existing.map(\.id))
        let missing = archive.sources.filter { !ids.contains($0.item.id) }
        var inserted = [UUID]()
        // Keep rollback copies on the same volume. Restoring them by rename needs no second data write.
        let rollback = root.appending(path: "Recovery/restore-" + UUID().uuidString)
        var previous = [(URL, URL?)]()
        var keepCopies = false
        var createdRollback = false
        defer { if !keepCopies && createdRollback { try? fm.removeItem(at: rollback) } }
        func preserve(_ url: URL) throws -> URL? {
            guard let bytes = try optional(url) else { return nil }
            try fm.createDirectory(at: rollback, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            createdRollback = true
            let copy = rollback.appending(path: url.lastPathComponent)
            try PrivateFiles.write(bytes, to: copy, replace: false)
            return copy
        }
        func replace(_ url: URL, with bytes: Data) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let copy = try preserve(url)
            try PrivateFiles.write(bytes, to: url)
            previous.append((url, copy))
        }
        do {
            for source in missing {
                let id = source.item.id
                let folder = directory.appending(path: id.uuidString)
                guard !fm.fileExists(atPath: folder.path) else { throw CocoaError(.fileWriteFileExists) }
                try secrets.insert(source.secret, id: id)
                inserted.append(id)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                if let version = source.item.cacheID, let cache = source.cache {
                    try sources.writeCache(cache, for: id, version: version)
                }
                if let bytes = source.overrides { try PrivateFiles.write(bytes, to: folder.appending(path: "overrides.json")) }
                if let bytes = source.baseline {
                    try PrivateFiles.write(bytes, to: folder.appending(path: source.item.isLocal ? "edited-baseline.json" : "edited-baseline.yaml"))
                }
            }
            if !missing.isEmpty {
                let url = data.appending(path: "subscriptions.json")
                let copy = try preserve(url)
                var additions = missing.map(\.item)
                // Restoring a file must not initiate downloads.
                for index in additions.indices { additions[index].automatic = false }
                try sources.save(existing + additions)
                previous.append((url, copy))
            }
            if let library = archive.personal {
                let url = data.appending(path: "personal.json")
                let copy = try preserve(url)
                let (_, digest) = try personal.load()
                try library.validateRuleReferences()
                _ = try PersonalEditor.document(library)
                _ = try personal.saveLocked(library, expected: digest)
                previous.append((url, copy))
            }
            if let bytes = archive.favorites { try replace(favorites, with: bytes) }
            if var state = archive.state {
                state.lastProxyState = store.state.lastProxyState
                state.cleanExit = store.state.cleanExit
                try replace(root.appending(path: "state.json"), with: JSONEncoder().encode(state))
                try store.reloadState()
            }
            guard store.replaceSettings(archive.settings, login: archive.login) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return inserted.count
        } catch {
            var manifestRestored = true
            for (url, copy) in previous.reversed() {
                let restored: Bool
                if let copy {
                    restored = rename(copy.path, url.path) == 0
                } else {
                    restored = unlink(url.path) == 0 || errno == ENOENT
                }
                if !restored {
                    keepCopies = true
                    if url.lastPathComponent == "subscriptions.json" { manifestRestored = false }
                }
            }
            if manifestRestored {
                for id in inserted {
                    do { try sources.discard(id) } catch { keepCopies = true }
                }
            }
            if archive.state != nil {
                do { try store.reloadState() } catch { keepCopies = true }
            }
            if keepCopies { throw RestoreFailure.incompleteRollback }
            if !previous.isEmpty || !inserted.isEmpty { store.logEvent?(.restoreRolledBack) }
            throw error
        }
    }

    public func usage() -> Int64 {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let iterator = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in iterator {
            guard let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true,
                  info.isSymbolicLink != true else { continue }
            total += Int64(info.fileSize ?? 0)
        }
        return total
    }

    public func checkExport(_ url: URL) throws {
        let parent = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard path != parent && !path.hasPrefix(parent + "/") else { throw CocoaError(.fileWriteNoPermission) }
    }

    public enum Previous: Equatable, Sendable {
        case missing, invalid, valid(Date)
    }

    private var previousURL: URL { root.appending(path: "settings.json.bak") }

    public func previousStatus() -> Previous {
        do {
            _ = try previousSettings()
            return .valid(try previousURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .now)
        } catch CocoaError.fileReadNoSuchFile { return .missing }
        catch { return .invalid }
    }

    public func previousSettings() throws -> SettingsArchive {
        try SettingsArchive.readLocalSettings(Data(contentsOf: previousURL, options: .mappedIfSafe))
    }

    public typealias Event = ApplicationEvent
}
