import Foundation
import WaylineSystemProxy

/// These checks are scoped to the installation. An inactive BTM history entry
/// is not a launchd job. Never reset shared databases or change a user's consent.
enum RemovalChecks {
    enum Failure: LocalizedError {
        case stillRunning, cannotVerify
        var errorDescription: String? {
            switch self {
            case .stillRunning: String(localized: "WaylineHelper 仍在退出，请稍后再试。", table: "Settings")
            case .cannotVerify: String(localized: "无法确认 WaylineHelper 已停止，已保留应用。", table: "Settings")
            }
        }
    }

    private static func run(_ executable: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure.cannotVerify }
        process.waitUntilExit()
        guard process.terminationReason == .exit else { throw Failure.cannotVerify }
        return process.terminationStatus
    }

    static func stopped(job: Int32, process: Int32) throws -> Bool {
        // launchctl 113 = service not found. pgrep 1 = no match.
        guard [0, 113].contains(job), [0, 1].contains(process) else { throw Failure.cannotVerify }
        return job == 113 && process == 1
    }

    static func isStopped() throws -> Bool {
        let job = try run("/bin/launchctl", ["print", "system/" + HelperIdentity.label])
        let helper = try run("/usr/bin/pgrep", ["-x", "-U", "0", HelperIdentity.name])
        return try stopped(job: job, process: helper)
    }

    static func waitForExit() async throws {
        for attempt in 0...20 {
            try Task.checkCancellation()
            if try isStopped() { return }
            if attempt < 20 { try await Task.sleep(for: .milliseconds(250)) }
        }
        throw Failure.stillRunning
    }
}
