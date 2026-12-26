import Foundation

/// Preserve all installation files on any unresolved network or service error.
@MainActor public enum InstallationCleanup {
    public static func perform(stop: () async throws -> Void,
                               unregister: () async throws -> Void,
                               login: () async throws -> Void,
                               remove: () throws -> Void) async throws {
        try await stop()
        try await unregister()
        try await login()
        try remove()
    }
}
