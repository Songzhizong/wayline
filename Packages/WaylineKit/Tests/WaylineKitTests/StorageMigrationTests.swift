import CommonCrypto
import CryptoKit
import Foundation
import Testing
import WaylineApplication
import WaylineDomain
@testable import WaylinePersistence

private struct OldAddress: Codable {
    let url: URL?
    let key: Data
}

private func permissions(_ url: URL) throws -> Int {
    try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
}

@Test func migrationPreservesReferencesAndRetriesWithoutOverwriting() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let data = root.appending(path: "Data")
    let directory = root.appending(path: "Subscriptions")
    let encoder = JSONEncoder()
    let files = SubscriptionFiles(data: data, subscriptions: directory)
    var remote = Subscription(name: "Example", host: "example.org")
    var local = Subscription(localFile: root.appending(path: "Local.yaml"))
    let v1 = UUID(), v2 = UUID(), id = UUID()
    remote.cacheID = v1
    local.cacheID = v2
    try files.save([remote, local])
    let url = URL(string: "https://example.org/feed")!
    let key = SymmetricKey(size: .bits256)
    let raw = key.withUnsafeBytes { Data($0) }
    let yaml = Data("rules: ['MATCH,DIRECT']".utf8)
    func seal(_ bytes: Data, _ context: UUID? = nil) throws -> Data {
        let box = try AES.GCM.seal(bytes, using: key, authenticating: Data((context?.uuidString ?? "").utf8))
        guard let combined = box.combined else { throw CocoaError(.fileWriteUnknown) }
        return combined
    }
    let folder = directory.appending(path: remote.id.uuidString)
    let old = folder.appending(path: "\(v1).yaml.enc")
    let encrypted = try seal(yaml)
    try PrivateFiles.write(encrypted, to: old)
    try PrivateFiles.write(encrypted, to: folder.appending(path: "edited-baseline.yaml.enc"))
    try PrivateFiles.write(seal(encoder.encode(SourceOverrides()), remote.id), to: folder.appending(path: "overrides.json.enc"))
    struct Legacy: Encodable { let yaml: Data; let links: ConfigurationLinks }
    var links = ConfigurationLinks()
    links.identities["proxies:A"] = id
    let legacy = try Data([0,87,76,1]) + encoder.encode(Legacy(yaml: yaml, links: links))
    try PrivateFiles.write(seal(legacy), to: directory.appending(path: "\(local.id)/\(v2).yaml.enc"))
    let library = PersonalLibrary()
    try PrivateFiles.write(seal(encoder.encode(library), StorageMigration.personalID), to: data.appending(path: "personal.enc"))
    var preferences = AppSettings()
    preferences.proxy.credentialID = id
    let login = try ProxyLogin(username: "test", password: UUID().uuidString)
    try PrivateFiles.write(encoder.encode(preferences), to: root.appending(path: "settings.json"))
    func reader(_ suffix: String, _ account: UUID) throws -> Data {
        if suffix == ".personal", account == StorageMigration.personalID { return raw }
        if suffix == ".proxy", account == id { return try encoder.encode(login) }
        guard suffix.isEmpty, [remote.id, local.id].contains(account) else { throw CredentialFailure.missing }
        return try encoder.encode(OldAddress(url: account == remote.id ? url : nil, key: raw))
    }
    let source = folder.appending(path: "\(v1).yaml")
    #expect(throws: (any Error).self) {
        try StorageMigration.prepare(root: root) { suffix, account in
            if suffix == ".proxy" { throw CredentialFailure.unavailable }
            return try reader(suffix, account)
        }
    }
    #expect(!FileManager.default.fileExists(atPath: source.path))
    #expect(try Data(contentsOf: old) == encrypted)
    try PrivateFiles.write(Data("existing".utf8), to: source)
    #expect(throws: (any Error).self) { try StorageMigration.prepare(root: root, readLegacy: reader) }
    #expect(try Data(contentsOf: source) == Data("existing".utf8))
    try FileManager.default.removeItem(at: source)
    try StorageMigration.prepare(root: root, readLegacy: reader)
    try StorageMigration.prepare(root: root) { _, _ in Issue.record("Repeated legacy read"); throw CredentialFailure.unavailable }
    try FileManager.default.removeItem(at: data.appending(path: "storage-v2"))
    try StorageMigration.prepare(root: root) { _, _ in Issue.record("Unexpected fallback"); throw CredentialFailure.unavailable }
    #expect(try files.load() == [remote, local])
    #expect(try Data(contentsOf: source) == yaml)
    #expect(try Data(contentsOf: folder.appending(path: "edited-baseline.yaml")) == yaml)
    #expect(try await files.document(remote).overrideDigest != nil)
    #expect(try await files.document(local).links == links)
    #expect(try PersonalFiles(directory: data).load().0.revision == library.revision)
    let settings = SettingsFiles(directory: root)
    #expect(try settings.login(id) == login)
    let address = folder.appending(path: "source.json")
    #expect(try JSONDecoder().decode(SourceAddress.self, from: Data(contentsOf: address)).url == url)
    #expect(try Data(contentsOf: address).range(of: Data("key".utf8)) == nil)
    for file in [source, address, data.appending(path: "personal.json"), ProxyFiles(root: root).file(id)] {
        #expect(try permissions(file) == 0o600)
        #expect(try permissions(file.deletingLastPathComponent()) == 0o700)
    }
    var changed = preferences
    changed.proxy.credentialID = nil
    try settings.saveSettings(changed, login: nil)
    #expect(throws: CredentialFailure.missing) { try settings.login(id) }
    try files.discard(remote.id)
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    #expect(try Data(contentsOf: root.appending(path: "Recovery/BeforeFileStorage/Subscriptions/\(remote.id)/\(v1).yaml.enc")) == encrypted)
}

