import Foundation

public enum ReleaseCheck: Equatable, Sendable {
    case current, newer(String), unavailable, invalidVersion, rateLimited, failed

    public static func evaluate(local: String, status: Int, data: Data) -> Self {
        struct Release: Decodable { let tag_name: String; let draft: Bool; let prerelease: Bool }
        switch status {
        case 404: return .unavailable
        case 429: return .rateLimited
        case 200: break
        default: return .failed
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data) else { return .failed }
        guard !release.draft, !release.prerelease else { return .unavailable }
        guard let installed = version(local), let published = version(release.tag_name) else { return .invalidVersion }
        return installed.lexicographicallyPrecedes(published) ? .newer(release.tag_name) : .current
    }

    private static func version(_ value: String) -> [Int]? {
        let text = value.first == "v" || value.first == "V" ? value.dropFirst() : value[...]
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var result = [0, 0, 0]
        for (index, part) in parts.enumerated() {
            guard part.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(part) else { return nil }
            result[index] = n
        }
        return result
    }
}
