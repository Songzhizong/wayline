import Foundation

public enum SetupMode: String, Sendable { case system, local }

public struct SetupRecord: Sendable {
    private let file: URL
    private let installation: UUID
    public init(root: URL, installation: UUID) {
        file = root.appendingPathComponent("setup-v1")
        self.installation = installation
    }
    private var stored: (id: UUID, value: String)? {
        guard let content = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let fields = content.components(separatedBy: "\n")
        guard fields.count == 2, let id = UUID(uuidString: fields[0]) else { return nil }
        return (id, fields[1])
    }

    public var completed: SetupMode? {
        guard let stored, stored.id == installation else { return nil }
        return SetupMode(rawValue: stored.value)
    }

    // Finder replacements have no destination ID at preparation time. This marker
    // can only require setup, never certify a different installation.
    public var requiresReauthorization: Bool {
        guard let stored else { return false }
        return stored.value == "reauthorize" ||
            (stored.id != installation && stored.value == SetupMode.system.rawValue)
    }

    public func requireReauthorization() throws {
        try write("reauthorize")
    }

    public func finish(_ mode: SetupMode) throws {
        try write(mode.rawValue)
    }

    private func write(_ value: String) throws {
        let tmp = file.deletingLastPathComponent().appending(path: ".setup-" + UUID().uuidString)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { unlink(tmp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        try handle.write(contentsOf: Data((installation.uuidString + "\n" + value).utf8))
        try handle.close()
        guard rename(tmp.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Only a verified replacement may carry setup across installation IDs.
    public func transfer(to next: UUID, reusingService: Bool) throws -> SetupMode? {
        guard let mode = completed, mode == .local || reusingService else { return nil }
        try SetupRecord(root: file.deletingLastPathComponent(), installation: next).finish(mode)
        return mode
    }
}
