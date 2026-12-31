import Foundation
import Testing
@testable import WaylineProxyService

private final class MemoryPreferences: ProxyBackend {
    static var absent: ProxySnapshot { ProxySnapshot(present: false, enabled: false, configuration: nil) }
    var values = ["a": absent, "b": ProxySnapshot(present: true, enabled: false, configuration: [
        "HTTPProxy": "", "HTTPPort": 8800, "HTTPEnable": 0, "SOCKSPort": 1234,
        "ExceptionsList": ["example.test"], "Custom": ["a": 1]
    ])]
    var selected = ["a", "b"]
    var staged: [String: ProxySnapshot] = [:]
    var failWrite: String?
    var partial = false
    var visible = true
    var publishedRestore = true
    var commits = 0
    var beforeCommit: (() throws -> Void)?
    func preflight() -> [String: Any] { [:] }
    func lock() {}
    func unlock() { staged.removeAll() }
    func targets(_ plan: ProxyPlan) -> [String] { selected }
    func read(_ service: String) -> ProxySnapshot? { values[service] }
    func write(_ snapshot: ProxySnapshot, service: String) throws {
        guard failWrite != service else { throw ProxyTransactionError.unavailable }
        staged[service] = snapshot
    }
    func commit() throws {
        try beforeCommit?()
        commits += 1
        for id in staged.keys.sorted() {
            values[id] = staged[id]
            if partial {
                partial = false
                throw ProxyTransactionError.unavailable
            }
        }
    }
    func effective(_ plan: ProxyPlan) -> Bool { visible }
    func restored(_ plan: ProxyPlan, services: [String]) -> Bool { publishedRestore }
}

private let webPlan = ProxyPlan(http: 8800, https: 8800, socks: nil, services: nil, exceptions: [], simple: true)

