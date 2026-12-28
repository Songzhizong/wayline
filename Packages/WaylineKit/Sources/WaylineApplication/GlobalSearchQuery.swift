import Foundation

/// Rank literal names before aliases and abbreviated, ordered character matches.
public struct GlobalSearchQuery: Sendable {
    public enum Match: Int, Sendable { case exact, prefix, contains, fuzzy }
    private let term: String

    public init(_ text: String) {
        term = Self.fold(text)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                     locale: Locale(identifier: "en_US_POSIX")).filter { !$0.isWhitespace }
    }

    public func match(_ name: String) -> Match? {
        guard !term.isEmpty else { return nil }
        let text = Self.fold(name)
        if text == term { return .exact }
        if text.hasPrefix(term) { return .prefix }
        if text.contains(term) { return .contains }
        // Avoid incidental abbreviations inside unrelated, long setting titles.
        guard term.first == text.first else { return nil }
        var tail = text[...]
        for letter in term {
            guard let index = tail.firstIndex(of: letter) else { return nil }
            tail = tail[tail.index(after: index)...]
        }
        return .fuzzy
    }
}
