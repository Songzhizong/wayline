import Foundation

/// Both installers pin the service they verified. The launch arguments never select a proxy mode.
enum UpdateLaunch {
    // The local installer is not an XPC peer. Run only the pinned app at its
    // final location, before opening the GUI (also on rollback).
    static let syncKey = "--wayline-sync-core"

    struct CoreSync {
        let installation: UUID
        let appRequirement: String

        func run(in app: URL) throws {
            try UpdateArchive.run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "--all-architectures",
                                                        "-R=" + appRequirement, app.path])
            try UpdateArchive.run(app.appending(path: "Contents/MacOS/Wayline").path,
                                  [syncKey, installation.uuidString])
        }
    }

    private static let serviceKey = "-WaylineUpdateService"

    static func arguments(for app: URL, service: UUID?) -> [String] {
        guard let service else { return [app.path] }
        return [app.path, "--args", serviceKey, service.uuidString]
    }

    private static func serviceIndex(_ arguments: [String]) -> Int? {
        // Older updaters passed this ID to force capture. Only check the ID now.
        arguments.firstIndex(where: { $0 == serviceKey || $0 == "-WaylineResumeSystem" })
    }

    static func pinsService(_ arguments: [String]) -> Bool { serviceIndex(arguments) != nil }

    static func matchesService(_ arguments: [String], installed: UUID?) -> Bool {
        guard let index = serviceIndex(arguments) else { return true }
        guard let id = installed else { return false }
        return arguments.dropFirst(index + 1).first == id.uuidString
    }
}
