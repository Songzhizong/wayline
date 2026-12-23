import Foundation
import WaylineApplication
import WaylineMock
import WaylinePersistence

private enum Failure: Error { case persistence, latency, unsupportedVersion }

func favoritesSurviveReopen() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let service = NodeService(nodes: MockEngine.nodes, repository: JSONFavorites(directory: dir), engine: MockEngine())
    let initial = try await service.favorites()
    guard initial.isEmpty else { throw Failure.persistence }
    let node = service.nodes[0]
    let updated = try await service.toggling(node, in: initial)
    guard updated == [node.id] else { throw Failure.persistence }
    let reopened = try await JSONFavorites(directory: dir).load()
    guard reopened == updated else { throw Failure.persistence }
    let removed = try await service.toggling(node, in: reopened)
    guard removed.isEmpty else { throw Failure.persistence }
}

func simulatedLatency() async throws {
    let engine = MockEngine()
    guard try await engine.latencyMilliseconds(for: MockEngine.nodes[0]) == 48,
          let offline = MockEngine.nodes.first(where: { $0.id == "de" }),
          try await engine.latencyMilliseconds(for: offline) == nil else { throw Failure.latency }
}

func rejectsUnknownVersion() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("favorites.json")
    let data = Data(#"{"version":999,"favorites":[]}"#.utf8)
    try data.write(to: file)
    do {
        _ = try await JSONFavorites(directory: dir).load()
        throw Failure.unsupportedVersion
    } catch is CocoaError {
        guard try Data(contentsOf: file) == data else { throw Failure.persistence }
    }
}