private func withPreferences(_ test: (MemoryPreferences, ProxyTransaction, URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let backend = MemoryPreferences()
    try test(backend, ProxyTransaction(backend: backend, directory: directory), directory)
}

@Test func transactionRoundTripAndReopen() throws {
    try withPreferences { backend, transaction, directory in
        let original = backend.values["b"]?.configuration as NSDictionary?
        let id = UUID()
        try transaction.start(webPlan, session: id)
        try transaction.verify(session: id)
        #expect(throws: ProxyTransactionError.busy) { try transaction.verify(session: UUID()) }
        #expect(throws: ProxyTransactionError.busy) { try transaction.start(webPlan, session: UUID()) }
        #expect(backend.values["b"]?.configuration?["SOCKSPort"] as? Int == 1234)
        let restarted = ProxyTransaction(backend: backend, directory: directory)
        try restarted.recover()
        try restarted.recover()
        #expect(!transaction.pending)
        #expect(backend.values["a"]?.present == false)
        #expect(backend.values["b"]?.enabled == false)
        #expect((backend.values["b"]?.configuration as NSDictionary?) == original)
        #expect(backend.commits == 3)
    }
}

@Test(arguments: ["ProxyAutoConfig", "ProxyAutoDiscovery", "HTTP", "HTTPS", "SOCKS"])
func transactionRejectsExistingProxy(_ name: String) throws {
    try withPreferences { backend, transaction, _ in
        backend.values["b"]?.enabled = true
        backend.values["b"]?.configuration?[name + "Enable"] = 1
        #expect(throws: ProxyTransactionError.conflict) { try transaction.start(webPlan, session: UUID()) }
        #expect(!transaction.pending && backend.commits == 0)
    }
}

@Test(arguments: ["stage", "partial", "effective"])
func transactionRollback(_ point: String) throws {
    try withPreferences { backend, transaction, _ in
        if point == "stage" { backend.failWrite = "b" }
        backend.partial = point == "partial"
        backend.visible = point != "effective"
        #expect(throws: ProxyTransactionError.unavailable) { try transaction.start(webPlan, session: UUID()) }
        #expect(!transaction.pending)
        #expect(backend.values["a"]?.present == false)
        #expect(backend.values["b"]?.enabled == false)
    }
}

@Test(arguments: ["HTTPEnable", "HTTPProxy", "HTTPPort"])
func transactionPreservesChangedEndpoint(_ key: String) throws {
    try withPreferences { backend, transaction, _ in
        let id = UUID()
        try transaction.start(webPlan, session: id)
        backend.values["a"] = nil
        backend.values["b"]?.configuration?[key] = (["HTTPEnable": 0, "HTTPProxy": "external.test", "HTTPPort": 123] as [String: Any])[key]
        let external = backend.values["b"]?.configuration?[key] as? NSObject
        #expect(throws: ProxyTransactionError.changed) { try transaction.verify(session: id) }
        #expect(throws: ProxyTransactionError.changed) { try transaction.recover() }
        #expect(!transaction.pending && backend.values["a"] == nil)
        let saved = backend.values["b"]?.configuration
        #expect((saved?[key] as? NSObject) == external)
        #expect(saved?["HTTPSEnable"] == nil)
        #expect(saved?["ExceptionsList"] as? [String] == ["example.test"])
    }
}

@Test func transactionReplaysPreparedIntent() throws {
    try withPreferences { backend, transaction, directory in
        let file = directory.appendingPathComponent("recovery.plist")
        var prepared: Data?
        backend.beforeCommit = { prepared = try Data(contentsOf: file) }
        try transaction.start(webPlan, session: UUID())
        backend.beforeCommit = nil
        try #require(prepared).write(to: file)
        try transaction.recover()
        #expect(backend.values["a"]?.present == false && !transaction.pending)
    }
}

@Test func transactionCorruptionAndRetry() throws {
    try withPreferences { backend, transaction, directory in
        let file = directory.appendingPathComponent("recovery.plist")
        try transaction.start(webPlan, session: UUID())
        let saved = try Data(contentsOf: file)
        try Data(saved.dropLast()).write(to: file)
        #expect(throws: ProxyTransactionError.journal) { try transaction.recover() }
        #expect(transaction.pending && backend.commits == 1)
        try saved.write(to: file)
        backend.failWrite = "b"
        #expect(throws: ProxyTransactionError.recovery) { try transaction.recover() }
        #expect(transaction.pending && backend.values["a"]?.present == false)
        let replacement = ProxySnapshot(present: true, enabled: true, configuration: ["SOCKSEnable": 1])
        backend.values["a"] = replacement
        backend.failWrite = nil
        try transaction.recover()
        #expect(backend.values["a"]?.configuration?["SOCKSEnable"] as? Int == 1)
        #expect(!transaction.pending && backend.values["b"]?.enabled == false)
    }
}

@Test func transactionSeparatesNetworkEventsFromExternalWrites() throws {
    try withPreferences { backend, transaction, _ in
        let session = UUID()
        try transaction.start(webPlan, session: session)
        backend.selected = ["b"]
        #expect(throws: ProxyTransactionError.targetsChanged) { try transaction.verify(session: session) }
        backend.values["b"]?.configuration?["ExceptionsList"] = ["external.test"]
        #expect(throws: ProxyTransactionError.changed) { try transaction.verify(session: session) }
        #expect(throws: ProxyTransactionError.bypassChanged) { try transaction.recover() }
        #expect(backend.values["b"]?.configuration?["ExceptionsList"] as? [String] == ["external.test"])
        #expect(backend.values["b"]?.configuration?["HTTPEnable"] as? Int == 0)
    }
}

@Test func transactionRefusesUnsafeDirectory() throws {
    try withPreferences { backend, transaction, directory in
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        #expect(throws: ProxyTransactionError.journal) { try transaction.start(webPlan, session: UUID()) }
        #expect(backend.commits == 0)
    }
}

@Test func transactionRetainsJournalUntilPublished() throws {
    try withPreferences { backend, transaction, _ in
        let plan = ProxyPlan(http: nil, https: nil, socks: 1080, services: nil, exceptions: [], simple: false)
        try transaction.start(plan, session: UUID())
        #expect(backend.values["b"]?.configuration?["SOCKSPort"] as? Int == 1080)
        backend.publishedRestore = false
        #expect(throws: ProxyTransactionError.recovery) { try transaction.recover() }
        #expect(transaction.pending)
        backend.publishedRestore = true
        try transaction.recover()
        #expect(!transaction.pending)
        #expect(backend.values["b"]?.configuration?["SOCKSPort"] as? Int == 1234)
    }
}

@Test func transactionRestoresNilAndEmptySeparately() throws {
    try withPreferences { backend, transaction, _ in
        backend.values["a"] = ProxySnapshot(present: true, enabled: true, configuration: nil)
        backend.values["b"] = ProxySnapshot(present: true, enabled: true, configuration: [:])
        try transaction.start(webPlan, session: UUID())
        try transaction.recover()
        #expect(backend.values["a"]?.configuration == nil)
        #expect(backend.values["b"]?.configuration?.isEmpty == true)
    }
}

@Test(arguments: ["endpoint", "bypass"])
func externalEditSurvivesPartialRecoveryAndReopen(_ change: String) throws {
    try withPreferences { backend, transaction, directory in
        try transaction.start(webPlan, session: UUID())
        if change == "bypass" { backend.values["a"]?.configuration?["ExceptionsList"] = ["external.test"] }
        else { backend.values["a"]?.configuration?["HTTPPort"] = 1234 }
        backend.failWrite = "b"
        backend.publishedRestore = false
        #expect(throws: ProxyTransactionError.recovery) { try transaction.recover() }
        #expect(try TransactionJournal(directory: directory).load().services.count == 2)
        backend.publishedRestore = true
        #expect(throws: ProxyTransactionError.recovery) { try transaction.recover() }
        #expect(try TransactionJournal(directory: directory).load().services.keys.sorted() == ["b"])
        backend.failWrite = nil
        let reopened = ProxyTransaction(backend: backend, directory: directory)
        let expected: ProxyTransactionError = change == "bypass" ? .bypassChanged : .changed
        #expect(throws: expected) { try reopened.recover() }
        #expect(!reopened.pending)
        if change == "bypass" {
            #expect(backend.values["a"]?.configuration?["ExceptionsList"] as? [String] == ["external.test"])
        } else {
            #expect(backend.values["a"]?.configuration?["HTTPPort"] as? Int == 1234)
        }
    }
}

@Test func restoreRepublishesMergedValuesAfterApplyFailure() throws {
    try withPreferences { backend, transaction, directory in
        backend.selected = ["b"]
        try transaction.start(webPlan, session: UUID())
        backend.values["b"]?.configuration?["ExceptionsList"] = ["external.test"]
        backend.partial = true
        backend.publishedRestore = false
        #expect(throws: ProxyTransactionError.recovery) { try transaction.recover() }
        #expect(backend.values["b"]?.configuration?["HTTPEnable"] as? Int == 0)
        // The next publisher edited the bypass list again before retry.
        backend.values["b"]?.configuration?["ExceptionsList"] = ["later.test"]
        // Saved values survived. Publication only advances on another apply.
        backend.beforeCommit = { [unowned backend] in
            #expect(backend.staged.isEmpty)
            backend.publishedRestore = true
        }
        let reopened = ProxyTransaction(backend: backend, directory: directory)
        #expect(throws: ProxyTransactionError.bypassChanged) { try reopened.recover() }
        #expect(!reopened.pending && backend.publishedRestore)
        #expect(backend.values["b"]?.configuration?["ExceptionsList"] as? [String] == ["later.test"])
    }
}
