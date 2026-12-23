import Foundation
import WaylineDomain

public struct DNSFiles: Sendable {
    private let file: URL
    public init(root: URL) { file = root.appending(path: "DNS/settings.json") }
    public func read() throws -> DNSSettings {
        guard FileManager.default.fileExists(atPath: file.path) else { return DNSSettings() }
        let result = try JSONDecoder().decode(DNSSettings.self, from: Data(contentsOf: file))
        try result.validate()
        return result
    }
    public func save(_ settings: DNSSettings) throws {
        try settings.validate()
        try PrivateFiles.write(JSONEncoder().encode(settings), to: file)
    }
}
