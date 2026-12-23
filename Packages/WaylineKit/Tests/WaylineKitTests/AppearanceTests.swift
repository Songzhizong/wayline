import Foundation
import Testing
import WaylineDomain
import WaylinePersistence

@Test func appearanceRates() {
    var value = AppSettings.Appearance()
    #expect(value.rate(0.125) == "125 KB/s")
    value.bits = true
    #expect(value.rate(0.125) == "1.0 Mb/s")
    #expect(value.rate(4, axis: true) == "32 Mb/s")
    value.scale = .kilo
    #expect(value.rate(1) == "8000 Kb/s")
    value.scale = .mega
    #expect(value.rate(0.5) == "4.0 Mb/s")
    #expect(value.rate(.nan) == "—")
}

@Test func compactMenuRates() {
    var value = AppSettings.Appearance()
    #expect(value.menuRate(0.000027) == "0KB/s")
    #expect(value.menuRate(0.0129) == "12KB/s")
    #expect(value.menuRate(1.26) == "1.3MB/s")
    #expect(value.menuRate(.nan) == "—")
    value.bits = true
    #expect(value.menuRate(0.125) == "1.0Mb/s")
    value.scale = .kilo
    #expect(value.menuRate(1) == "8000Kb/s")
    #expect(value.menuRate(2) == "16.0Mb/s")
    value.scale = .mega
    #expect(value.menuRate(0.5) == "4.0Mb/s")
}

@Test func appearanceFileCompatibility() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let files = SettingsFiles(directory: root)
    let old = #"{"schemaVersion":1,"appearance":{"showsRates":false,"showRoutes":false,"order":["routes","activity"],"historySeconds":900}}"#
    try Data(old.utf8).write(to: root.appending(path: "settings.json"))
    var settings = try files.loadSettings()
    #expect(!settings.appearance.showsRates)
    #expect(settings.appearance.scheme == .system)
    settings.appearance.scheme = .dark
    settings.appearance.showsNode = true
    settings.appearance.reduceTransparency = true
    try files.saveSettings(settings, login: nil)
    #expect(try files.loadSettings() == settings)
    settings.appearance.refreshSeconds = 0
    settings.appearance.normalize()
    #expect(settings.appearance.refreshSeconds == 1)
    let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "settings.json")))
    let appearance = try #require((saved as? [String: Any])?["appearance"] as? [String: Any])
    #expect(appearance["showRoutes"] == nil && appearance["order"] == nil && appearance["historySeconds"] == nil)
}

@Test func remainingSubscriptionUsage() {
    #expect(Subscription.Usage(1, of: 0).remaining == nil)
    #expect(Subscription.Usage(8, of: 6).remaining == 0)
    #expect(Subscription.Usage(1.5, of: 6).remaining == 4.5)
}
