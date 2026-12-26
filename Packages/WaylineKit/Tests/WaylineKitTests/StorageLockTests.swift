import CryptoKit
import Darwin
import Foundation
import Testing
import WaylineDomain
@testable import WaylineBridgeMihomo
@testable import WaylinePersistence

@Test(.enabled(if: ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"] != nil))
func measurementAndDNSShareOnlyTheVerifiedExecutable() async throws {
    let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"]))
    let core = dir.appending(path: "WaylineCore")
    let digest = Data(SHA256.hash(data: try Data(contentsOf: core, options: .mappedIfSafe)))
    let other = URL(fileURLWithPath: "/usr/bin/false")
    let otherDigest = Data(SHA256.hash(data: try Data(contentsOf: other)))
    // A matching hash alone cannot authorize a different signing identity.
    #expect(throws: CoreProcessError.untrustedCore) {
        _ = try Child.launch(core, digest: otherDigest, lockDirectory: nil, country: nil,
                             delayOnly: true, protectedCore: { other })
    }
    var directories = Set<URL>()
    var children = [Child]()
    defer { for child in children { try? child.input.close() } }
    for (dns, installed) in [(true, core), (false, core), (false, other)] {
        let child = try Child.launch(core, digest: digest, lockDirectory: nil, country: nil,
                                     delayOnly: !dns, dns: dns, protectedCore: { installed })
        children.append(child)
        let work = try #require(child.process.currentDirectoryURL)
        let copy = work.appending(path: "WaylineCore")
        #expect(directories.insert(work).inserted)
        #expect(child.process.executableURL == (installed == core ? core : copy))
        #expect(FileManager.default.fileExists(atPath: copy.path) == (installed != core))
    }
    for child in children {
        try child.input.close()
        await child.exit.value
    }
    #expect(directories.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    #expect(FileManager.default.isExecutableFile(atPath: core.path))
}

@Test func storageWritersRejectContention() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let subscriptions = SubscriptionFiles(data: root, subscriptions: root.appending(path: "Subscriptions"))
    let personal = PersonalFiles(directory: root)
    let settings = SettingsFiles(directory: root)
    try subscriptions.withWriter {
        try personal.withWriter {
            try settings.withSettingsLock {
                #expect(throws: Subscription.Failure.storage) { try subscriptions.withWriter {} }
                #expect(throws: SourceIssue.stale) { try personal.withWriter {} }
                #expect(throws: CocoaError(.fileWriteUnknown)) { try settings.withSettingsLock {} }
            }
        }
    }
}

#if compiler(>=6.2)
// Run each scenario in a Swift Testing exit test. Blocking spawn in the suite's
// own process would also retain unrelated descriptors from parallel tests.
private final class SpawnGate {
    private let gate: URL
    private let ready: URL
    private var fd: Int32
    private var child: Task<Void, Error>?

    init(_ root: URL) throws {
        gate = root.appending(path: "gate")
        ready = root.appending(path: "ready")
        fd = open(gate.path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    deinit {
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
        }
    }

    func start() throws {
        // Signal after inheriting the open files, then block before exec closes them.
        child = Task.detached { [gate, ready] in
            var actions: posix_spawn_file_actions_t?
            try #require(posix_spawn_file_actions_init(&actions) == 0)
            defer { posix_spawn_file_actions_destroy(&actions) }
            try #require(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, ready.path, O_WRONLY | O_CREAT, 0o600) == 0)
            try #require(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, gate.path, O_RDONLY | O_EXLOCK, 0) == 0)
            var args = [strdup("/usr/bin/true"), nil]
            defer { free(args[0]) }
            var pid: pid_t = 0
            try #require(posix_spawn(&pid, "/usr/bin/true", &actions, nil, &args, environ) == 0)
            var status: Int32 = 0
            try #require(waitpid(pid, &status, 0) == pid)
            try #require(status == 0)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < deadline {
            usleep(1_000)
        }
        try #require(FileManager.default.fileExists(atPath: ready.path))
    }

    func finish() async throws {
        try #require(flock(fd, LOCK_UN) == 0)
        close(fd)
        fd = -1
        let task = try #require(child)
        try await task.value
    }
}

@Test func storageLocksReleaseDuringSpawn() async {
    await #expect(processExitsWith: .success) {
        try await checkStorageLocks(throwFromWriter: false)
        try await checkStorageLocks(throwFromWriter: true)
    }
}

