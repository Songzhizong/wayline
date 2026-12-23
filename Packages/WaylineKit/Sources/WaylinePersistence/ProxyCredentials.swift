import Foundation
import Synchronization
import WaylineDomain

protocol ProxyCredentialStorage: Sendable {
    func add(_ data: Data, id: UUID) throws
    func read(_ id: UUID, interactive: Bool) throws -> Data
    func remove(_ id: UUID) throws
}

final class ProxyCredentials: Sendable {
    let storage: any ProxyCredentialStorage
    private let pending = Mutex(Set<UUID>())

    init(_ storage: any ProxyCredentialStorage) { self.storage = storage }

    func login(_ id: UUID, interactive: Bool) throws -> ProxyLogin {
        let data = try storage.read(id, interactive: interactive)
        guard let value = try? JSONDecoder().decode(ProxyLogin.self, from: data),
              let validated = try? ProxyLogin(username: value.username, password: value.password),
              value == validated else { throw CredentialFailure.corrupt }
        return validated
    }

    var needsCleanup: Bool { pending.withLock { !$0.isEmpty } }

    func remove(_ id: UUID) {
        do {
            try storage.remove(id)
            pending.withLock { _ = $0.remove(id) }
        } catch {
            pending.withLock { _ = $0.insert(id) }
        }
    }

    func retry(excluding current: UUID?) {
        for id in pending.withLock({ $0 }) where id != current { remove(id) }
    }
}
