import CryptoKit
import Darwin
import Foundation
import Security
import WaylineProxyService

/// The Helper owns the child, its working directory, and the write end of
/// the lifetime pipe. Only the authenticated application gets the data pipes.
final class ManagedCore {
    struct Handles {
        let pid: pid_t
        let input, output, lifetime: FileHandle

        func close() {
            try? input.close()
            try? output.close()
            try? lifetime.close()
        }
    }

    let id: UUID
    let client: pid_t
    let process = Process()
    private let lifetime = Pipe()
    private let exited = DispatchSemaphore(value: 0)
    private let record: FileHandle
    private var token = audit_token_t()
    private static let journal = "/private/var/run/" + HelperIdentity.label + ".core"
    private static func directory(_ id: UUID) -> String { "/private/var/run/wl-" + id.uuidString }
    var directory: String { Self.directory(id) }

    // A lost XPC reply closes the read end even if the caller remains alive
    // and the child is paused before it can process stdin EOF. Never write
    // a heartbeat here. The app treats the first byte or EOF as process exit.
    var abandoned: Bool {
        var writer = pollfd(fd: lifetime.fileHandleForWriting.fileDescriptor, events: Int16(POLLOUT), revents: 0)
        return (poll(&writer, 1, 0) > 0 && writer.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0)
            || (kill(client, 0) != 0 && errno == ESRCH)
    }

    init(id: UUID, client: pid_t) throws {
        self.id = id
        self.client = client
        // Lock the record until the child is gone. An emergency recovery
        // process cannot concurrently clean up a live daemon's workspace.
        let fd = open(Self.journal, O_WRONLY | O_CREAT | O_EXCL | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw HelperFailure.tunRecovery }
        record = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard mkdir(directory, 0o700) == 0 else {
            unlink(Self.journal)
            throw HelperFailure.unavailable
        }
        do {
            try record.write(contentsOf: Data(id.uuidString.utf8))
            guard chmod(directory, 0o711) == 0, mkdir(directory + "/private", 0o700) == 0 else {
                throw HelperFailure.unavailable
            }
        } catch {
            _ = cleanup()
            throw error
        }
    }

