import Foundation
import Observation

/// Share the app-specific language override with macOS. Previews stay in memory.
@MainActor @Observable
public final class LanguagePreferences {
    public enum Choice: String, Sendable {
        case system
        case simplifiedChinese = "zh-Hans"
        case english = "en"
    }

    private let defaults: UserDefaults?
    private let domain: String?
    private static let key = "AppleLanguages"
    public private(set) var selection: Choice = .system

    public init(defaults: UserDefaults? = nil, domain: String? = Bundle.main.bundleIdentifier) {
        self.defaults = defaults
        self.domain = domain
        refresh()
    }

    public func refresh() {
        guard let defaults, let domain else { return }
        // Reading the merged defaults would mistake inherited system languages for an override.
        let languages = defaults.persistentDomain(forName: domain)?[Self.key] as? [String]
        guard let first = languages?.first else {
            selection = .system
            return
        }
        let language = Locale.Language(identifier: first)
        switch language.languageCode {
        case .english: selection = .english
        case .chinese where language.script == .hanSimplified: selection = .simplifiedChinese
        default: selection = .system
        }
    }

    public func choose(_ choice: Choice) {
        if choice == .system {
            defaults?.removeObject(forKey: Self.key)
        } else {
            defaults?.set([choice.rawValue], forKey: Self.key)
        }
        selection = choice
    }
}
