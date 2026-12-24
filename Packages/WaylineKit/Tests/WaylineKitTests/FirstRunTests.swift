import Testing
import Foundation
import WaylineDomain
import WaylineApplication
import WaylineSystemProxy

@Test func setupScopedToInstallationAndOwnedFile() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let record = SetupRecord(root: dir, installation: UUID())
    #expect(record.completed == nil)
    try record.finish(.local)
    #expect(record.completed == .local)
    #expect(SetupRecord(root: dir, installation: UUID()).completed == nil)
    let path = dir.appendingPathComponent("setup-v1")
    let watch = InstalledFile(path: path.path)
    #expect(watch.isOriginal)
    try FileManager.default.moveItem(at: path, to: dir.appendingPathComponent("old"))
    try record.finish(.system)
    #expect(record.completed == .system)
    #expect(!watch.isOriginal)
    let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
    #expect((attrs[.posixPermissions] as? Int) == 0o600)
}

@Test func replacementCarriesOnlyCompletedCompatibleSetup() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = SetupRecord(root: root, installation: UUID())
    let id = UUID()
    let next = SetupRecord(root: root, installation: id)
    #expect(try original.transfer(to: id, reusingService: true) == nil)
    try original.finish(.system)
    #expect(try original.transfer(to: id, reusingService: false) == nil)
    #expect(next.completed == nil && original.completed == .system)
    #expect(next.requiresReauthorization)
    #expect(try original.transfer(to: id, reusingService: true) == .system)
    #expect(next.completed == .system && original.completed == nil)
    #expect(try original.transfer(to: UUID(), reusingService: true) == nil)
    try original.finish(.local)
    #expect(try original.transfer(to: id, reusingService: false) == .local)
    #expect(next.completed == .local)
}

@Test func pendingAuthorizationSurvivesReplacementButCannotCompleteSetup() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = SetupRecord(root: root, installation: UUID())
    let id = UUID()
    let next = SetupRecord(root: root, installation: id)
    #expect(!original.requiresReauthorization)
    try original.finish(.local)
    #expect(!next.requiresReauthorization)
    try original.requireReauthorization()
    #expect(original.completed == nil && original.requiresReauthorization)
    #expect(try original.transfer(to: id, reusingService: false) == nil)
    #expect(next.completed == nil && next.requiresReauthorization)
    try next.finish(.system)
    #expect(next.completed == .system && !next.requiresReauthorization)
}

@Test func setupPublicationFailureLeavesOriginalAndNoTemporaryFiles() throws {
    let files = FileManager.default
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let record = SetupRecord(root: root, installation: UUID())
    try record.finish(.local)
    let path = root.appending(path: "setup-v1").path
    try files.setAttributes([.immutable: true], ofItemAtPath: path)
    defer { try? files.setAttributes([.immutable: false], ofItemAtPath: path) }
    #expect(throws: CocoaError.self) { try record.transfer(to: UUID(), reusingService: true) }
    #expect(record.completed == .local)
    #expect(try files.contentsOfDirectory(atPath: root.path) == ["setup-v1"])
    #expect(try files.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
}

@Test func setupSuggestedPortsRejectStaleReport() {
    var proxy = ProxySettings()
    let report = PortReport(listeners: ListenerPorts(proxy), results: [.mixed:.occupied], suggestions: [.mixed:7893])
    #expect(SetupRecord.suggested(report, current: proxy)?.mixedPort.port == 7893)
    proxy.mixedPort.port = 8123
    #expect(SetupRecord.suggested(report, current: proxy) == nil)
}

@Test @MainActor func cleanupStopsAtFirstFailure() async {
    for failure in 0...4 {
        var calls = [Int]()
        func step(_ i: Int) throws {
            calls.append(i)
            if i == failure { throw CancellationError() }
        }
        do {
            try await InstallationCleanup.perform(stop: { try step(0) }, unregister: { try step(1) },
                                                   login: { try step(2) }, remove: { try step(3) })
            #expect(failure == 4)
        } catch { #expect(failure < 4) }
        #expect(calls == Array(0...min(failure, 3)))
    }
}

@Test func dragInstallIdentitySurvivesRelaunchButNotReplacement() throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
    let app = folder.appending(path: "Wayline.app")
    try files.createDirectory(at: app, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: folder) }
    let first = InstalledFile(path: app.path).installationID
    try Data().write(to: app.appending(path: "test"))
    #expect(InstalledFile(path: app.path).installationID == first)
    try files.moveItem(at: app, to: folder.appending(path: "previous"))
    try files.createDirectory(at: app, withIntermediateDirectories: false)
    #expect(InstalledFile(path: app.path).installationID != first)
}

@Test func setupOnlyOffersAnEditablePortForARealConflict() throws {
    let proxy = ProxySettings()
    let ports = ListenerPorts(proxy)
    for result in [PortAvailability.available, .denied, .unknown] {
        #expect(SetupPort(PortReport(listeners: ports, results: [.mixed: result], suggestions: [:]), current: proxy) == nil)
    }
    let report = PortReport(listeners: ports, results: [.mixed: .occupied], suggestions: [.mixed: 7893])
    let edit = try #require(SetupPort(report, current: proxy))
    #expect(edit.suggestion == 7893)
    #expect(edit.candidate("8888", current: proxy)?.mixedPort.port == 8888)
    for bad in ["", "0", "65536", "+8080", "80.0"] { #expect(edit.candidate(bad, current: proxy) == nil) }
    var changed = proxy
    changed.allowLan = true
    #expect(edit.candidate("7893", current: changed) == nil)
    #expect(SetupPort(report, current: changed) == nil)
}
