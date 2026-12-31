import WaylineApplication
import WaylineRuntimeAPI
import WaylineDomain
import CryptoKit
import Darwin
import Foundation
import Security
import Synchronization

struct RuleLoadError: Error {
    let group: Int
    let reason: String
}

enum CoreProcessError: Error, Sendable {
    case alreadyRunning, untrustedCore, unavailable, timeout, failed, provider, providerSelection
}

/// Injected only for the live desktop instance. No executable, arguments,
/// file names, network preferences or environment cross this boundary.
public typealias ManagedCoreLaunch = @Sendable (UUID, Data) async throws ->
    (pid: Int32, input: FileHandle, output: FileHandle, lifetime: FileHandle, stop: @Sendable () async -> Void)?

/// Only the live app supplies this lookup. It must recheck the fixed root-owned
/// installation and all path components before returning the executable.
public typealias ProtectedCore = @Sendable () throws -> URL

private protocol RunningCore: AnyObject {
    var pid: Int32 { get }
    var isRunning: Bool { get }
    var input: FileHandle { get }
    var output: FileHandle { get }
    var socketPath: String { get }
    var exit: Task<Void, Never> { get }
    var stopping: Bool { get set }
    func requestStop()
}

/// Owns one instance. A handshake only establishes identity and initialization.
/// The caller must separately verify the controller and all requested listeners.
actor CoreProcess {
    static let expectedVersion = "v1.19.36"
    static let configurationByteLimit = 16 << 20
    private let executable: URL
    private let expectedSHA256: Data
    private let lockDirectory: URL?
    private let managedLaunch: ManagedCoreLaunch?
    let protectedCore: ProtectedCore?
    private var child: (any RunningCore)?
    private var launching = false

    init(executable: URL, expectedSHA256: Data, lockDirectory: URL? = nil,
         managedLaunch: ManagedCoreLaunch? = nil, protectedCore: ProtectedCore? = nil) {
        self.executable = executable
        self.expectedSHA256 = expectedSHA256
        self.lockDirectory = lockDirectory
        self.managedLaunch = managedLaunch
        self.protectedCore = protectedCore
    }

    static func verifiedExecutable(_ executable: URL, digest: Data, protectedCore: ProtectedCore?,
                                   in work: URL) throws -> URL {
        let manager = FileManager.default
        guard digest.count == SHA256.byteCount else { throw CoreProcessError.untrustedCore }
        func matches(_ url: URL) -> Bool {
            guard url.isFileURL,
                  (try? manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeRegular,
                  manager.isExecutableFile(atPath: url.path),
                  let binary = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
            return Data(SHA256.hash(data: binary)) == digest
        }
        // The host checks the fixed, root-owned installation on each use. An
        // older or missing service must not prevent ordinary local operation.
        if let installed = try? protectedCore?(), matches(installed) { return installed }

        // A rebuild can replace the bundle between verification and exec.
        // Verify a private snapshot and never follow a copied symlink.
        let core = work.appendingPathComponent("WaylineCore")
        guard executable.isFileURL,
              (try? manager.attributesOfItem(atPath: executable.path)[.type] as? FileAttributeType) == .typeRegular else {
            throw CoreProcessError.untrustedCore
        }
        do { try manager.copyItem(at: executable, to: core) } catch { throw CoreProcessError.untrustedCore }
        guard matches(core) else { throw CoreProcessError.untrustedCore }
        return core
    }

    func liveController() throws -> MihomoController {
        guard lockDirectory != nil, let child, child.isRunning, !child.stopping else {
            throw RuntimeFailure.unavailable
        }
        return MihomoController(socketPath: child.socketPath, pid: child.pid, managed: isManaged)
    }

    var termination: Task<Void, Never>? { child?.exit }
    var isRunning: Bool { child?.isRunning == true }
    var isManaged: Bool { child is ManagedChild && isRunning }

    struct DailyTUN: Sendable {
        let grant: TUNGrant
        let settings: DNSSettings
        let network: DNSNetwork
    }
    private(set) var daily: DailyTUN?

    func record(_ session: DailyTUN, pid: Int32) throws {
        guard isManaged, child?.pid == pid, child?.stopping == false, daily == nil else {
            throw RuntimeFailure.unavailable
        }
        daily = session
    }

    func forget(_ id: UUID) {
        if daily?.grant.id == id { daily = nil }
    }

    func start(yaml: Data, tunGrant: TUNGrant? = nil, country: CountrySnapshot? = nil, delayOnly: Bool = false,
               measureDNS: Bool = false, preferManaged: Bool = true, timeout: Duration = .seconds(15)) async throws -> MihomoController {
        try Task.checkCancellation()
        if let child, !child.isRunning { await waitForExit() }
        guard child == nil, !launching else { throw CoreProcessError.alreadyRunning }
        // Daily TUN attaches only after the supervised local instance is ready.
        guard tunGrant == nil || (!delayOnly && !measureDNS && lockDirectory == nil && tunGrant?.scope != .dailyTUN),
              !yaml.isEmpty, yaml.count <= Self.configurationByteLimit else { throw CoreProcessError.failed }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        launching = true
        defer { launching = false }
        let instance: any RunningCore
        if preferManaged, let lockDirectory, let managedLaunch, !delayOnly, !measureDNS, tunGrant == nil,
           let hosted = try await ManagedChild.launch(managedLaunch, directory: lockDirectory, country: country) {
            instance = hosted
        } else {
            instance = try Child.launch(executable, digest: expectedSHA256, lockDirectory: lockDirectory, country: country, delayOnly: delayOnly, tunGrant: tunGrant,
                                        measureDNS: measureDNS, protectedCore: protectedCore)
        }
        child = instance
        RuntimeTrace.current?.record("coreProcessLaunched")
        do {
            var length = UInt32(yaml.count).bigEndian
            var data = Data((tunGrant?.id.uuidString ?? "").utf8)
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(yaml)
            var offset = 0
            var response = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                try Task.checkCancellation()
                guard child === instance, !instance.stopping else { throw CancellationError() }
                guard ContinuousClock.now < deadline else { throw CoreProcessError.timeout }
                if offset < data.count {
                    let n = data.withUnsafeBytes {
                        Darwin.write(instance.input.fileDescriptor, $0.baseAddress?.advanced(by: offset), data.count - offset)
                    }
                    if n > 0 { offset += n; continue }
                    if n < 0 && errno != EAGAIN && errno != EINTR { throw CoreProcessError.failed }
                }
                let count = read(instance.output.fileDescriptor, &buffer, buffer.count)
                if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) { throw CoreProcessError.failed }
                if count > 0 {
                    response.append(contentsOf: buffer.prefix(count))
                    guard response.count <= 4096 else { throw CoreProcessError.failed }
                    if response.contains(10) {
                        struct Event: Decodable { let event: String; let version, code, countrySHA256, tunSession: String? }
                        guard offset == data.count,
                              let event = try? JSONDecoder().decode(Event.self, from: response) else { throw CoreProcessError.failed }
                        if event.event == "failed", let trace = RuntimeTrace.current {
                            // Optional diagnostics must never affect handshake decoding or the failure itself.
                            struct Evidence: Decodable { let providers: [String] }
                            let lines = try? JSONDecoder().decode(Evidence.self, from: response).providers
                            trace.startupFailure(code: event.code, providers: lines ?? [])
                        }
                        if event.event == "failed", let code = event.code, code.hasPrefix("port_occupied:"),
                           let port = UInt16(code.dropFirst("port_occupied:".count)), port > 0 {
                            throw ListenerConflict(port: Int(port))
                        }
                        if event.event == "failed", let code = event.code, code.hasPrefix("rule_provider:") {
                            let parts = code.split(separator: ":", omittingEmptySubsequences: false)
                            guard parts.count == 3, let group = Int(parts[1]) else {
                                throw CoreProcessError.failed
                            }
                            throw RuleLoadError(group: group, reason: String(parts[2]))
                        }
                        if event.code == "provider_selection" { throw CoreProcessError.providerSelection }
                        if event.code == "provider_failed" { throw CoreProcessError.provider }
                        guard event.event == "ready", event.version == Self.expectedVersion,
                              event.tunSession == tunGrant?.id.uuidString, event.countrySHA256 == country?.hex else { throw CoreProcessError.failed }
                        // Only one startup frame is allowed. No log stream shares this pipe.
                        RuntimeTrace.current?.record("coreReady")
                        try? instance.output.close()
                        return MihomoController(socketPath: instance.socketPath, pid: instance.pid, managed: isManaged)
                    }
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        } catch {
            if let trace = RuntimeTrace.current, let local = instance as? Child, !local.process.isRunning {
                trace.exit(signal: local.process.terminationReason == .uncaughtSignal, status: local.process.terminationStatus)
            }
            if child === instance { await stop() }
            throw error
        }
    }

    func waitForExit() async {
        guard let instance = child else { return }
        await instance.exit.value
        if child === instance {
            child = nil
            daily = nil
        }
    }

    func stop() async {
        guard let instance = child else { return }
        if !instance.stopping {
            instance.stopping = true
            try? instance.input.close()
            instance.requestStop()
        }
        await waitForExit()
    }
}

// The service owns the Process. The app can only close its input or ask
// the authenticated service to stop this specific instance, never signal a PID.
private final class ManagedChild: RunningCore {
    let pid: Int32
    let input, output: FileHandle
    let socketPath: String
    let exit: Task<Void, Never>
    private let stop: @Sendable () async -> Void
    private let termination: AsyncStream<Void>.Continuation
    private final class State: Sendable { let running = Mutex(true) }
    private let state = State()
    var isRunning: Bool { state.running.withLock { $0 } }
    var stopping = false

    private init(id: UUID, pid: Int32, input: FileHandle, output: FileHandle, lifetime: FileHandle,
                 lock: FileHandle, stop: @escaping @Sendable () async -> Void) {
        self.pid = pid
        self.input = input
        self.output = output
        self.stop = stop
        socketPath = "/private/var/run/wl-" + id.uuidString + "/core.sock"
        let (ended, termination) = AsyncStream<Void>.makeStream()
        self.termination = termination
        lifetime.readabilityHandler = { _ in termination.finish() }
        exit = Task.detached { [state] in
            // EOF follows process exit and service-side cleanup. A lost
            // service also closes this pipe. Give Core's parent watcher time
            // to exit before releasing the shared lock in that case.
            for await _ in ended {}
            lifetime.readabilityHandler = nil
            try? lifetime.close()
            state.running.withLock { $0 = false }
            let deadline = ContinuousClock.now + .seconds(4)
            while .now < deadline && (kill(pid, 0) == 0 || errno == EPERM) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            Child.release(lock)
        }
    }

    deinit { try? input.close() }

    static func launch(_ launch: ManagedCoreLaunch, directory: URL, country: CountrySnapshot?) async throws -> ManagedChild? {
        guard Child.linkDirectory != nil else { throw CoreProcessError.unavailable }
        let lock = try Child.acquire(directory)
        var launched = false
        defer { if !launched { Child.release(lock) } }
        let id = Child.linkID
        guard let handles = try await launch(id, country?.data ?? Data()) else { return nil }
        let instance = ManagedChild(id: id, pid: handles.pid, input: handles.input, output: handles.output,
                                    lifetime: handles.lifetime, lock: lock, stop: handles.stop)
        launched = true
        do {
            try Child.configure(handles.input, handles.output)
            return instance
        } catch {
            try? handles.input.close()
            instance.requestStop()
            await instance.exit.value
            throw error
        }
    }

    func requestStop() {
        Task.detached { [stop, termination] in
            // If a suspended daemon still holds the writer, its bounded
            // stop exchange must also wake the lifetime waiter.
            await stop()
            termination.finish()
        }
    }
}

final class Child: RunningCore {
    static let linkID = UUID()
    static let linkDirectory: String? = {
        let path = "/private/tmp/wld-" + linkID.uuidString
        guard mkdir(path, 0o700) == 0 else { return nil }
        atexit { if let path = Child.linkDirectory { _ = rmdir(path) } }
        return path
    }()

    let process: Process
    var pid: Int32 { process.processIdentifier }
    var isRunning: Bool { process.isRunning }
    let input, output: FileHandle
    let socketPath: String
    let exit: Task<Void, Never>
    var stopping = false

    private init(process: Process, input: FileHandle, output: FileHandle, root: URL, terminated: AsyncStream<Void>) {
        self.process = process
        self.input = input
        self.output = output
        self.socketPath = root.appendingPathComponent("core.sock").path
        self.exit = Task.detached {
            for await _ in terminated {}
        }
    }

    deinit { try? input.close() }

    func requestStop() {
        Task.detached { [process] in
            try? await Task.sleep(for: .seconds(2))
            guard process.isRunning else { return }
            process.terminate()
            try? await Task.sleep(for: .seconds(1))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    fileprivate static func acquire(_ directory: URL) throws -> FileHandle {
        let path = directory.appendingPathComponent(".wayline-core.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CoreProcessError.unavailable }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CoreProcessError.alreadyRunning }
        return lock
    }

    fileprivate static func release(_ lock: FileHandle?) {
        guard let lock else { return }
        // Another process being spawned may still hold a copy of the descriptor.
        flock(lock.fileDescriptor, LOCK_UN)
        try? lock.close()
    }

    fileprivate static func configure(_ writer: FileHandle, _ reader: FileHandle) throws {
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw CoreProcessError.unavailable }
    }

    static func launch(_ source: URL, digest: Data, lockDirectory: URL?, country: CountrySnapshot?, delayOnly: Bool, tunGrant: TUNGrant? = nil, dns: Bool = false, measureDNS: Bool = false, probeDirectory: String? = nil,
                       protectedCore: ProtectedCore? = nil) throws -> Child {
        let lock = try lockDirectory.map(acquire)
        var launched = false
        defer { if !launched { release(lock) } }

        let root = URL(fileURLWithPath: "/private/tmp/wl-" + UUID().uuidString, isDirectory: true)
        guard mkdir(root.path, 0o700) == 0 else { throw CoreProcessError.unavailable }
        do {
            let core = try CoreProcess.verifiedExecutable(source, digest: digest, protectedCore: protectedCore, in: root)
            try verifySignature(core)
            let process = Process()
            process.executableURL = core
            if let grant = tunGrant {
                guard !delayOnly, !measureDNS, lockDirectory == nil, grant.scope != .dailyTUN else { throw CoreProcessError.failed }
                if dns {
                    process.arguments = ["dns-tun-v1"]
                } else {
                    switch grant.scope {
                    case .dailyTUN: throw CoreProcessError.failed
                    #if DEBUG
                    case .singleTarget: process.arguments = ["run-single-target-v2"]
                    case .dualTarget: process.arguments = ["run-dual-target-v1"]
                    case .scopedIPv4: process.arguments = ["run-scoped-ipv4-v1"]
                    case .defaultIPv4: process.arguments = ["run-default-ipv4-v1"]
                    case .checkDefault: process.arguments = ["check-default-ipv4-v1"]
                    #endif
                    }
                }
            } else {
                process.arguments = [dns ? "dns" : (delayOnly ? "measure" : "run")]
            }
            process.currentDirectoryURL = root
            process.environment = ["HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin"]
            process.environment?["WAYLINE_TUN_SESSION"] = tunGrant?.id.uuidString
            if delayOnly && measureDNS {
                // Private to this measurement. Never bind or replace the live DNS links.
                process.environment?["WAYLINE_DNS_DIR"] = root.path
            } else if delayOnly {
                // Client only. Never publish a graph or bind the live dial socket.
                guard let path = Child.linkDirectory else { throw CoreProcessError.unavailable }
                process.environment?["WAYLINE_NODE_DNS_SOCKET"] = path + "/node"
            } else if dns || lockDirectory != nil || tunGrant != nil {
                guard let path = probeDirectory ?? Child.linkDirectory else { throw CoreProcessError.unavailable }
                process.environment?["WAYLINE_DNS_DIR"] = path
            }
            try country?.stage(root, for: process)
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
            try configure(writer, reader)
            let (terminated, signal) = AsyncStream<Void>.makeStream()
            process.terminationHandler = { _ in
                try? FileManager.default.removeItem(at: root)
                // SIGKILL bypasses Go's deferred listener close. Remove only
                // this live core's socket, before releasing the exclusive lock.
                if (lock != nil || tunGrant != nil) && !dns && !delayOnly, let path = Child.linkDirectory {
                    _ = unlink(path + "/dial")
                    _ = unlink(path + "/egress")
                    _ = unlink(path + "/dns-version")
                }
                release(lock)
                signal.finish()
            }
            try Task.checkCancellation()
            try process.run()
            launched = true
            return Child(process: process, input: writer, output: reader, root: root, terminated: terminated)
        } catch {
            try? FileManager.default.removeItem(at: root)
            if error is CancellationError { throw error }
            throw error as? CoreProcessError ?? .unavailable
        }
    }

    private static func verifySignature(_ core: URL) throws {
        var binary: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        #if DEBUG
        let identifier = "local.wayline.core.dev"
        #else
        let identifier = "local.wayline.core"
        #endif
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(core as CFURL, [], &binary) == errSecSuccess, let binary,
              SecRequirementCreateWithString("identifier \"\(identifier)\"" as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCheckValidity(binary, flags, requirement) == errSecSuccess,
              let leaf = certificate(binary) else { throw CoreProcessError.untrustedCore }

        // CLI test executables can be ad hoc signed. Installed apps must match
        // the core's signing identity even if an incorrect digest was supplied.
        var app: SecStaticCode?
        if SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &app) == errSecSuccess, let app,
           let signer = certificate(app) {
            guard signer == leaf else { throw CoreProcessError.untrustedCore }
        } else if Bundle.main.bundleURL.pathExtension == "app" { throw CoreProcessError.untrustedCore }
    }

    private static func certificate(_ code: SecStaticCode) -> Data? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certificates = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let first = certificates.first else { return nil }
        return SecCertificateCopyData(first) as Data
    }
}
