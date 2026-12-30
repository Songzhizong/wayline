import Foundation
import CommonCrypto
import CryptoKit
import WaylineDomain
import WaylineApplication

public struct SettingsArchive: Codable, Sendable {
    private static let legacyHeader = Data("WaylineBackup-1\n".utf8)
    private static let compressedHeader = Data("WaylineBackup-3\n".utf8)
    private static let header = Data("WaylineBackup-2\n".utf8)
    public static let plainLimit = 4 * 1024 * 1024
    public static let limit = 256 * 1024 * 1024
    public private(set) var settings: AppSettings
    public private(set) var state: SessionState?
    public private(set) var login: ProxyLogin?
    public internal(set) var dns: DNSSettings?
    var format: Int?
    var portable: Bool { format == 3 || format == 4 }
    var referencedServices: RoutingServices.Snapshot?
    public var missingServices: [String] {
        personal?.missingServices(in: referencedServices?.services ?? RoutingServices()) ?? []
    }
    public var usesServices: Bool { personal?.referencedServiceIDs.isEmpty == false }

    public func keepsDifferentBlocklist(_ current: PersonalLibrary) -> Bool {
        guard let personal, !current.isInitialRuleSet,
              let local = current.editableRules.first, let backup = personal.editableRules.first else { return false }
        return local.enabled != backup.enabled || local.addresses != backup.addresses
    }

    public func unresolvedServices(_ current: PersonalLibrary) -> [String] {
        guard let personal else { return [] }
        return personal.rules.resolvedRules.compactMap { row in
            let missing = (row.serviceIDs ?? []).filter {
                referencedServices?.services.contains($0) != true && !current.services.contains($0)
            }
            return missing.isEmpty ? nil : row.name + " · " + missing.joined(separator: ", ")
        }
    }
    public internal(set) var created: Date?
    public internal(set) var includesSettings: Bool?
    public var hasSettings: Bool { includesSettings ?? true }
    public var hasResources: Bool { containsPersonal || !sources.isEmpty }
    public var localCount: Int { sources.filter(\.item.isLocal).count }
    public var proxyCount: Int { personal?.endpoints.count ?? 0 }
    public var chainCount: Int { personal?.chains.count ?? 0 }
    public var groupCount: Int { personal?.groups.count ?? 0 }
    public var ruleCount: Int { personal?.rules.count ?? 0 }
    public var favoriteCount: Int {
        guard let favorites else { return 0 }
        return (try? JSONDecoder().decode(Favorites.self, from: favorites).favorites.count) ?? 0
    }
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
        self.state?.dnsProtectionScope = nil
        self.state?.cleanExit = nil
        self.state?.recentChoices = nil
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

    public static func requiresPassword(_ bytes: Data) -> Bool {
        [header, legacyHeader, compressedHeader].contains { bytes.starts(with: $0) }
    }

