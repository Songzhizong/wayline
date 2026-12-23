import Foundation

/// A single rollback copy, never a second discoverable application bundle.
enum UpdateArchive {
    static func save(app: URL, root: URL, requirement: String) throws {
        let fm = FileManager.default
        let target = root.appending(path: "Previous-Wayline.zip")
        let temporary = root.appending(path: ".update-\(UUID().uuidString)")
        guard app.lastPathComponent == "Wayline.app",
              try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileReadNoPermission)
        }
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temporary) }
        let zip = temporary.appending(path: "Wayline.zip")
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "--all-architectures",
                                      "-R=" + requirement, app.path])
        let original = try app.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        try run("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--keepParent", app.path, zip.path])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: zip.path)
        try run("/usr/bin/unzip", ["-tqq", zip.path])
        let current = try app.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        guard let original, original.isEqual(current), rename(zip.path, target.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
