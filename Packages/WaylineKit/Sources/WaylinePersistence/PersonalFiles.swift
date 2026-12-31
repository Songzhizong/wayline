import CryptoKit
import Foundation
import WaylineDomain

/// One lock protects the two files and the transition from the original inline format.
public struct PersonalFiles: Sendable {
    public enum ReadFailure: Error { case incompatibleRules }

    private let directory: URL
    private var proxies: URL { directory.appending(path: "personal.json") }
    private var rules: URL { directory.appending(path: "personal-rules.json") }
    private var journal: URL { directory.appending(path: ".personal-transaction.json") }

    public init(directory: URL) { self.directory = directory }

    private struct Resources: Codable {
        var version = 2
        let storeID: UUID
        let revision: UUID
        let initialRuleRevision: UUID?
        let servers: [PersonalLibrary.Entry]
        let links: [PersonalLibrary.Link]
        let chains: [PersonalLibrary.Chain]
        let groups: [PersonalLibrary.Entry]

        init(_ value: PersonalLibrary, id: UUID) {
            storeID = id
            initialRuleRevision = value.isInitialRuleSet ? value.ruleSet.revision : nil
            revision = value.revision
            servers = value.servers
            links = value.links
            chains = value.chains
            groups = value.groups
        }

        func joined(_ file: RoutingRuleDocument) throws -> PersonalLibrary {
            guard version == 2, storeID == file.storeID else { throw SourceIssue.stale }
            var library = PersonalLibrary()
            library.revision = revision
            library.servers = servers
            library.links = links
            library.groups = groups
            library.chains = chains
            library.isInitialRuleSet = initialRuleRevision == file.set.revision
            // Earlier untouched preset libraries stored enabled placeholders.
            if library.isInitialRuleSet {
                var rows = file.set.rules
                for i in rows.indices where rows[i].isGroup && rows[i].exit == .unassigned { rows[i].enabled = false }
                return try library.attaching(PersonalRuleSet(revision: file.set.revision, rules: rows))
            }
            return try library.attaching(file.set)
        }
    }

    private struct LegacyRules: Decodable {
        let version: Int
        let storeID: UUID
        let revision: UUID
        let rules: [PersonalRule]
    }

    struct Snapshot: Codable {
        let proxies: Data?
        let rules: Data?

        var digest: Data? {
            guard proxies != nil || rules != nil else { return nil }
            return [proxies, rules].reduce(into: Data()) { result, bytes in
                result.append(bytes.map { Data(SHA256.hash(data: $0)) } ?? Data(count: 32))
            }
        }
    }

    private struct Header: Decodable {
        let version: Int
        let storeID: UUID?
    }

    private func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    func snapshotLocked() throws -> Snapshot {
        try Snapshot(proxies: read(proxies), rules: read(rules))
    }

    public func load() throws -> (PersonalLibrary, Data?) {
        try withWriter { try loadLocked() }
    }

    static func legacy(_ bytes: Data) throws -> PersonalLibrary {
        let library = try JSONDecoder().decode(PersonalLibrary.self, from: bytes)
        guard library.version == 1, library.archiveStoreID == nil else { throw SourceIssue.stale }
        try library.validateRuleReferences()
        return library
    }

    private var root: URL { directory.deletingLastPathComponent() }
    var serviceFile: URL { root.appending(path: "Services/current.json") }

    var previousServiceFile: URL { root.appending(path: "Services/previous.json") }

    func readServices() -> RoutingServices {
        let candidates = [serviceFile, previousServiceFile,
                          Self.resource("services")]
        for url in candidates.compactMap({ $0 }) {
            guard let bytes = try? Data(contentsOf: url) else { continue }
            guard let catalog = try? JSONDecoder().decode(RoutingServices.self, from: bytes),
                  !catalog.entries.isEmpty else { continue }
            if catalog.official == nil, let bundled = try? Self.bundledServices() {
                return catalog.upgrading(with: bundled)
            }
            return catalog
        }
        return RoutingServices()
    }

    public static func resource(_ name: String, extension suffix: String = "json") -> URL? {
        Bundle.main.url(forResource: name, withExtension: suffix, subdirectory: "Routing") ??
        Bundle.main.url(forResource: name, withExtension: suffix)
    }

    public static func bundledServices() throws -> RoutingServices {
        guard let url = resource("services") else { throw SourceIssue.stale }
        return try JSONDecoder().decode(RoutingServices.self, from: Data(contentsOf: url))
    }

    public static func presets() throws -> [Preset] {
        guard let url = resource("presets") else { return [] }
        return try JSONDecoder().decode([Preset].self, from: Data(contentsOf: url))
    }

    public struct Preset: Decodable, Sendable {
        public let name: String
        public var english: String? = nil
        public let services: [Member]
        public struct Member: Decodable, Sendable { public let id, name: String }
        public var title: String {
            Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true ? name : english ?? name
        }
    }