    public static func readBackupFile(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: header.count) ?? Data()
        let maximum = requiresPassword(prefix) || prefix.starts(with: zipSignature) ? limit : plainLimit
        try handle.seek(toOffset: 0)
        guard let bytes = try handle.read(upToCount: maximum + 1), bytes.count <= maximum else {
            throw CocoaError(.fileReadTooLarge)
        }
        return bytes
    }

    private static let zipSignature = Data([0x50, 0x4b, 0x03, 0x04])

    public static func readBackup(_ bytes: Data, password: String? = nil) throws -> Self {
        if let password { return try decrypt(bytes, password: password) }
        if bytes.starts(with: zipSignature) {
            return try decode(BackupZIP.unpack(bytes), legacy: false, portable: true)
        }
        // Session state also carries schemaVersion. Never import it as default settings.
        guard bytes.count <= plainLimit else { throw CocoaError(.fileReadTooLarge) }
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              object["general"] is [String: Any], object["proxy"] is [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try readSettings(bytes)
    }

    public func backup(password: String?) throws -> Data {
        if let password { return try encrypted(password: password) }
        let bytes = try BackupZIP.pack(JSONEncoder().encode(self))
        _ = try Self.readBackup(bytes)
        return bytes
    }

    public func encrypted(password: String) throws -> Data {
        _ = try settings.validatedImport()
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let key = try Self.key(password, salt: salt)
        let json = try JSONEncoder().encode(self)
        let data = try format == nil ? json : BackupZIP.pack(json)
        let prefix = (format == nil ? Self.header : Self.compressedHeader) + salt
        guard data.count + prefix.count + 28 <= Self.limit,
              let sealed = try AES.GCM.seal(data, using: key, authenticating: prefix).combined
        else { throw CocoaError(.fileWriteOutOfSpace) }
        let bytes = prefix + sealed
        _ = try Self.open(bytes, key: key)
        return bytes
    }

    public static func decrypt(_ data: Data, password: String) throws -> Self {
        let length = header.count + 16
        guard data.count <= limit, data.count >= length + 28, requiresPassword(data)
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
        let portable = prefix.starts(with: compressedHeader)
        return try decode(portable ? BackupZIP.unpack(clear) : clear, legacy: prefix.starts(with: legacyHeader), portable: portable)
    }

    private static func decode(_ clear: Data, legacy: Bool, portable: Bool) throws -> Self {
        var value = try JSONDecoder().decode(Self.self, from: clear)
        if portable {
            guard value.portable, value.created != nil, value.includesSettings != nil,
                  value.hasSettings == (value.dns != nil), value.hasSettings || value.login == nil,
                  value.hasSettings || value.hasResources || value.state != nil,
                  value.sources.isEmpty || value.containsPersonal,
                  (value.state != nil) == value.containsFavorites else { throw CocoaError(.fileReadCorruptFile) }
            try value.dns?.validate(stored: true)
        } else if value.format != nil || value.dns != nil || value.includesSettings != nil {
            throw CocoaError(.fileReadCorruptFile)
        }
        value.settings = try value.settings.validatedImport()
        if let login = value.login {
            value.login = try ProxyLogin(username: login.username, password: login.password)
        }
        if let state = value.state, state.schemaVersion != 1 { throw CocoaError(.fileReadCorruptFile) }
        value.state?.lastProxyState = nil
        value.state?.dnsProtectionScope = nil
        value.state?.cleanExit = nil
        value.state?.recentChoices = nil
        if let library = value.personal {
            guard library.version == 1, (value.format == 4) == (library.archiveStoreID != nil)
            else { throw SourceIssue.stale }
            try library.validateRuleReferences()
            _ = try PersonalEditor.document(library)
        }
        if let services = value.referencedServices?.services {
            guard value.format == 4, let library = value.personal,
                  Set(services.entries.keys).isSubset(of: library.referencedServiceIDs) else { throw SourceIssue.stale }
        }
        if let favorites = value.favorites { try validateFavorites(favorites) }
        guard Set(value.sources.map(\.item.id)).count == value.sources.count else { throw CocoaError(.fileReadCorruptFile) }
        if legacy {
            value.sources = try value.sources.map { try $0.convertingLegacy() }
        }
        for source in value.sources {
            try source.validate()
            if !portable && source.providers != nil { throw SourceIssue.stale }
        }
        if portable { try value.validateResources() }
        return value
    }

    struct Favorites: Codable { let version: Int; let favorites: [String] }
    static func validateFavorites(_ data: Data) throws {
        guard try JSONDecoder().decode(Favorites.self, from: data).version == 1 else { throw CocoaError(.fileReadCorruptFile) }
    }
}

struct ArchivedSource: Codable, Sendable {
    let item: Subscription
    let secret: Data
    let cache: Data?
    let overrides: Data?
    let baseline: Data?
    var previous: Data?
    var providers: [String: Data]?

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
              (item.previousVersion != nil) == (previous != nil),
              previous == nil || (cache != nil && item.previousVersion?.id != item.cacheID),
              item.isLocal == (value.url == nil) else { throw CocoaError(.fileReadCorruptFile) }
        if let url = value.url, subscriptionURL(url.absoluteString)?.host != item.host ||
            (item.name != item.host && !safeSourceName(item.name, address: url)) {
            throw CocoaError(.fileReadCorruptFile)
        }
        for payload in [cache, baseline, previous].compactMap({ $0 }) {
            try SubscriptionPayload(data: LocalContent.read(payload, local: item.isLocal).yaml).validate(allowEmpty: item.isLocal)
        }
        if let overrides {
            guard try JSONDecoder().decode(SourceOverrides.self, from: overrides).version == 1
            else { throw CocoaError(.fileReadCorruptFile) }
        }
    }
}