private func checkStorageLocks(throwFromWriter: Bool) async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let subscriptions = SubscriptionFiles(data: root, subscriptions: root.appending(path: "Subscriptions"))
    let personal = PersonalFiles(directory: root)
    let settings = SettingsFiles(directory: root)
    let gate = try SpawnGate(root)
    do {
        try subscriptions.withWriter {
            try personal.withWriter {
                try settings.withSettingsLock {
                    try gate.start()
                    if throwFromWriter { throw CancellationError() }
                }
            }
        }
    } catch is CancellationError where throwFromWriter {}
    try subscriptions.withWriter {}
    try personal.withWriter {}
    try settings.withSettingsLock {}
    try await gate.finish()
}

@Test func migrationCanRetryDuringSpawn() async {
    await #expect(processExitsWith: .success) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let data = root.appending(path: "Data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([0]).write(to: data.appending(path: "personal.enc"))
        let gate = try SpawnGate(root)
        for attempt in 1...2 {
            do {
                try StorageMigration.prepare(root: root) { _, _ in
                    if attempt == 1 { try gate.start() }
                    throw CancellationError()
                }
                throw CocoaError(.fileReadCorruptFile)
            } catch is CancellationError {}
        }
        try await gate.finish()
    }
}

@Test func directoryLocksReleaseDuringSpawn() async {
    await #expect(processExitsWith: .success) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = try SpawnGate(root)
        let logs = root.appending(path: "Logs")
        let geo = root.appending(path: "Resources/GeoIP")
        for directory in [logs, geo] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        func locked(_ directory: URL, wait: Duration, _ body: () throws -> Void) throws {
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            try #require(fd >= 0)
            try PrivateFiles.withDirectoryLock(fd, wait: wait, busy: CountryDatabase.Failure.busy, body)
        }
        try locked(geo, wait: .zero) {
            do {
                try locked(logs, wait: .milliseconds(250)) {
                    try gate.start()
                    throw CancellationError()
                }
            } catch is CancellationError {}
        }
        try locked(geo, wait: .zero) {}
        try MaintenanceFiles(root: root).clearLogs()
        try await gate.finish()
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"] != nil))
func coreCanRestartDuringSpawn() async {
    await #expect(processExitsWith: .success) {
        let dir = try #require(ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"])
        let core = URL(fileURLWithPath: dir).appending(path: "WaylineCore")
        let digest = Data(SHA256.hash(data: try Data(contentsOf: core)))
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func launch() throws -> Child {
            try Child.launch(core, digest: digest, lockDirectory: root, country: nil, delayOnly: false)
        }
        // A failed verification must give the lock back before the next attempt.
        do {
            _ = try Child.launch(core, digest: Data(), lockDirectory: root, country: nil, delayOnly: false)
            throw CocoaError(.fileReadCorruptFile)
        } catch CoreProcessError.untrustedCore {}
        let first = try launch()
        do {
            let unexpected = try launch()
            try unexpected.input.close()
            throw CocoaError(.fileLocking)
        } catch CoreProcessError.alreadyRunning {}
        let links = try #require(Child.linkDirectory)
        let markers = ["dial", "dns-version"].map { URL(fileURLWithPath: links).appending(path: $0) }
        for marker in markers { try Data().write(to: marker, options: .withoutOverwriting) }
        let gate = try SpawnGate(root)
        try gate.start()
        // Terminate before any configuration or listener is installed. The
        // inherited pipe writer prevents EOF until the gated spawn completes.
        try first.input.write(contentsOf: Data(repeating: 0, count: 4))
        await first.exit.value
        try #require(!first.process.isRunning)
        for marker in markers { try #require(!FileManager.default.fileExists(atPath: marker.path)) }
        let next = try launch()
        try await gate.finish()
        try next.input.close()
        await next.exit.value
    }
}
#endif
