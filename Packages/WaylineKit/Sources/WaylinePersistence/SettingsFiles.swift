import Foundation
import CryptoKit
import WaylineApplication
import WaylineDomain

public struct SettingsFiles: SettingsRecoveryRepository {
    private let directory: URL
    private let credentials: ProxyCredentials
    private let legacyRates: Bool?

    public init(directory: URL, legacyRates: Bool? = nil) {
        self.init(directory: directory, storage: ProxyFiles(root: directory), legacyRates: legacyRates)
    }

    init(directory: URL, storage: any ProxyCredentialStorage, legacyRates: Bool? = nil) {
        self.directory = directory
        credentials = ProxyCredentials(storage)
        self.legacyRates = legacyRates
    }

    private var settingsURL: URL { directory.appending(path: "settings.json") }

    private func settingsBytes() throws -> Data? {
        do { return try Data(contentsOf: settingsURL) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    public func loadSettings() throws -> AppSettings {
        try decodeSettings(settingsBytes())
    }

    private func decodeSettings(_ data: Data?) throws -> AppSettings {
        var defaults = AppSettings()
        defaults.appearance.showsRates = legacyRates ?? true
        guard let bytes = data else { return defaults }
        if let header = try? JSONDecoder().decode(Version.self, from: bytes), header.schemaVersion != 1 {
            throw SettingsReadFailure.incompatible
        }
        do {
            var value = try Self.decode(bytes, defaults: defaults)
            value.migrateCapture()
            value.appearance.normalize()
            return value
        } catch { throw SettingsReadFailure.damaged(bytes) }
    }

    public func loadState() throws -> SessionState {
        try read("state", defaults: SessionState())
    }

    public func saveState(_ state: SessionState) throws {
        _ = try loadState()
        try write(state, name: "state")
    }

    public func saveSettings(_ settings: AppSettings, login: ProxyLogin?) throws {
        try saveSettings(settings, login: login, replacing: loadSettings())
    }

    // Compare decoded preferences to the session baseline, then compare the exact bytes
    // again after any credential writes. Read, lock and backup errors keep their own meaning.
    private func checkedOriginal(_ expected: AppSettings) throws -> Data? {
        let original = try settingsBytes()
        do {
            guard try decodeSettings(original) == expected else { throw SettingsFileChanged(file: settingsURL) }
        } catch is SettingsReadFailure {
            throw SettingsFileChanged(file: settingsURL)
        }
        return original
    }

    private func checkUnchanged(_ original: Data?) throws {
        guard try settingsBytes() == original else { throw SettingsFileChanged(file: settingsURL) }
    }

    public func verifySettings(_ expected: AppSettings) throws {
        try withSettingsLock { _ = try checkedOriginal(expected) }
    }

    public func saveSettings(_ settings: AppSettings, login: ProxyLogin?, replacing expected: AppSettings) throws {
        try withSettingsLock {
            let url = settingsURL
            let original = try checkedOriginal(expected)
            let current = expected
            if let issue = settings.parameterIssues(preserving: current).first { throw issue }
            let repairing = !current.parameterIssues().isEmpty
            let replacement = try Self.encoded(settings)
            let marker = directory.appending(path: ".settings-repair")
            if repairing {
                guard let original else { throw CocoaError(.fileReadUnknown) }
                try preserveInvalid(original, replacement: replacement, marker: marker)
            }
            try withCredentials(settings, login: login, oldID: current.proxy.credentialID) {
                try checkUnchanged(original)
                if let original, !repairing {
                    _ = try current.validatedImport()
                    try PrivateFiles.write(original, to: url.appendingPathExtension("bak"))
                    try checkUnchanged(original)
                }
                try PrivateFiles.write(replacement, to: url)
            }
            if !repairing || settings.parameterIssues().isEmpty { try? FileManager.default.removeItem(at: marker) }
        }
    }

    private struct Repair: Codable {
        let archive: String
        let current: String
        let next: String
    }

    // The marker matches both sides of the atomic rename, including an interrupted write.
    // Only an intact original and a known revision can continue the same repair.
    private func preserveInvalid(_ original: Data, replacement: Data, marker: URL) throws {
        func digest(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        let folder = directory.appending(path: "Recovery")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let current = digest(original)
        var archive = current
        if let bytes = try? Data(contentsOf: marker),
           let last = try? JSONDecoder().decode(Repair.self, from: bytes),
           last.current == current || last.next == current,
           last.archive.count == 64, last.archive.allSatisfy(\.isHexDigit),
           let data = try? Data(contentsOf: folder.appending(path: "settings.invalid-\(last.archive).json")),
           digest(data) == last.archive {
            archive = last.archive
        } else {
            let file = folder.appending(path: "settings.invalid-\(current).json")
            if !FileManager.default.fileExists(atPath: file.path) {
                try PrivateFiles.write(original, to: file, replace: false)
            }
            guard try Data(contentsOf: file) == original else { throw CocoaError(.fileWriteUnknown) }
        }
        let repair = Repair(archive: archive, current: current, next: digest(replacement))
        try PrivateFiles.write(JSONEncoder().encode(repair), to: marker)
    }

    func withSettingsLock<T>(_ body: () throws -> T) throws -> T {
        try PrivateFiles.directory(directory)
        let fd = open(directory.appending(path: ".settings.lock").path,
                      O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { PrivateFiles.unlockAndClose(fd) }
        return try body()
    }

    // Never rotate a damaged file into the last known backup.
    public func recover(_ settings: AppSettings, login: ProxyLogin?, replacing original: Data) throws -> URL {
        try withSettingsLock {
            let url = settingsURL
            try checkUnchanged(original)
            do {
                _ = try decodeSettings(original)
                throw CocoaError(.fileWriteUnknown)
            } catch SettingsReadFailure.damaged {}
            _ = try settings.validatedImport()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            let replacement = try encoder.encode(settings)
            let folder = directory.appending(path: "Recovery")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let archive = folder.appending(path: "settings.corrupted-\(Int(Date.now.timeIntervalSince1970))-\(UUID()).json")
            try PrivateFiles.write(original, to: archive, replace: false)
            guard try Data(contentsOf: archive) == original else { throw CocoaError(.fileWriteUnknown) }
            try withCredentials(settings, login: login, oldID: nil) {
                try checkUnchanged(original)
                try PrivateFiles.write(replacement, to: url)
                do {
                    guard try loadSettings() == settings else { throw CocoaError(.fileWriteUnknown) }
                } catch {
                    if try Data(contentsOf: url) == replacement { try PrivateFiles.write(original, to: url) }
                    throw error
                }
            }
            return archive
        }
    }

    private func withCredentials(_ settings: AppSettings, login: ProxyLogin?, oldID: UUID?,
                                 writeFile: () throws -> Void) throws {
        let newID = settings.proxy.credentialID
        if let newID, newID != oldID {
            guard let login else { throw ProxyError.unavailable }
            try credentials.storage.add(JSONEncoder().encode(login), id: newID)
            do {
                guard try credentials.login(newID, interactive: false) == login else { throw ProxyError.unavailable }
            } catch {
                credentials.remove(newID)
                throw ProxyError.unavailable
            }
        }
        do {
            try writeFile()
        } catch {
            if let newID, newID != oldID { credentials.remove(newID) }
            throw error
        }
        if let oldID, newID != oldID { credentials.remove(oldID) }
    }

    public var needsCredentialCleanup: Bool { credentials.needsCleanup }

    public func retryCredentialCleanup() {
        try? withSettingsLock {
            credentials.retry(excluding: try loadSettings().proxy.credentialID)
        }
    }

    public func login(_ id: UUID) throws -> ProxyLogin { try login(id, interactive: true) }

    public func login(_ id: UUID, interactive: Bool) throws -> ProxyLogin {
        try credentials.login(id, interactive: interactive)
    }

    // Fill missing nested fields without treating malformed values as defaults.
    private func read<T: Codable>(_ name: String, defaults: T) throws -> T {
        let url = directory.appending(path: name + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return defaults }
        return try Self.decode(Data(contentsOf: url), defaults: defaults)
    }

    static func decode<T: Codable>(_ data: Data, defaults: T) throws -> T {
        typealias Object = [String: Any]
        func merge(_ base: Any, _ input: Any) -> Any {
            guard let lhs = base as? Object, let rhs = input as? Object else { return input }
            return lhs.merging(rhs, uniquingKeysWith: merge)
        }
        let header = try JSONDecoder().decode(Version.self, from: data)
        guard header.schemaVersion == 1 else { throw CocoaError(.fileReadUnknown) }
        guard var base = try JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults)) as? Object
        else { throw CocoaError(.fileReadCorruptFile) }
        // Leave legacy bypass, sniffer and startup keys visible to the respective decoders.
        if defaults is AppSettings {
            base.removeValue(forKey: "bypass")
            if var kernel = base["kernel"] as? Object, var sniffer = kernel["sniffer"] as? Object {
                sniffer.removeValue(forKey: "mode")
                kernel["sniffer"] = sniffer
                base["kernel"] = kernel
            }
            if var general = base["general"] as? Object {
                general.removeValue(forKey: "proxyStartup")
                base["general"] = general
            }
        }
        let input = try JSONSerialization.jsonObject(with: data)
        let complete = merge(base, input)
        let decoded = try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: complete))
        guard var settings = decoded as? AppSettings, let fields = input as? Object else { return decoded }
        if let kernel = fields["kernel"] as? Object, let test = kernel["speedTest"] as? Object {
            let defaults = KernelSettings().speedTest
            var speed = settings.kernel.speedTest
            // Migrate the pair independently of unrelated speed-test preferences.
            if test["latencyVersion"] == nil {
                let fast = test["fastMilliseconds"] == nil ? 100 : speed.fastMilliseconds
                let slow = test["slowMilliseconds"] == nil ? 300 : speed.slowMilliseconds
                let wasDefault = fast == 100 && slow == 300
                speed.fastMilliseconds = wasDefault ? defaults.fastMilliseconds : fast
                speed.slowMilliseconds = wasDefault ? defaults.slowMilliseconds : slow
            }
            if test["concurrencyVersion"] == nil || speed.concurrencyVersion == 2 {
                var legacy = defaults
                legacy.concurrency = test["concurrencyVersion"] == nil ? 5 : 20
                speed.concurrencyVersion = defaults.concurrencyVersion
                if speed.url == "https://www.gstatic.com/generate_204" { legacy.url = speed.url }
                if speed == legacy { speed.concurrency = defaults.concurrency }
            }
            settings.kernel.speedTest = speed
        }
        // Older configurations may have disabled every port before retention existed.
        if !settings.proxy.hasListener, let proxy = fields["proxy"] as? Object, proxy["keepRunningWhenDisabled"] == nil {
            settings.proxy.keepRunningWhenDisabled = false
        }
        return (settings as? T) ?? decoded
    }

    private struct Version: Decodable { let schemaVersion: Int }

    private static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(value)
    }

    private func write<T: Encodable>(_ value: T, name: String) throws {
        let data = try Self.encoded(value)
        try PrivateFiles.directory(directory)
        let url = directory.appending(path: name + ".json")
        if FileManager.default.fileExists(atPath: url.path) {
            try PrivateFiles.write(Data(contentsOf: url), to: url.appendingPathExtension("bak"))
        }
        try PrivateFiles.write(data, to: url)
    }
}
