import CryptoKit
import Foundation
import WaylineDomain
import WaylineApplication

/// Only the live app supplies a reader for pre-file-storage installations.
public enum StorageMigration {
    static let personalID = UUID(uuidString: "CAB58F3A-E8C2-4857-8CC0-C1EADA0926E5")!

    public static func prepare(root: URL, readLegacy: (String, UUID) throws -> Data) throws {
        let data = root.appending(path: "Data")
        let directory = root.appending(path: "Subscriptions")
        let marker = data.appending(path: "storage-v2")
        let pending = data.appending(path: "storage-migrating")
        let fm = FileManager.default
        func complete() throws -> Bool {
            do {
                guard try Data(contentsOf: marker) == Data("2\n".utf8) else { throw CocoaError(.fileReadCorruptFile) }
                return true
            } catch CocoaError.fileReadNoSuchFile { return false }
        }
        try PrivateFiles.directory(root)
        try PrivateFiles.directory(data)
        try PrivateFiles.directory(directory)
        if try complete() { return }
        let sources = SubscriptionFiles(data: data, subscriptions: directory)
        let settings = SettingsFiles(directory: root)
        let personal = PersonalFiles(directory: data)
        try sources.withWriter {
            try personal.withWriter {
                try settings.withSettingsLock {
                    if try complete() { return }
                    // A copied data directory can lack its marker. Never fetch old secrets to
                    // repair an existing file store, even if individual files are missing.
                    if !fm.fileExists(atPath: pending.path) {
                        let hasFiles = fm.fileExists(atPath: data.appending(path: "personal.json").path)
                            || fm.fileExists(atPath: data.appending(path: "personal-rules.json").path)
                            || fm.fileExists(atPath: root.appending(path: "Credentials").path)
                            || fm.fileExists(atPath: root.appending(path: "Recovery/BeforeFileStorage").path)
                            || (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                                .contains { fm.fileExists(atPath: $0.appending(path: "source.json").path) }) == true
                        if hasFiles {
                            try PrivateFiles.write(Data("2\n".utf8), to: marker, replace: false)
                            return
                        }
                        try PrivateFiles.write(Data(), to: pending, replace: false)
                    }
                    // Earlier versions used this separate lock for personal.enc.
                    let fd = open(data.appending(path: "personal.enc.lock").path,
                                  O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
                    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
                    defer { PrivateFiles.unlockAndClose(fd) }
                    try migrate(root: root, sources: sources, settings: settings, personal: personal,
                                marker: marker, readLegacy: readLegacy)
                    try? fm.removeItem(at: pending)
                }
            }
        }
    }

    private static func migrate(root: URL, sources: SubscriptionFiles, settings: SettingsFiles,
                                personal: PersonalFiles, marker: URL,
                                readLegacy: (String, UUID) throws -> Data) throws {
        let fm = FileManager.default
        let recovery = root.appending(path: "Recovery/BeforeFileStorage")
        var created = [URL]()
        var committed = false
        defer {
            if !committed {
                for url in created.reversed() { try? fm.removeItem(at: url) }
            }
        }
        // A crash may leave previously verified files. Never overwrite a different file.
        func publish(_ bytes: Data, to url: URL, local: Bool = false) throws {
            if !fm.fileExists(atPath: url.path) {
                try PrivateFiles.write(bytes, to: url, replace: false)
                created.append(url)
            }
            let actual = try Data(contentsOf: url)
            if actual != bytes {
                guard local else { throw CocoaError(.fileWriteFileExists) }
                let a = try LocalContent.read(bytes, local: true)
                let b = try LocalContent.read(actual, local: true)
                guard a.yaml == b.yaml, a.links == b.links else { throw CocoaError(.fileWriteFileExists) }
            }
        }
        func original(_ path: String) throws -> Data? {
            let url = root.appending(path: path)
            let bytes: Data
            do { bytes = try Data(contentsOf: url) }
            catch CocoaError.fileReadNoSuchFile { return nil }
            try publish(bytes, to: recovery.appending(path: path))
            return bytes
        }

        let items = try sources.load()
        let credential: UUID?
        do { credential = try settings.loadSettings().proxy.credentialID }
        catch SettingsReadFailure.damaged {
            // Leave the original settings for the existing recovery UI. A damaged
            // reference cannot safely identify a legacy password.
            credential = nil
        }
        let library = try original("Data/personal.enc")
        if !items.isEmpty || library != nil || credential != nil {
            for path in ["Data/subscriptions.json", "settings.json", "state.json", "Data/favorites.json"] {
                _ = try original(path)
            }
        }
        for item in items {
            let path = "Subscriptions/\(item.id.uuidString)/"
            let folder = root.appending(path: path)
            try PrivateFiles.directory(folder)
            let encrypted = try ArchivedSource(item: item, secret: readLegacy("", item.id),
                cache: item.cacheID.flatMap { try original(path + "\($0).yaml.enc") },
                overrides: original(path + "overrides.json.enc"),
                baseline: original(path + "edited-baseline.yaml.enc"))
            let clear = try encrypted.convertingLegacy()
            try clear.validate()
            try publish(clear.secret, to: folder.appending(path: "source.json"))
            if let version = item.cacheID, let bytes = clear.cache {
                try publish(bytes, to: sources.cache(item.id, version, local: item.isLocal), local: item.isLocal)
            }
            if let bytes = clear.overrides { try publish(bytes, to: folder.appending(path: "overrides.json")) }
            if let bytes = clear.baseline {
                try publish(bytes, to: folder.appending(path: item.isLocal ? "edited-baseline.json" : "edited-baseline.yaml"),
                            local: item.isLocal)
            }
        }
        if let library {
            let key = try readLegacy(".personal", personalID)
            guard key.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
            let clear = try AES.GCM.open(.init(combined: library), using: SymmetricKey(data: key),
                                         authenticating: Data(personalID.uuidString.utf8))
            try publish(clear, to: root.appending(path: "Data/personal.json"))
            _ = try PersonalFiles.legacy(clear)
        }
        if let id = credential {
            try publish(readLegacy(".proxy", id), to: ProxyFiles(root: root).file(id))
            _ = try settings.login(id)
        }
        for name in ["settings.json", "settings.json.bak", "state.json", "state.json.bak",
                     "Data/subscriptions.json", "Data/favorites.json"] {
            let url = root.appending(path: name)
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if fd < 0 && errno == ENOENT { continue }
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            defer { close(fd) }
            guard fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        }
        if library == nil, items.isEmpty, credential == nil,
           !["settings.json", "state.json", "Data/subscriptions.json", "Data/favorites.json", "Data/personal.json",
             "Data/personal-rules.json", "setup-v1"].contains(where: { fm.fileExists(atPath: root.appending(path: $0).path) }) {
            let presets = try Bundle.main.url(forResource: "presets", withExtension: "json", subdirectory: "Routing").map {
                try JSONDecoder().decode([PersonalFiles.Preset].self, from: Data(contentsOf: $0))
            } ?? []
            try personal.initializeLocked(presets)
            created += [root.appending(path: "Data/personal.json"), root.appending(path: "Data/personal-rules.json")]
        }
        try PrivateFiles.write(Data("2\n".utf8), to: marker, replace: false)
        committed = true
    }
}
