import Testing
import Foundation
import WaylineDomain
import WaylineApplication
import WaylinePersistence

@Test func proxyBypassValidation() throws {
    let input = " localhost \r\n\nLOCALHOST\n*.local\n192.168.0.0/16\n::1\nfd00::/8"
    #expect(try BypassSettings.parse(input) == ["localhost", "*.local", "192.168.0.0/16", "::1", "fd00::/8"])
    #expect(try BypassSettings.parse("  ") == [])
    for bad in ["*", "example.org:443", "https://example.org", "10.0.0.1/33", "::/129", "foo bar", "x..y", "256.1.2.3", "/"] {
        #expect(throws: BypassSettings.InvalidEntry.self) { try BypassSettings.parse(bad) }
    }
}

@Test @MainActor func systemProxyRoundTrip() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = SettingsFiles(directory: root)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(#"{"schemaVersion":1,"captureMode":"本地端口"}"#.utf8).write(to: root.appending(path: "settings.json"))
    let store = SettingsStore(repository: files)
    let capture = CaptureEditor(store: store) { [.init(id: "a", name: "Test")] }
    let editor = capture.system
    editor.refresh()
    #expect(editor.draft == SystemProxySettings())
    editor.draft.automatic = false
    #expect(editor.issue != nil)
    editor.draft.serviceIDs = ["gone"]
    #expect(editor.issue != nil)
    editor.draft.serviceIDs = ["a"]
    editor.draft.socks = false
    editor.draft.reapplyOnChange = false
    editor.draft.conflictPolicy = .relinquish
    capture.text = "invalid URL"
    capture.save()
    #expect(store.settings.systemProxy == SystemProxySettings())
    capture.text = "example.org\nEXAMPLE.ORG"
    store.update { $0.appearance.bits = true }
    capture.save()
    #expect(!editor.changed)
    let saved = try files.loadSettings()
    #expect(saved.appearance.bits)
    #expect(saved.captureMode == "系统代理")
    #expect(saved.bypass.bypassList == ["example.org"])
    #expect(saved.systemProxy == editor.draft)
    #expect(!saved.systemProxy.socks)
    editor.load(SystemProxySettings())
    capture.save()
    #expect(try files.loadSettings().systemProxy == SystemProxySettings())
}

@Test func systemProxyPortRequirements() {
    var ports = ProxySettings()
    var system = SystemProxySettings()
    ports.mixedPort.enabled = false
    #expect(system.issue(ports: ports) != nil)
    ports.httpPort.enabled = true
    #expect(system.issue(ports: ports) != nil)
    system.socks = false
    #expect(system.issue(ports: ports) == nil)
    system.socks = true
    ports.socksPort.enabled = true
    #expect(system.issue(ports: ports) == nil)
    system.socks = false
    system.http = false
    system.https = false
    #expect(system.issue(ports: ports) != nil)
}

@Test @MainActor func sharedBypassMigrationAndDrafts() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let legacy = Data(#"{"schemaVersion":1,"systemProxy":{"excludeSimpleHostnames":false,"bypassList":["*.old.test"]}}"#.utf8)
    let url = root.appending(path: "settings.json")
    try legacy.write(to: url)
    let files = SettingsFiles(directory: root)
    let store = SettingsStore(repository: files)
    let capture = CaptureEditor(store: store) { [] }
    #expect(!capture.excludeSimpleHostnames && capture.text == "*.old.test")
    #expect(try SettingsArchive.readSettings(legacy).settings.bypass == store.settings.bypass)
    capture.system.draft.https = false
    capture.text = "a.test, *.local; ::1\r\n, A.TEST；192.168.0.0/16，; "
    store.selectCapture(.tun)
    capture.excludeSimpleHostnames = true
    capture.tun.mtu = "bad"
    capture.save()
    #expect(try files.loadSettings().bypass.bypassList == ["*.old.test"])
    capture.tun.mtu = "1400"
    capture.save()
    let saved = try files.loadSettings()
    #expect(saved.bypass.bypassList == ["a.test", "*.local", "::1", "192.168.0.0/16"])
    #expect(saved.bypass.excludeSimpleHostnames && !saved.systemProxy.https && saved.tun.mtu == 1400)
    #expect(!capture.changed)
    store.selectCapture(.system)
    #expect(capture.text == saved.bypass.bypassList.joined(separator: "\n"))
    capture.text = "ok.test;https://bad.test"
    #expect(capture.issue != nil)
    capture.discard()
    #expect(!capture.changed)
    capture.text = ""
    capture.save()
    #expect(try files.loadSettings().bypass.bypassList.isEmpty)
    let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    #expect((json["systemProxy"] as? [String: Any])?["bypassList"] == nil)
}

