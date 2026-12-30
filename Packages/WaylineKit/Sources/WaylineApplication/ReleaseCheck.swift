import Foundation

public enum ReleaseCheck: Equatable, Sendable {
    case current, newer(String), unavailable, invalidVersion, rateLimited, failed

    case installable(tag: String, image: String)

    public static func evaluate(local: String, status: Int, data: Data, chip: String? = nil) -> Self {
        struct Asset: Decodable { let name: String }
        struct Release: Decodable {
            let tag_name: String
            let draft, prerelease: Bool
            let assets: [Asset]?
        }
        switch status {
        case 404: return .unavailable
        case 429: return .rateLimited
        case 200: break
        default: return .failed
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data) else { return .failed }
        guard !release.draft, !release.prerelease else { return .unavailable }
        guard let installed = version(local), let published = version(release.tag_name) else { return .invalidVersion }
        guard installed.lexicographicallyPrecedes(published) else { return .current }
        let number = published.map(String.init).joined(separator: ".")
        if let chip, release.tag_name == "v" + number {
            let prefix = "Wayline-" + number + "-"
            let suffix = "-" + chip + ".dmg"
            let images = (release.assets ?? []).map(\.name).filter { name in
                if name == "Wayline-" + number + suffix { return true }
                guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
                let build = name.dropFirst(prefix.count).dropLast(suffix.count)
                return !build.isEmpty && build.allSatisfy { $0.isASCII && $0.isNumber }
            }
            if images.count == 1 { return .installable(tag: release.tag_name, image: images[0]) }
        }
        return .newer(release.tag_name)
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
