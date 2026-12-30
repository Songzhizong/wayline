import Foundation
import WaylineDomain

public struct DNSFiles: Sendable {
    private let file: URL
    public init(root: URL) { file = root.appending(path: "DNS/settings.json") }
    public func read() throws -> DNSSettings {
        guard FileManager.default.fileExists(atPath: file.path) else { return DNSSettings() }
        let result = try JSONDecoder().decode(DNSSettings.self, from: Data(contentsOf: file))
        try result.validate(stored: true)
        return result
    }
    public func save(_ settings: DNSSettings) throws {
        // An editor can only fix one part of an old file at a time. Compare
        // exact fields with the file being replaced, never with a supplied draft.
        let remaining = try settings.validate(stored: true)
        if !remaining.isEmpty {
            let existing = try read().validate(stored: true)
            if !remaining.isStrictSubset(of: existing) { try settings.validate() }
        }
        try PrivateFiles.write(JSONEncoder().encode(settings), to: file)
    }
}
