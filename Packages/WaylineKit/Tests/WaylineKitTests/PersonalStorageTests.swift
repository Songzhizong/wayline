import Foundation
import Testing
import WaylineDomain
@testable import WaylinePersistence

private func sampleLibrary() throws -> PersonalLibrary {
    var library = PersonalLibrary()
    let entry = PersonalLibrary.Entry(yaml: "{name: Example, type: socks5, server: example.org, port: 1080}")
    library.servers = [entry]
    var rule = PersonalRule()
    rule.name = "示例规则"
    rule.addresses = ["example.org"]
    rule.exit = .personal(entry.id)
    var second = rule.copy()
    second.enabled = false
    second.exit = .reject
    return try library.replacingRules([rule, second])
}

@Test func independentPersonalEdits() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = PersonalFiles(directory: root)
    let original = try sampleLibrary()
    let start = try files.save(original, expected: nil)
    let resources = root.appending(path: "personal.json")
    let rules = root.appending(path: "personal-rules.json")
    func inode(_ url: URL) throws -> NSNumber {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        return try #require(attributes[.systemFileNumber] as? NSNumber)
    }
    let proxyID = try inode(resources)
    var rows = original.rules
    rows[0].name += " A"
    rows[0].exit = .direct
    let edited = try original.replacingRules(rows)
    #expect(edited.ruleSet.hasSameCoverage(as: original.ruleSet))
    #expect(edited.revision == original.revision)
    #expect(edited.ruleSet.revision != original.ruleSet.revision)
    let after = try files.saveRules(edited, expected: start)
    #expect(try inode(resources) == proxyID)
    #expect(throws: (any Error).self) { try files.save(original, expected: start) }
    let ruleID = try inode(rules)
    var changed = edited
    changed.revision = UUID()
    changed.servers = []
    _ = try files.save(changed, expected: after)
    #expect(try inode(rules) == ruleID)
    #expect(throws: (any Error).self) { try files.saveRules(original, expected: after) }
    #expect(try files.load().0.rules == rows)
    rows[1].enabled = true
    let enabled = try edited.replacingRules(rows)
    #expect(!enabled.ruleSet.hasSameCoverage(as: edited.ruleSet))
    #expect(try !enabled.ruleSet.hasSameCoverage(as: enabled.replacingRules(rows.reversed()).ruleSet))
    rows[0].addresses = ["login.example.org"]
    #expect(try !enabled.ruleSet.hasSameCoverage(as: enabled.replacingRules(rows).ruleSet))
}

@Test func interruptedPersonalWriteAndMismatchedFiles() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = PersonalFiles(directory: root)
    let before = try files.save(sampleLibrary(), expected: nil)
    let old = try files.snapshotLocked()
    _ = try files.save(sampleLibrary(), expected: before)
    let new = try files.snapshotLocked()
    let resources = root.appending(path: "personal.json")
    let rules = root.appending(path: "personal-rules.json")
    let journal = root.appending(path: ".personal-transaction.json")
    try PrivateFiles.write(#require(old.proxies), to: resources)
    #expect(throws: (any Error).self) { try files.load() }
    let undo = try JSONEncoder().encode(PersonalFiles.Undo(before: old, after: new))
    try PrivateFiles.write(undo, to: journal)
    #expect(try files.load().1 == before)
    #expect(!FileManager.default.fileExists(atPath: journal.path))
    let other = PersonalFiles(directory: root.appending(path: "Other"))
    _ = try other.save(files.load().0, expected: nil)
    try PrivateFiles.write(#require(other.snapshotLocked().rules), to: rules)
    #expect(throws: (any Error).self) { try files.load() }
    try FileManager.default.removeItem(at: rules)
    #expect(throws: (any Error).self) { try files.load() }
    #expect(try Data(contentsOf: resources) == old.proxies)
}

@Test func interruptedRuleMigration() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let data = root.appending(path: "Data")
    let files = PersonalFiles(directory: data)
    let library = try sampleLibrary()
    let legacy = try JSONEncoder().encode(library)
    let file = data.appending(path: "personal.json")
    try PrivateFiles.write(legacy, to: file)
    let before = try files.snapshotLocked()
    let first = try files.load()
    #expect(try files.load().1 == first.1)
    let after = try files.snapshotLocked()
    try PrivateFiles.write(legacy, to: file)
    try PrivateFiles.write(JSONEncoder().encode(PersonalFiles.Undo(before: before, after: after)),
                           to: data.appending(path: ".personal-transaction.json"))
    #expect(try files.load().0.rules == library.rules)
    let broken = Data(legacy.dropLast())
    try FileManager.default.removeItem(at: data.appending(path: "personal-rules.json"))
    try PrivateFiles.write(broken, to: file)
    #expect(throws: (any Error).self) { try files.load() }
    #expect(try Data(contentsOf: file) == broken)
}

@Test func indexedCoveragePreservesOrder() {
    var exact = PersonalRule()
    exact.addresses = ["Login.example.org"]
    var general = exact.copy()
    general.addresses = ["*.example.org"]
    var current = exact.copy()
    current.addresses = ["login.example.org"]
    func first(_ rows: [PersonalRule]) -> UUID? {
        RuleCoverage.warnings(rows + [current])[current.id]?.earlier
    }
    #expect(first([exact, general]) == exact.id)
    #expect(first([general, exact]) == general.id)
    exact.ports = "443"
    #expect(first([exact, general]) == general.id)
    general.transport = .tcp
    #expect(first([exact, general]) == exact.id)
    general.enabled = false
    #expect(first([general, exact]) == exact.id)
    current.addresses = ["other.example.org"]
    #expect(first([exact, general]) == nil)
}