    // Called only when creating a new storage root, never inferred from an empty item list.
    func initializeLocked(_ presets: [Preset]) throws {
        let catalog = readServices()
        var library = PersonalLibrary().binding(catalog)
        let groups = try presets.map { definition in
            var group = PersonalRule()
            group.name = definition.title
            group.enabled = false
            group.exit = .unassigned
            group.members = try definition.services.map { service in
                guard catalog.contains(service.id) else { throw SourceIssue.stale }
                var rule = PersonalRule()
                rule.name = service.name
                rule.serviceIDs = [service.id]
                return rule
            }
            return group
        }
        library = try library.replacingRules(groups)
        library.isInitialRuleSet = true
        _ = try saveLocked(library, expected: nil)
    }

    func loadLocked() throws -> (PersonalLibrary, Data?) {
        let snapshot = try snapshotLocked()
        let catalog = readServices()
        guard let bytes = snapshot.proxies else {
            guard snapshot.rules == nil else { throw SourceIssue.stale }
            var empty = PersonalLibrary()
            empty.isInitialRuleSet = try read(directory.appending(path: "storage-v2")) == nil
            return (empty.binding(catalog), nil)
        }
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: bytes)
        let library: PersonalLibrary
        let next: Snapshot
        let recovery: String
        let storeID: UUID
        if header.version == 1 {
            guard snapshot.rules == nil, header.storeID == nil else { throw SourceIssue.stale }
            library = try Self.legacy(bytes)
            storeID = UUID()
            next = try encoded(library, id: storeID)
            recovery = "BeforeRuleSplit"
        } else {
            guard header.version == 2, let id = header.storeID, let data = snapshot.rules else { throw SourceIssue.stale }
            storeID = id
            let ruleHeader = try decoder.decode(Header.self, from: data)
            guard ruleHeader.storeID == id else { throw SourceIssue.stale }
            if (3...4).contains(ruleHeader.version) {
                do { return (try decode(snapshot).binding(catalog), snapshot.digest) }
                catch { throw ReadFailure.incompatibleRules }
            }
            guard (1...2).contains(ruleHeader.version) else { throw ReadFailure.incompatibleRules }
            let old = try decoder.decode(LegacyRules.self, from: data)
            let set = PersonalRuleSet(revision: old.revision, rules: old.rules)
            let file = RoutingRuleDocument(set, id: id)
            library = try decoder.decode(Resources.self, from: bytes).joined(file)
            next = try Snapshot(proxies: bytes, rules: encodeRules(file))
            recovery = "BeforeRulesV3"
        }
        _ = try PersonalEditor.document(library)
        let verified = try decode(next)
        // Canonicalize the fixed preset label, port spelling and empty optionals only.
        guard try encodeRules(RoutingRuleDocument(verified.ruleSet, id: storeID)) == next.rules
        else { throw SourceIssue.stale }
        let folder = root.appending(path: "Recovery/" + recovery)
        let token = UUID().uuidString
        for (name, data) in [("personal", snapshot.proxies), ("personal-rules", snapshot.rules)] {
            guard let data else { continue }
            let original = folder.appending(path: "\(name)-\(token).json")
            try PrivateFiles.write(data, to: original, replace: false)
            guard try read(original) == data else { throw SourceIssue.stale }
        }
        guard try snapshotLocked().digest == snapshot.digest else { throw SourceIssue.stale }
        try commitLocked(next, replacing: snapshot, verifyPair: true)
        return (verified.binding(catalog), next.digest)
    }

    func archiveLocked() throws -> PersonalLibrary {
        var library = try loadLocked().0
        if let bytes = try read(proxies) {
            let header = try JSONDecoder().decode(Header.self, from: bytes)
            guard let id = header.storeID else { throw SourceIssue.stale }
            library.archiveStoreID = id
        } else {
            library.archiveStoreID = UUID()
        }
        return library
    }

    private func encodeRules(_ file: RoutingRuleDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(file)
    }

    private func decode(_ snapshot: Snapshot) throws -> PersonalLibrary {
        guard let a = snapshot.proxies, let b = snapshot.rules else { throw SourceIssue.stale }
        let decoder = JSONDecoder()
        let resources = try decoder.decode(Resources.self, from: a)
        return try resources.joined(decoder.decode(RoutingRuleDocument.self, from: b))
    }

    private func encoded(_ library: PersonalLibrary, id: UUID) throws -> Snapshot {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try Snapshot(proxies: encoder.encode(Resources(library, id: id)),
                            rules: encoder.encode(RoutingRuleDocument(library.ruleSet, id: id)))
    }

    public func save(_ library: PersonalLibrary, expected: Data?) throws -> Data {
        try withWriter { try saveLocked(library, expected: expected) }
    }

    /// The caller has edited only rules. Never reparse YAML or rewrite the resource file.
    public func saveRules(_ library: PersonalLibrary, expected: Data?) throws -> Data {
        try withWriter {
            guard expected != nil else { return try saveLocked(library, expected: nil) }
            let old = try snapshotLocked()
            guard old.digest == expected, let bytes = old.proxies, old.rules != nil else { throw SourceIssue.stale }
            let resources = try JSONDecoder().decode(Resources.self, from: bytes)
            guard resources.revision == library.revision else { throw SourceIssue.stale }
            let file = RoutingRuleDocument(library.ruleSet, id: resources.storeID)
            _ = try resources.joined(file)
            let data = try encodeRules(file)
            try PrivateFiles.write(data, to: rules)
            return Snapshot(proxies: bytes, rules: data).digest!
        }
    }

    func saveLocked(_ library: PersonalLibrary, expected: Data?, newStore: Bool = false,
                    services: ServiceState? = nil) throws -> Data {
        guard library.version == 1 else { throw SourceIssue.stale }
        try library.validateRuleReferences()
        let old = try snapshotLocked()
        guard old.digest == expected else { throw SourceIssue.stale }
        var id = UUID()
        if let bytes = old.proxies {
            let header = try JSONDecoder().decode(Header.self, from: bytes)
            guard header.version == 2, let storeID = header.storeID, old.rules != nil else { throw SourceIssue.stale }
            if !newStore { id = storeID }
        }
        let next = try encoded(library, id: id)
        try commitLocked(next, replacing: old, services: services)
        return next.digest!
    }

    func withWriter<T>(_ body: () throws -> T) throws -> T {
        try PrivateFiles.directory(directory)
        let fd = open(proxies.path + ".lock", O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SourceIssue.stale }
        defer { PrivateFiles.unlockAndClose(fd) }
        try recoverLocked()
        return try body()
    }

    private func install(_ bytes: Data?, at url: URL) throws {
        if let bytes { try PrivateFiles.write(bytes, to: url) }
        else if unlink(url.path) != 0 && errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
    }

    // The presence of a journal means the previous pair is authoritative. Recovery
    // is idempotent, even if the process exits while restoring the first file.
    struct ServiceState: Codable {
        var current, previous, pending: Data?
    }

    func serviceStateLocked() throws -> ServiceState {
        try ServiceState(current: read(serviceFile), previous: read(previousServiceFile), pending: read(pendingServiceFile))
    }

    private func installServices(_ state: ServiceState) throws {
        try install(state.previous, at: previousServiceFile)
        try install(state.current, at: serviceFile)
        try install(state.pending, at: pendingServiceFile)
    }

    struct Undo: Codable {
        var services: ServiceState?
        let before: Snapshot
        let after: Snapshot
        let beforeDigest: Data
        let afterDigest: Data

        init(before: Snapshot, after: Snapshot) {
            self.before = before
            self.after = after
            beforeDigest = before.digest ?? Data()
            afterDigest = after.digest ?? Data()
        }
    }

    private func recoverLocked() throws {
        guard let bytes = try read(journal) else { return }
        let undo = try JSONDecoder().decode(Undo.self, from: bytes)
        let current = try snapshotLocked()
        guard undo.beforeDigest == (undo.before.digest ?? Data()),
              undo.afterDigest == (undo.after.digest ?? Data()),
              (current.proxies == undo.before.proxies || current.proxies == undo.after.proxies),
              (current.rules == undo.before.rules || current.rules == undo.after.rules) else { throw SourceIssue.stale }
        if let services = undo.services { try installServices(services) }
        if current.proxies != undo.before.proxies { try install(undo.before.proxies, at: proxies) }
        if current.rules != undo.before.rules { try install(undo.before.rules, at: rules) }
        guard try snapshotLocked().digest == undo.before.digest else { throw SourceIssue.stale }
        try FileManager.default.removeItem(at: journal)
    }

    func commitLocked(_ next: Snapshot, replacing old: Snapshot, verifyPair: Bool = false, services: ServiceState? = nil) throws {
        if services == nil && !verifyPair && next.proxies == old.proxies {
            if next.rules != old.rules { try install(next.rules, at: rules) }
            return
        }
        if services == nil && next.rules == old.rules {
            if next.proxies != old.proxies { try install(next.proxies, at: proxies) }
            return
        }
        var record = Undo(before: old, after: next)
        if services != nil { record.services = try serviceStateLocked() }
        let undo = try JSONEncoder().encode(record)
        try PrivateFiles.write(undo, to: journal, replace: false)
        do {
            if let services { try installServices(services) }
            try install(next.rules, at: rules)
            if next.proxies != old.proxies { try install(next.proxies, at: proxies) }
            let actual = try snapshotLocked()
            guard actual.digest == next.digest else { throw SourceIssue.stale }
            if actual.rules != nil { _ = try decode(actual) }
            try FileManager.default.removeItem(at: journal)
        } catch {
            try recoverLocked()
            throw error
        }
    }
}
