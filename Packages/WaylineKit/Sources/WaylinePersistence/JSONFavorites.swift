import Foundation
import WaylineApplication

public actor JSONFavorites: FavoriteRepository {
    private struct Document: Codable {
        let version: Int
        let favorites: [String]
    }

    private let url: URL

    public init(directory: URL) {
        url = directory.appendingPathComponent("favorites.json")
    }

    public func load() throws -> Set<String> {
        do {
            let doc = try JSONDecoder().decode(Document.self, from: Data(contentsOf: url))
            guard doc.version == 1 else { throw CocoaError(.fileReadUnsupportedScheme) }
            return Set(doc.favorites)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    public func save(_ ids: Set<String>) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Document(version: 1, favorites: ids.sorted()))
        try PrivateFiles.write(data, to: url)
    }
}
