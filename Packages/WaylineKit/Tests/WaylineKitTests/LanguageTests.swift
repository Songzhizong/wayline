import Foundation
import Testing
import WaylineApplication

@Test @MainActor func interfaceLanguageOverridesOnlyThisApp() throws {
    let domain = "WaylineTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    func launch() -> LanguagePreferences { LanguagePreferences(defaults: defaults, domain: domain) }

    let preferences = launch()
    #expect(preferences.selection == .system)
    for choice in [LanguagePreferences.Choice.english, .simplifiedChinese] {
        preferences.choose(choice)
        #expect(defaults.stringArray(forKey: "AppleLanguages") == [choice.rawValue])
        #expect(launch().selection == choice)
    }
    defaults.set(["en-US"], forKey: "AppleLanguages")
    preferences.refresh()
    #expect(preferences.selection == .english)
    preferences.choose(.system)
    #expect(defaults.persistentDomain(forName: domain)?["AppleLanguages"] == nil)
    #expect(launch().selection == .system)
}

@Test @MainActor func interfaceLanguagePreviewIsInMemory() {
    let preview = LanguagePreferences()
    preview.choose(.english)
    preview.refresh()
    #expect(preview.selection == .english)
    #expect(LanguagePreferences().selection == .system)
}
