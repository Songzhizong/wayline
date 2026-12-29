import Foundation
import Testing
import WaylineDomain
import WaylineApplication
import WaylinePersistence

@Test func kernelValidation() throws {
    var value = KernelSettings()
    value.sniffer.mode = .custom
    value.speedTest.url = "https://speed.example.org/204?x=1"
    let valid = try value.validated(force: " Example.org\nexample.org\n*.test", skip: "+.local")
    #expect(valid.sniffer.forceDomains == ["example.org", "*.test"])
    #expect(!valid.redactedPreview.contains("example.org"))
    #expect(!valid.redactedPreview.contains(value.speedTest.url))
    for invalid in ["file:///tmp/test", "https://user@example.org",
                    "http://example.org/#test", "https://example.org:70000", "http://example.org:0",
                    "https://example.org/" + String(repeating: "x", count: 4096)] {
        value.speedTest.url = invalid
        #expect(throws: KernelSettings.Issue.self) { try value.validated(force: "", skip: "") }
    }
    value = KernelSettings()
    value.sniffer.mode = .custom
    for bad in ["example.org", "https://x", "a..b", "*."] {
        #expect(throws: KernelSettings.Issue.self) { try value.validated(force: bad, skip: "EXAMPLE.ORG") }
    }
    value.speedTest.fastMilliseconds = value.speedTest.slowMilliseconds
    #expect(throws: KernelSettings.Issue.self) { try value.validated(force: "", skip: "") }
    value = KernelSettings()
    value.sniffer.mode = .custom
    value.sniffer.http = false
    value.sniffer.tls = false
    value.sniffer.quic = false
    #expect(throws: KernelSettings.Issue.self) { try value.validated(force: "", skip: "") }
}

