import Foundation
import WaylineDomain

public enum SetupMode: String, Sendable { case system, local }

public struct SetupRecord: Sendable {
    private let file: URL
    private let installation: UUID
    public init(root: URL, installation: UUID) {
        file = root.appendingPathComponent("setup-v1")
        self.installation = installation
    }
    public var completed: SetupMode? {
        guard let content = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let fields = content.components(separatedBy: "\n")
        guard fields.count == 2, fields[0] == installation.uuidString else { return nil }
        return SetupMode(rawValue: fields[1])
    }
    public func finish(_ mode: SetupMode) throws {
        try Data((installation.uuidString + "\n" + mode.rawValue).utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public static func suggested(_ report: PortReport, current: ProxySettings) -> ProxySettings? {
        guard report.listeners == ListenerPorts(current), !report.suggestions.isEmpty else { return nil }
        var copy = current
        for (kind, port) in report.suggestions {
            switch kind {
            case .mixed: copy.mixedPort.port = port
            case .http: copy.httpPort.port = port
            case .socks: copy.socksPort.port = port
            }
        }
        guard (try? copy.validate()) != nil else { return nil }
        return copy
    }
}

public struct SetupPort: Equatable, Sendable {
    public let original: ProxySettings
    public let suggestion: Int
    public init?(_ report: PortReport, current: ProxySettings) {
        guard current.mixedPort.enabled, report.listeners == ListenerPorts(current),
              report.results[.mixed] == .occupied else { return nil }
        original = current
        suggestion = report.suggestions[.mixed] ?? current.mixedPort.port
    }

    public func candidate(_ text: String, current: ProxySettings) -> ProxySettings? {
        guard current == original, text.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = Int(text), (1...65535).contains(port) else { return nil }
        var next = current
        next.mixedPort.port = port
        return (try? next.validate()) == nil ? nil : next
    }
}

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