@Test @MainActor func sharedLANAndIndependentCaptureEditing() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = SettingsFiles(directory: root)
    let store = SettingsStore(repository: files)
    let editor = CaptureEditor(store: store) { [] }
    #expect(editor.bypassLAN)
    editor.bypassLAN = false
    editor.tun.included = "10.0.0.0/8"
    editor.tun.excluded = "10.0.0.0/8"
    editor.system.draft.https = false
    editor.save()
    #expect(store.settings == AppSettings())
    editor.tun.excluded = "10.0.0.0/24"
    editor.save()
    let saved = try files.loadSettings()
    #expect(saved.captureMode == "系统代理" && !saved.bypass.bypassLAN)
    #expect(saved.tun.routeAddress == ["10.0.0.0/8"] && saved.tun.routeExcludeAddress == ["10.0.0.0/24"])
    #expect(!saved.systemProxy.https && !editor.changed)
    store.selectCapture(.tun)
    editor.system.draft.https = true
    editor.save()
    let reopened = try files.loadSettings()
    #expect(reopened.captureMode == "TUN" && reopened.systemProxy.https && !reopened.bypass.bypassLAN)
    editor.bypassLAN = true
    editor.discard()
    #expect(!editor.bypassLAN)
}

@Test func migrateLANPreference() throws {
    for json in [#"{"schemaVersion":1,"tun":{"bypassLAN":false}}"#,
                 #"{"schemaVersion":1,"bypass":{"bypassList":[]},"tun":{"bypassLAN":false}}"#] {
        let archive = try SettingsArchive.readSettings(Data(json.utf8))
        #expect(!archive.settings.bypass.bypassLAN)
        let saved = try #require(JSONSerialization.jsonObject(with: archive.plainSettings()) as? [String: Any])
        #expect((saved["tun"] as? [String: Any])?["bypassLAN"] == nil)
        #expect((saved["bypass"] as? [String: Any])?["bypassLAN"] as? Bool == false)
    }
    let current = Data(#"{"schemaVersion":1,"bypass":{"bypassLAN":true},"tun":{"bypassLAN":false}}"#.utf8)
    #expect(try SettingsArchive.readSettings(current).settings.bypass.bypassLAN)
}


@Test @MainActor func backgroundDiscoveryDistinguishesEmptyAndUnavailable() async {
    let store = SettingsStore()
    let system = SystemProxyEditor(store: store) {
        #expect(!Thread.isMainThread)
        return []
    }
    let kernel = KernelEditor(store: store) {
        #expect(!Thread.isMainThread)
        throw CocoaError(.fileReadUnknown)
    }
    await system.refreshInBackground()
    await kernel.refreshInBackground()
    #expect(system.serviceIDs == [])
    #expect(kernel.interfaceNames == nil)
}

@Test func proxyConflictPreferences() throws {
    typealias Policy = SystemProxySettings.ConflictPolicy
    #expect(SystemProxySettings().conflictPolicy == .resume)
    #expect(try JSONDecoder().decode(Policy.self, from: Data(#""notify""#.utf8)) == .resume)
    for policy in [Policy.resume, .maintain, .relinquish] {
        var settings = SystemProxySettings()
        settings.conflictPolicy = policy
        #expect(try JSONDecoder().decode(SystemProxySettings.self, from: JSONEncoder().encode(settings)) == settings)
    }
}
