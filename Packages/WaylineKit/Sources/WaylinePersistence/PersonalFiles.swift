import CryptoKit
import Foundation
import WaylineDomain

/// One lock protects the two files and the transition from the original inline format.
public struct PersonalFiles: Sendable {
    private let directory: URL
    private var proxies: URL { directory.appending(path: "personal.json") }
    private var rules: URL { directory.appending(path: "personal-rules.json") }
    private var journal: URL { directory.appending(path: ".personal-transaction.json") }

    public init(directory: URL) { self.directory = directory }

    private struct Resources: Codable {
        var version = 2
        let storeID: UUID
        let revision: UUID
        let servers: [PersonalLibrary.Entry]
        let links: [PersonalLibrary.Link]
        let chains: [PersonalLibrary.Chain]
        let groups: [PersonalLibrary.Entry]

        init(_ value: PersonalLibrary, id: UUID) {
            storeID = id
            revision = value.revision
            servers = value.servers
            links = value.links
            chains = value.chains
            groups = value.groups
        }

        func joined(_ file: PersonalRuleFile) throws -> PersonalLibrary {
            guard version == 2, storeID == file.storeID, file.version == 1 else { throw SourceIssue.stale }
            var library = PersonalLibrary()
            library.revision = revision
            library.servers = servers
            library.links = links
            library.groups = groups
            library.chains = chains
            return try library.attaching(PersonalRuleSet(revision: file.revision, rules: file.rules))
        }
    }

    private struct PersonalRuleFile: Codable {
        var version = 1
        let storeID: UUID
        let revision: UUID
        let rules: [PersonalRule]

        init(_ set: PersonalRuleSet, id: UUID) {
            storeID = id
            revision = set.revision
            rules = set.rules
        }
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
        guard library.version == 1 else { throw SourceIssue.stale }
        try library.validateRuleReferences()
        return library
    }

    func loadLocked() throws -> (PersonalLibrary, Data?) {
        let snapshot = try snapshotLocked()
        guard let bytes = snapshot.proxies else {
            guard snapshot.rules == nil else { throw SourceIssue.stale }
            return (PersonalLibrary(), nil)
        }
        let header = try JSONDecoder().decode(Header.self, from: bytes)
        if header.version == 1 {
            guard snapshot.rules == nil, header.storeID == nil else { throw SourceIssue.stale }
            let library = try Self.legacy(bytes)
            _ = try PersonalEditor.document(library)
            let original = directory.deletingLastPathComponent()
                .appending(path: "Recovery/BeforeRuleSplit/personal-\(UUID().uuidString).json")
            try PrivateFiles.write(bytes, to: original, replace: false)
            guard try read(original) == bytes else { throw SourceIssue.stale }
            let next = try encoded(library, id: UUID())
            try commitLocked(next, replacing: snapshot)
            return (library, next.digest)
        }
        return (try decode(snapshot), snapshot.digest)
    }

    private func decode(_ snapshot: Snapshot) throws -> PersonalLibrary {
        guard let a = snapshot.proxies, let b = snapshot.rules else { throw SourceIssue.stale }
        let decoder = JSONDecoder()
        let resources = try decoder.decode(Resources.self, from: a)
        return try resources.joined(decoder.decode(PersonalRuleFile.self, from: b))
    }

    private func encoded(_ library: PersonalLibrary, id: UUID) throws -> Snapshot {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try Snapshot(proxies: encoder.encode(Resources(library, id: id)),
                            rules: encoder.encode(PersonalRuleFile(library.ruleSet, id: id)))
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
            let file = PersonalRuleFile(library.ruleSet, id: resources.storeID)
            _ = try resources.joined(file)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(file)
            try PrivateFiles.write(data, to: rules)
            return Snapshot(proxies: bytes, rules: data).digest!
        }
    }

    func saveLocked(_ library: PersonalLibrary, expected: Data?, newStore: Bool = false) throws -> Data {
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
        try commitLocked(next, replacing: old)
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
    struct Undo: Codable {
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
        if current.proxies != undo.before.proxies { try install(undo.before.proxies, at: proxies) }
        if current.rules != undo.before.rules { try install(undo.before.rules, at: rules) }
        guard try snapshotLocked().digest == undo.before.digest else { throw SourceIssue.stale }
        try FileManager.default.removeItem(at: journal)
    }

    func commitLocked(_ next: Snapshot, replacing old: Snapshot) throws {
        if next.proxies == old.proxies {
            if next.rules != old.rules { try install(next.rules, at: rules) }
            return
        }
        if next.rules == old.rules {
            try install(next.proxies, at: proxies)
            return
        }
        let undo = try JSONEncoder().encode(Undo(before: old, after: next))
        try PrivateFiles.write(undo, to: journal, replace: false)
        do {
            try install(next.rules, at: rules)
            try install(next.proxies, at: proxies)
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
