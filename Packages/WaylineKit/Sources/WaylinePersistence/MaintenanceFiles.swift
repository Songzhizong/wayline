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

    public func dataBackup(settings: AppSettings?, state: SessionState?, login: ProxyLogin?,
                           includeSources: Bool) throws -> SettingsArchive {
        guard (settings?.proxy.credentialID != nil) == (login != nil) else { throw CredentialFailure.missing }
        var archive = try snapshot(settings ?? AppSettings(), state: state, login: login,
                                   includeSources: includeSources, portable: true)
        archive.format = 4
        archive.created = Date()
        archive.includesSettings = settings != nil
        if settings != nil { archive.dns = try DNSFiles(root: root).read() }
        if state != nil, archive.favorites == nil {
            archive.favorites = try JSONEncoder().encode(SettingsArchive.Favorites(version: 1, favorites: []))
        }
        return archive
    }

    public func writeBackup(_ archive: SettingsArchive, password: String?, to url: URL) throws {
        try checkExport(url)
        let bytes = try archive.backup(password: password)
        try PrivateFiles.write(bytes, to: url, createParent: false)
    }

    public func snapshot(_ settings: AppSettings, state: SessionState?, login: ProxyLogin?,
                         includeSources: Bool, portable: Bool = false) throws -> SettingsArchive {
        var archive = SettingsArchive(settings: settings, state: state, login: login)
        if state != nil, let bytes = try optional(favorites) {
            try SettingsArchive.validateFavorites(bytes)
            archive.favorites = bytes
        }
        if includeSources {
            // Capture the manifest and its files in one revision.
            // Provider files belong to this revision too.
            try sources.withWriter {
                if portable {
                    let library = try personal.withWriter { try personal.archiveLocked() }
                    archive.personal = library
                    archive.referencedServices = library.services.snapshot(for: library.referencedServiceIDs).map(RoutingServices.Snapshot.init)
                } else {
                    let (library, digest) = try personal.load()
                    // Legacy encrypted exports cannot carry v3-only conditions.
                    guard !library.rules.contains(where: { $0.isGroup || $0.hasServices || $0.exit == .unassigned ||
                        $0.addresses.contains { $0.hasPrefix("+.") } }) else { throw SourceIssue.stale }
                    if digest != nil { archive.personal = library }
                }
                for item in try sources.load() {
                    archive.sources.append(try capture(item, portable: portable))
                }
            }
        }
        return archive
    }

    private func capture(_ item: Subscription, portable: Bool) throws -> ArchivedSource {
        let folder = directory.appending(path: item.id.uuidString)
        let cache = try item.cacheID.map { try Data(contentsOf: sources.cache(item.id, $0, local: item.isLocal)) }
        var source = try ArchivedSource(item: item, secret: secrets.read(item.id), cache: cache,
            overrides: optional(folder.appending(path: "overrides.json")),
            baseline: optional(folder.appending(path: item.isLocal ? "edited-baseline.json" : "edited-baseline.yaml")))
        if let version = item.previousVersion {
            source.previous = try Data(contentsOf: sources.cache(item.id, version.id, local: item.isLocal))
        }
        if portable, let document = try source.backupDocument() {
            for path in try ArchivedSource.filePaths(document) {
                if source.providers == nil { source.providers = [:] }
                source.providers?[path] = try RuntimeProviders.read(root: directory, id: item.id, path: path)
            }
        }
        return source
    }

    public enum RestoreFailure: Error { case incompleteRollback, incompatibleResources }

    public enum RestoreMode: Sendable { case merge, replace }
    @MainActor public func restore(_ archive: SettingsArchive, store: SettingsStore, mode: RestoreMode = .merge) throws -> Int {
        try archive.dns?.validate()
        if archive.containsPersonal {
            return try sources.withWriter { try personal.withWriter { try restoreLocked(archive, store: store, mode: mode) } }
        }
        if archive.sources.isEmpty { return try restoreLocked(archive, store: store, mode: mode) }
        return try sources.withWriter { try restoreLocked(archive, store: store, mode: mode) }
    }

    @MainActor private func restoreLocked(_ archive: SettingsArchive, store: SettingsStore, mode: RestoreMode) throws -> Int {
        // Early encrypted backups can replace the personal library, but only add missing sources.
        let replaceSources = mode == .replace && archive.hasResources && archive.portable
        let existing = archive.hasResources ? try sources.load() : []
        let ids = Set(existing.map(\.id))
        let missing = replaceSources ? archive.sources : archive.sources.filter { !ids.contains($0.item.id) }
        var previousPersonal: PersonalFiles.Snapshot?
        var previousServices: PersonalFiles.ServiceState?
        var moved = [(URL, URL)]()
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
            if replaceSources && !existing.isEmpty {
                guard secrets is SourceFiles else { throw SourceIssue.stale }
                try PrivateFiles.directory(rollback)
                createdRollback = true
                for item in existing {
                    let folder = directory.appending(path: item.id.uuidString)
                    let copy = rollback.appending(path: item.id.uuidString)
                    try fm.moveItem(at: folder, to: copy)
                    moved.append((folder, copy))
                }
            }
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
                if let version = source.item.previousVersion, let previous = source.previous {
                    try sources.writeCache(previous, for: id, version: version.id)
                }
                for (path, bytes) in source.providers ?? [:] {
                    guard RuleProviderSettings.normalizedPath(path) == path else { throw SourceIssue.stale }
                    let target = folder.appending(path: "Providers").appending(path: path)
                    try PrivateFiles.write(bytes, to: target, replace: false)
                }
                if let bytes = source.overrides { try PrivateFiles.write(bytes, to: folder.appending(path: "overrides.json")) }
                if let bytes = source.baseline {
                    try PrivateFiles.write(bytes, to: folder.appending(path: source.item.isLocal ? "edited-baseline.json" : "edited-baseline.yaml"))
                }
            }
            if replaceSources || !missing.isEmpty {
                let url = data.appending(path: "subscriptions.json")
                let copy = try preserve(url)
                var additions = missing.map(\.item)
                // Legacy backups did not opt in to transferring automatic refresh.
                if archive.format == nil {
                    for index in additions.indices { additions[index].automatic = false }
                }
                try sources.save(replaceSources ? additions : existing + additions)
                previous.append((url, copy))
            }
            if var library = archive.personal {
                let (current, digest) = try personal.loadLocked()
                let before = try personal.snapshotLocked()
                if mode == .merge && (digest != nil || !current.isInitialRuleSet) {
                    library = try current.addingMissing(library)
                }
                if mode == .merge && archive.portable && (digest != nil || !existing.isEmpty) {
                    // Matching source IDs can point at different revisions on the two Macs.
                    // Validate against the resources that will actually remain after merging.
                    do {
                        var merged = archive
                        merged.personal = library
                        merged.sources = try existing.map { try capture($0, portable: true) } + missing
                        try merged.validateResources()
                        _ = try PersonalEditor.document(library)
                    } catch { throw RestoreFailure.incompatibleResources }
                }
                library.isInitialRuleSet = false
                try library.validateRuleReferences()
                _ = try PersonalEditor.document(library)
                // Keep both originals on disk until the settings commit succeeds.
                // Even if the undo write runs out of space, recovery retains the pair.
                _ = try preserve(data.appending(path: "personal.json"))
                _ = try preserve(data.appending(path: "personal-rules.json"))
                let beforeServices = try personal.serviceStateLocked()
                var nextServices = beforeServices
                nextServices.pending = nil
                if let services = archive.referencedServices?.services {
                    let preferBackup = mode == .replace || current.isInitialRuleSet
                    let ids = archive.personal?.referencedServiceIDs ?? []
                    let local = current.services.entries
                    let catalog = try current.services.restoring(services, ids: ids, preferBackup: preferBackup)
                    if catalog.revision != current.services.revision || catalog.restored != current.services.restored {
                        if !local.isEmpty {
                            nextServices.previous = try JSONEncoder().encode(current.services)
                        }
                        nextServices.current = try JSONEncoder().encode(catalog)
                    }
                }
                let changed = beforeServices.pending != nil || nextServices.current != beforeServices.current
                _ = try personal.saveLocked(library, expected: digest, newStore: mode == .replace,
                                            services: changed ? nextServices : nil)
                if changed { previousServices = beforeServices }
                previousPersonal = before
            }
            if let dns = archive.dns {
                try replace(root.appending(path: "DNS/settings.json"), with: JSONEncoder().encode(dns))
            }
            if var bytes = archive.favorites {
                if mode == .merge, archive.portable, let current = try optional(favorites) {
                    try SettingsArchive.validateFavorites(current)
                    let merged = try [current, bytes].flatMap {
                        try JSONDecoder().decode(SettingsArchive.Favorites.self, from: $0).favorites
                    }
                    bytes = try JSONEncoder().encode(SettingsArchive.Favorites(version: 1, favorites: Set(merged).sorted()))
                }
                try replace(favorites, with: bytes)
            }
            if var state = archive.state {
                state.lastProxyState = store.state.lastProxyState
                state.dnsProtectionScope = store.state.dnsProtectionScope
                state.cleanExit = store.state.cleanExit
                state.recentChoices = store.state.recentChoices
                try replace(root.appending(path: "state.json"), with: JSONEncoder().encode(state))
                try store.reloadState()
            }
            if archive.hasSettings && !store.replaceSettings(archive.settings, login: archive.login,
                                                            clearLogin: mode == .replace && archive.portable) {
                throw CocoaError(.fileWriteUnknown)
            }
            return inserted.count
        } catch {
            if let previousPersonal {
                do { try personal.commitLocked(previousPersonal, replacing: personal.snapshotLocked(), services: previousServices) }
                catch { keepCopies = true }
            }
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
                for (folder, copy) in moved {
                    do { try fm.moveItem(at: copy, to: folder) } catch { keepCopies = true }
                }
            }
            if archive.state != nil {
                do { try store.reloadState() } catch { keepCopies = true }
            }
            if keepCopies { throw RestoreFailure.incompleteRollback }
            if previousPersonal != nil || !previous.isEmpty || !inserted.isEmpty { store.logEvent?(.restoreRolledBack) }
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