@Test func legacyBackupWithoutKeychain() throws {
    let password = "test-passphrase"
    var item = Subscription(name: "Example", host: "example.org")
    item.cacheID = UUID()
    let key = SymmetricKey(size: .bits256)
    let secret = OldAddress(url: URL(string: "https://example.org/feed"), key: key.withUnsafeBytes { Data($0) })
    let yaml = Data("rules: ['MATCH,DIRECT']".utf8)
    var archive = SettingsArchive(settings: AppSettings())
    archive.sources = [try ArchivedSource(item: item, secret: JSONEncoder().encode(secret),
        cache: AES.GCM.seal(yaml, using: key).combined, overrides: nil, baseline: nil)]
    let salt = [UInt8](repeating: 1, count: 16)
    var derived = [UInt8](repeating: 0, count: 32)
    let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
        salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &derived, 32)
    try #require(status == kCCSuccess)
    let header = Data("WaylineBackup-1\n".utf8) + Data(salt)
    let box = try AES.GCM.seal(JSONEncoder().encode(archive), using: SymmetricKey(data: derived), authenticating: header)
    let restored = try SettingsArchive.decrypt(header + #require(box.combined), password: password)
    #expect(restored.sources.first?.cache == yaml)
    #expect(try SettingsArchive.decrypt(restored.encrypted(password: password), password: password).sources.first?.cache == yaml)
}

@Test func freshFileStorageAndDamagedPreferencesNeedNoLegacyAccess() throws {
    for damaged in [false, true] {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = SettingsFiles(directory: root)
        let url = root.appending(path: "settings.json")
        if damaged { try PrivateFiles.write(Data("broken".utf8), to: url) }
        try StorageMigration.prepare(root: root) { _, _ in
            Issue.record("Unexpected legacy read")
            throw CredentialFailure.unavailable
        }
        if damaged {
            #expect(throws: SettingsReadFailure.self) { try settings.loadSettings() }
            #expect(try Data(contentsOf: url) == Data("broken".utf8))
        } else {
            let id = UUID()
            let login = try ProxyLogin(username: "test", password: UUID().uuidString)
            var next = AppSettings()
            next.proxy.credentialID = id
            try settings.saveSettings(next, login: login)
            #expect(try SettingsFiles(directory: root).login(id) == login)
            #expect(try permissions(ProxyFiles(root: root).file(id)) == 0o600)
            #expect(try permissions(url) == 0o600)
        }
    }
}