    func run(uid: uid_t, country: Data, onExit: @escaping @Sendable () -> Void) throws -> Handles {
        let root = URL(fileURLWithPath: directory + "/private", isDirectory: true)
        process.currentDirectoryURL = root
        process.executableURL = URL(fileURLWithPath: HelperIdentity.coreExecutable)
        process.arguments = ["run-managed-v1"]
        process.environment = [
            "HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "WAYLINE_APP_PID": String(client), "WAYLINE_APP_UID": String(uid),
            "WAYLINE_DNS_DIR": "/private/tmp/wld-" + id.uuidString
        ]
        if !country.isEmpty {
            try country.write(to: root.appending(path: "country.snapshot"), options: .withoutOverwriting)
            process.environment?["WAYLINE_COUNTRY_SHA256"] = SHA256.hash(data: country)
                .map { String(format: "%02x", $0) }.joined()
        }
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [exited] _ in
            exited.signal()
            onExit()
        }
        try ServiceFiles.verifyCore()
        try process.run()
        let pid = process.processIdentifier
        do {
            // The first frame and all TUN grants are withheld until recovery
            // can identify this exact launch, even after a PID has been reused.
            token = try Self.auditToken(pid)
            try withUnsafeBytes(of: token) { try record.write(contentsOf: Data($0)) }
        } catch {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            throw error
        }
        return Handles(pid: pid, input: input.fileHandleForWriting, output: output.fileHandleForReading,
                       lifetime: lifetime.fileHandleForReading)
    }

    private static func auditToken(_ pid: pid_t) throws -> audit_token_t {
        var port = mach_port_name_t()
        guard task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else { throw HelperFailure.identity }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        let words = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        let status = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: words) {
                task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard status == KERN_SUCCESS, count == words, pid > 1, audit_token_to_pid(token) == pid,
              audit_token_to_euid(token) == 0, audit_token_to_ruid(token) == 0 else { throw HelperFailure.identity }
        return token
    }

    // The client normally closes stdin first. Keep all waits bounded and
    // signal only the original task, never an arbitrary process at its PID.
    func stop(grace: DispatchTimeInterval) {
        if !process.isRunning || exited.wait(timeout: .now() + grace) == .success { return }
        for signal in [SIGTERM, SIGKILL] {
            guard process.isRunning else { return }
            _ = proc_signal_with_audittoken(&token, signal)
            if exited.wait(timeout: .now() + .seconds(1)) == .success { return }
        }
    }

    func cleanup() -> Bool {
        defer {
            try? record.close()
            try? lifetime.fileHandleForWriting.close()
        }
        return Self.remove(id)
    }

    private static func remove(_ id: UUID) -> Bool {
        let path = directory(id)
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_uid == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o022 == 0,
                  detached(path),
                  (try? FileManager.default.removeItem(atPath: path)) != nil else { return false }
        } else if errno != ENOENT { return false }
        return unlink(journal) == 0
    }

    // A clean close removes the marker in the Core. After a crash or an
    // inconclusive close, reuse its read-only check before clearing evidence.
    private static func detached(_ path: String) -> Bool {
        let marker = path + "/mounted", root = path + "/private"
        var info = stat()
        if lstat(marker, &info) != 0 { return errno == ENOENT }
        guard info.st_uid == 0, info.st_mode & S_IFMT == S_IFLNK,
              let value = try? FileManager.default.destinationOfSymbolicLink(atPath: marker),
              UUID(uuidString: value)?.uuidString == value,
              lstat(root, &info) == 0, info.st_uid == 0, info.st_mode == (S_IFDIR | 0o700),
              (try? ServiceFiles.verifyCore()) != nil else { return false }
        let probe = Process(), exited = DispatchSemaphore(value: 0)
        probe.executableURL = URL(fileURLWithPath: HelperIdentity.coreExecutable)
        probe.arguments = ["verify-native-detach-v1"]
        probe.currentDirectoryURL = URL(fileURLWithPath: root, isDirectory: true)
        probe.environment = ["HOME": root, "TMPDIR": root, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                             "WAYLINE_RECOVER_SESSION": value]
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        probe.terminationHandler = { _ in exited.signal() }
        do { try probe.run() } catch { return false }
        guard exited.wait(timeout: .now() + .seconds(4)) == .success else {
            if probe.isRunning, var token = try? auditToken(probe.processIdentifier) {
                _ = proc_signal_with_audittoken(&token, SIGKILL)
            }
            return false
        }
        return probe.terminationReason == .exit && probe.terminationStatus == 0
    }

    /// Recover a daemon crash. The process must normally have exited on
    /// parent loss. A suspended or wedged one may still be holding utun.
    static func recover(requirement: String) -> Bool {
        let fd = open(journal, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK)
        guard fd >= 0 else { return errno == ENOENT }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let bytes = 36 + MemoryLayout<audit_token_t>.size
        guard fstat(fd, &info) == 0, info.st_uid == 0, info.st_mode == (S_IFREG | 0o600),
              info.st_nlink == 1, info.st_size <= bytes else { return false }
        if info.st_size == 0 { return unlink(journal) == 0 }
        guard let data = try? file.readToEnd(), data.count == info.st_size,
              let id = UUID(uuidString: String(decoding: data.prefix(36), as: UTF8.self)) else { return false }
        // Before the token is recorded the app has no stdin handle or grant.
        if data.count == 36 { return remove(id) }
        guard data.count == bytes else { return false }
        let saved = data.suffix(MemoryLayout<audit_token_t>.size)
        var token = saved.withUnsafeBytes { $0.loadUnaligned(as: audit_token_t.self) }
        let pid = audit_token_to_pid(token)
        guard pid > 1, audit_token_to_euid(token) == 0, audit_token_to_ruid(token) == 0 else { return false }
        var path = [CChar](repeating: 0, count: 4096)
        func gone() -> Bool { proc_pidpath_audittoken(&token, &path, 4096) == 0 && errno == ESRCH }
        if gone() { return remove(id) }
        var process = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        var guest: SecCode?, pin: SecRequirement?
        let attributes = [kSecGuestAttributeAudit as String: Data(saved)]
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &process, size) == size, process.pbi_ppid == 1,
              path.withUnsafeBufferPointer({ String(cString: $0.baseAddress!) }) == HelperIdentity.coreExecutable,
              SecRequirementCreateWithString(requirement as CFString, [], &pin) == errSecSuccess, let pin,
              SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
              let guest, SecCodeCheckValidity(guest, [], pin) == errSecSuccess else { return gone() && remove(id) }
        for signal in [SIGTERM, SIGKILL] {
            _ = proc_signal_with_audittoken(&token, signal)
            for _ in 0..<40 {
                if gone() { return remove(id) }
                usleep(25_000)
            }
        }
        return false
    }
}
