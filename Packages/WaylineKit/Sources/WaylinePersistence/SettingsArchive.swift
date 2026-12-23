import Foundation
import CommonCrypto
import CryptoKit
import WaylineDomain
import WaylineApplication

public struct SettingsArchive: Codable, Sendable {
    private static let legacyHeader = Data("WaylineBackup-1\n".utf8)
    private static let header = Data("WaylineBackup-2\n".utf8)
    public static let plainLimit = 4 * 1024 * 1024
    public static let limit = 256 * 1024 * 1024
    public private(set) var settings: AppSettings
    public private(set) var state: SessionState?
    public private(set) var login: ProxyLogin?
    var personal: PersonalLibrary?
    public var containsPersonal: Bool { personal != nil }
    var favorites: Data?
    var sources: [ArchivedSource] = []
    public var sourceCount: Int { sources.count }
    public var containsFavorites: Bool { favorites != nil }

    public init(settings: AppSettings, state: SessionState? = nil, login: ProxyLogin? = nil) {
        var sanitized = settings
        sanitized.proxy.credentialID = nil
        sanitized.general.launchAtLogin = false
        self.settings = sanitized
        self.state = state
        self.state?.lastProxyState = nil
        self.state?.cleanExit = nil
        self.login = login
    }

    public func plainSettings() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(settings)
        _ = try Self.readSettings(bytes)
        return bytes
    }

    public static func readSettings(_ data: Data) throws -> Self {
        guard data.count <= plainLimit else { throw CocoaError(.fileReadTooLarge) }
        return try readLocalSettings(data)
    }

    static func readLocalSettings(_ data: Data) throws -> Self {
        let value = try SettingsFiles.decode(data, defaults: AppSettings())
        return Self(settings: try value.validatedImport())
    }

    private static func key(_ password: String, salt: Data) throws -> SymmetricKey {
        let bytes = Array(password.utf8)
        guard password.count >= 8, bytes.count <= 1024 else { throw CocoaError(.fileReadCorruptFile) }
        var key = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeBytes { raw in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                    raw.bindMemory(to: Int8.self).baseAddress, bytes.count,
                    saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &key, 32)
            }
        }
        guard status == kCCSuccess else { throw CocoaError(.fileWriteUnknown) }
        return SymmetricKey(data: key)
    }

    public func encrypted(password: String) throws -> Data {
        _ = try settings.validatedImport()
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let key = try Self.key(password, salt: salt)
        let data = try JSONEncoder().encode(self)
        let prefix = Self.header + salt
        guard data.count + prefix.count + 28 <= Self.limit,
              let sealed = try AES.GCM.seal(data, using: key, authenticating: prefix).combined
        else { throw CocoaError(.fileWriteOutOfSpace) }
        let bytes = prefix + sealed
        _ = try Self.open(bytes, key: key)
        return bytes
    }

    public static func decrypt(_ data: Data, password: String) throws -> Self {
        let length = header.count + 16
        guard data.count <= limit, data.count >= length + 28, data.starts(with: header) || data.starts(with: legacyHeader)
        else { throw CocoaError(.fileReadCorruptFile) }
        let prefix = data.prefix(length)
        let key = try key(password, salt: prefix.suffix(16))
        return try open(data, key: key)
    }

    private static func open(_ data: Data, key: SymmetricKey) throws -> Self {
        let length = header.count + 16
        let prefix = data.prefix(length)
        let box = try AES.GCM.SealedBox(combined: data.dropFirst(length))
        let clear = try AES.GCM.open(box, using: key, authenticating: prefix)
        var value = try JSONDecoder().decode(Self.self, from: clear)
        value.settings = try value.settings.validatedImport()
        if let login = value.login {
            value.login = try ProxyLogin(username: login.username, password: login.password)
        }
        if let state = value.state, state.schemaVersion != 1 { throw CocoaError(.fileReadCorruptFile) }
        value.state?.lastProxyState = nil
        value.state?.cleanExit = nil
        if let library = value.personal {
            guard library.version == 1 else { throw SourceIssue.stale }
            try library.validateRuleReferences()
            _ = try PersonalEditor.document(library)
        }
        if let favorites = value.favorites { try validateFavorites(favorites) }
        guard Set(value.sources.map(\.item.id)).count == value.sources.count else { throw CocoaError(.fileReadCorruptFile) }
        if prefix.starts(with: legacyHeader) {
            value.sources = try value.sources.map { try $0.convertingLegacy() }
        }
        for source in value.sources { try source.validate() }
        return value
    }

    static func validateFavorites(_ data: Data) throws {
        struct Favorites: Decodable { let version: Int; let favorites: [String] }
        guard try JSONDecoder().decode(Favorites.self, from: data).version == 1 else { throw CocoaError(.fileReadCorruptFile) }
    }
}

struct ArchivedSource: Codable, Sendable {
    let item: Subscription
    let secret: Data
    let cache: Data?
    let overrides: Data?
    let baseline: Data?

    func convertingLegacy() throws -> Self {
        struct Secret: Decodable { let url: URL?; let key: Data }
        struct LegacyLocal: Decodable { let yaml: Data; let links: ConfigurationLinks }
        let value = try JSONDecoder().decode(Secret.self, from: secret)
        guard value.key.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
        let key = SymmetricKey(data: value.key)
        func content(_ bytes: Data) throws -> Data {
            let clear = try AES.GCM.open(.init(combined: bytes), using: key)
            guard item.isLocal else { return clear }
            let marker: [UInt8] = [0, 87, 76, 1]
            if clear.starts(with: marker) {
                let old = try JSONDecoder().decode(LegacyLocal.self, from: clear.dropFirst(marker.count))
                return try LocalContent(yaml: old.yaml, links: old.links).encoded()
            }
            return try LocalContent(yaml: clear, links: ConfigurationLinks()).encoded()
        }
        let changes = try overrides.map {
            try AES.GCM.open(.init(combined: $0), using: key, authenticating: Data(item.id.uuidString.utf8))
        }
        return try Self(item: item, secret: JSONEncoder().encode(SourceAddress(url: value.url)),
                        cache: cache.map(content), overrides: changes, baseline: baseline.map(content))
    }

    func validate() throws {
        let value = try JSONDecoder().decode(SourceAddress.self, from: secret)
        guard (item.cacheID != nil) == (cache != nil),
              item.isLocal == (value.url == nil) else { throw CocoaError(.fileReadCorruptFile) }
        if let url = value.url, subscriptionURL(url.absoluteString)?.host != item.host ||
            (item.name != item.host && !safeSourceName(item.name, address: url)) {
            throw CocoaError(.fileReadCorruptFile)
        }
        for payload in [cache, baseline].compactMap({ $0 }) {
            try SubscriptionPayload(data: LocalContent.read(payload, local: item.isLocal).yaml).validate(allowEmpty: item.isLocal)
        }
        if let overrides {
            guard try JSONDecoder().decode(SourceOverrides.self, from: overrides).version == 1
            else { throw CocoaError(.fileReadCorruptFile) }
        }
    }
}