@Test func snifferModeMigrationAndBackup() throws {
    #expect(KernelSettings().sniffer.mode == .automatic)
    for enabled in [false, true] {
        let legacy = Data(#"{"schemaVersion":1,"kernel":{"sniffer":{"enabled":\#(enabled),"http":false,"skipDomains":["example.org"]}}}"#.utf8)
        let settings = try SettingsArchive.readSettings(legacy).settings
        #expect(settings.kernel.sniffer.mode == (enabled ? .custom : .automatic))
        #expect(!settings.kernel.sniffer.http)
        #expect(settings.kernel.sniffer.skipDomains == ["example.org"])
    }
    let old = Data(#"{"enabled":true,"http":true,"tls":false,"quic":false,"overrideDestination":true,"forceDomains":[],"skipDomains":[]}"#.utf8)
    let decoded = try JSONDecoder().decode(KernelSettings.Sniffer.self, from: old)
    #expect(decoded.mode == .custom && decoded.overrideDestination)
    for mode in [KernelSettings.Sniffer.Mode.automatic, .off, .custom] {
        var settings = AppSettings()
        settings.kernel.sniffer.mode = mode
        let backup = try SettingsArchive(settings: settings).plainSettings()
        #expect(try SettingsArchive.readSettings(backup).settings.kernel.sniffer.mode == mode)
    }
}

@Test @MainActor func snifferHiddenOptionsStayInactiveUntilCustom() throws {
    let editor = KernelEditor(store: SettingsStore()) { [] }
    editor.draft.sniffer.mode = .custom
    editor.draft.sniffer.http = false
    editor.force = "unfinished domain"
    editor.skip = "example.org"
    #expect(editor.saveIssue != nil)
    for mode in [KernelSettings.Sniffer.Mode.off, .automatic] {
        editor.draft.sniffer.mode = mode
        editor.save()
        #expect(editor.store.settings.kernel.sniffer.mode == mode)
        #expect(editor.issue == nil && !editor.changed)
        editor.draft.sniffer.mode = .custom
        #expect(!editor.draft.sniffer.http && editor.skip == "example.org")
        #expect(editor.force == "unfinished domain" && editor.saveIssue != nil)
    }
    editor.force = "example.org"
    #expect(editor.saveIssue != nil)
    editor.force = "login.example.org"
    editor.save()
    #expect(editor.store.settings.kernel.sniffer.mode == .custom)
}

@Test func speedTestResultInvalidationUsesEffectiveRequest() {
    let saved = KernelSettings()
    var draft = saved
    draft.speedTest.concurrency = 1
    #expect(draft.runtimeSettings == saved.runtimeSettings)
    draft.speedTest.url = " " + KernelSettings.SpeedTest.defaultURL + " "
    draft.speedTest.scope = .all
    #expect(draft.hasSameMeasurementSettings(as: saved))
    draft.speedTest.timeout += 1
    #expect(!draft.hasSameMeasurementSettings(as: saved))
    draft.speedTest.timeout = saved.speedTest.timeout
    draft.speedTest.url = "https://speed.example.org/204"
    #expect(!draft.hasSameMeasurementSettings(as: saved))
}

@Test func speedTestAddress() throws {
    let fallback = "http://cp.cloudflare.com/generate_204"
    var value = KernelSettings()
    #expect(value.speedTest.url.isEmpty)
    #expect(value.speedTest.effectiveURL == fallback)
    for address in ["", "  \n", fallback, "http://speed.example.org:8080/probe",
                    "https://speed.example.org/check", "https://www.gstatic.com/generate_204"] {
        value.speedTest.url = "  " + address + "  "
        let expected = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let validated = try value.validated(force: "", skip: "")
        #expect(validated.speedTest.url == expected)
        #expect(validated.speedTest.effectiveURL == (expected.isEmpty ? fallback : expected))
    }
}

@Test @MainActor func kernelRoundTrip() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(#"{"schemaVersion":1,"tun":{"mtu":1400}}"#.utf8).write(to: root.appending(path: "settings.json"))
    let files = SettingsFiles(directory: root)
    let store = SettingsStore(repository: files)
    let editor = KernelEditor(store: store) { ["en0"] }
    #expect(editor.draft == KernelSettings())
    #expect(editor.draft.processMode == .always)
    editor.refresh()
    #expect(editor.interfaces == ["en0"])
    editor.draft.ipv6 = false
    editor.draft.processMode = .strict
    editor.draft.geo.geoIP = "https://example.org/db"
    editor.draft.speedTest.automatic = true
    editor.draft.speedTest.url = "http://speed.example.org/check"
    editor.draft.sniffer.mode = .custom
    editor.force = "example.org"
    editor.skip = "EXAMPLE.ORG"
    editor.save()
    #expect(editor.issue != nil && editor.changed)
    #expect(try files.loadSettings().kernel == KernelSettings())
    editor.skip = ""
    store.update { $0.appearance.bits = true }
    editor.save()
    let result = try files.loadSettings()
    #expect(result.kernel == editor.draft)
    #expect(result.kernel.processMode == .strict)
    #expect(result.kernel.sniffer.forceDomains == ["example.org"])
    #expect(result.tun.mtu == 1400 && result.appearance.bits)
    #expect(!editor.changed)
    editor.draft.speedTest.url = ""
    editor.save()
    let cleared = try files.loadSettings().kernel.speedTest
    #expect(cleared.url.isEmpty)
    #expect(cleared.effectiveURL == KernelSettings.SpeedTest.defaultURL)
    editor.load(KernelSettings())
    editor.save()
    #expect(try files.loadSettings().kernel == KernelSettings())
}

@Test func speedTestConcurrencyMigration() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let files = SettingsFiles(directory: root)
    let url = root.appending(path: "settings.json")
    #expect(try files.loadSettings().kernel.speedTest.concurrency == 32)
    for (old, expected) in [(3, 3), (5, 32), (20, 20), (32, 32)] {
        try Data(#"{"schemaVersion":1,"kernel":{"speedTest":{"concurrency":\#(old)}}}"#.utf8).write(to: url)
        #expect(try files.loadSettings().kernel.speedTest.concurrency == expected)
    }
    try Data(#"{"schemaVersion":1,"kernel":{"speedTest":{"concurrency":5,"url":"https://www.gstatic.com/generate_204"}}}"#.utf8).write(to: url)
    let legacy = try files.loadSettings().kernel.speedTest
    #expect(legacy.concurrency == 32)
    #expect(legacy.effectiveURL == "https://www.gstatic.com/generate_204")
    for (old, timeout, expected) in [(20, 5, 32), (20, 10, 20), (5, 5, 5), (64, 5, 64)] {
        try Data(#"{"schemaVersion":1,"kernel":{"speedTest":{"concurrencyVersion":2,"concurrency":\#(old),"timeout":\#(timeout)}}}"#.utf8).write(to: url)
        let speed = try files.loadSettings().kernel.speedTest
        #expect(speed.concurrency == expected)
        #expect(speed.timeout == timeout)
    }
    var settings = try files.loadSettings()
    settings.kernel.speedTest.timeout = 5
    for value in [5, 20] {
        settings.kernel.speedTest.concurrency = value
        try files.saveSettings(settings, login: nil)
        #expect(try files.loadSettings().kernel.speedTest.concurrency == value)
    }
}

@Test func latencyThresholdBoundaries() {
    var speed = KernelSettings().speedTest
    #expect(speed.latencyLevel(milliseconds: 300) == .fast)
    #expect(speed.latencyLevel(milliseconds: 301) == .medium)
    #expect(speed.latencyLevel(milliseconds: 799) == .medium)
    #expect(speed.latencyLevel(milliseconds: 800) == .slow)
    speed.fastMilliseconds = 50
    speed.slowMilliseconds = 150
    #expect(speed.latencyLevel(milliseconds: 50) == .fast)
    #expect(speed.latencyLevel(milliseconds: 51) == .medium)
    #expect(speed.latencyLevel(milliseconds: 150) == .slow)
}

@Test func latencyThresholdMigration() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let files = SettingsFiles(directory: root)
    let url = root.appending(path: "settings.json")
    for (fast, slow, expectedFast, expectedSlow) in [(100, 300, 300, 800), (75, 300, 75, 300), (100, 450, 100, 450)] {
        try Data(#"{"schemaVersion":1,"kernel":{"speedTest":{"concurrency":12,"fastMilliseconds":\#(fast),"slowMilliseconds":\#(slow)}}}"#.utf8).write(to: url)
        let speed = try files.loadSettings().kernel.speedTest
        #expect(speed.fastMilliseconds == expectedFast)
        #expect(speed.slowMilliseconds == expectedSlow)
        #expect(speed.concurrency == 12)
    }
    var settings = try files.loadSettings()
    settings.kernel.speedTest.fastMilliseconds = 100
    settings.kernel.speedTest.slowMilliseconds = 300
    try files.saveSettings(settings, login: nil)
    #expect(try files.loadSettings().kernel.speedTest == settings.kernel.speedTest)
}

@Test func automaticTestScheduleCombinesTriggers() {
    var test = KernelSettings().speedTest
    test.onLaunch = true
    test.automatic = true
    test.intervalMinutes = 1
    var schedule = SpeedTestSchedule()
    let time = Date()
    func take(_ delta: TimeInterval) -> Bool { schedule.take(test, at: time.addingTimeInterval(delta)) }
    #expect(take(0))
    #expect(!take(0))
    schedule.networkChanged(at: time.addingTimeInterval(56))
    schedule.networkChanged(at: time.addingTimeInterval(57))
    #expect(!take(59))
    #expect(take(60))
    #expect(!take(61))
    #expect(take(120))
    test.onNetworkChange = false
    test.automatic = false
    schedule.networkChanged(at: time.addingTimeInterval(121))
    #expect(!take(300))
}
