import WaylineRuntimeAPI
import CryptoKit
import Darwin
import Foundation
import Security

enum CoreProcessError: Error, Sendable {
    case alreadyRunning, untrustedCore, unavailable, timeout, failed, processLookup
}

/// Owns one child. A handshake only establishes identity and initialization.
/// The caller must separately verify the controller and all requested listeners.
actor CoreProcess {
    static let expectedVersion = "v1.19.35"
    private let executable: URL
    private let expectedSHA256: Data
    private let lockDirectory: URL?
    private var child: Child?

    init(executable: URL, expectedSHA256: Data, lockDirectory: URL? = nil) {
        self.executable = executable
        self.expectedSHA256 = expectedSHA256
        self.lockDirectory = lockDirectory
    }

    func liveController() throws -> MihomoController {
        guard lockDirectory != nil, let child, child.process.isRunning, !child.stopping else {
            throw RuntimeFailure.unavailable
        }
        return MihomoController(socketPath: child.socketPath, pid: child.process.processIdentifier)
    }

    var termination: Task<Void, Never>? { child?.exit }
    var isRunning: Bool { child?.process.isRunning == true }

    func start(yaml: Data, tunGrant: TUNGrant? = nil, country: CountrySnapshot? = nil, delayOnly: Bool = false, measureDNS: Bool = false, timeout: Duration = .seconds(15)) async throws -> MihomoController {
        try Task.checkCancellation()
        if let child, !child.process.isRunning { await waitForExit() }
        guard child == nil else { throw CoreProcessError.alreadyRunning }
        guard tunGrant == nil || (!delayOnly && !measureDNS && (tunGrant?.scope == .dailyIPv4) == (lockDirectory != nil)), !yaml.isEmpty, yaml.count <= 16 << 20 else { throw CoreProcessError.failed }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let instance = try Child.launch(executable, digest: expectedSHA256, lockDirectory: lockDirectory, country: country, delayOnly: delayOnly, tunGrant: tunGrant, measureDNS: measureDNS)
        child = instance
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
                        if event.code == "process_lookup_failed" { throw CoreProcessError.processLookup }
                        guard event.event == "ready", event.version == Self.expectedVersion,
                              event.tunSession == tunGrant?.id.uuidString, event.countrySHA256 == country?.hex else { throw CoreProcessError.failed }
                        // Only one startup frame is allowed. No log stream shares this pipe.
                        try? instance.output.close()
                        return MihomoController(socketPath: instance.socketPath, pid: instance.process.processIdentifier)
                    }
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        } catch {
            if child === instance { await stop() }
            throw error
        }
    }

    func waitForExit() async {
        guard let instance = child else { return }
        await instance.exit.value
        if child === instance { child = nil }
    }

    func stop() async {
        guard let instance = child else { return }
        if !instance.stopping {
            instance.stopping = true
            try? instance.input.close()
            let process = instance.process
            // Complete teardown even if the task that requested it was cancelled.
            Task.detached {
                try? await Task.sleep(for: .seconds(2))
                guard process.isRunning else { return }
                process.terminate()
                try? await Task.sleep(for: .seconds(1))
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        await waitForExit()
    }
}

final class Child {
    static let linkDirectory: String? = {
        let path = "/private/tmp/wld-" + UUID().uuidString
        guard mkdir(path, 0o700) == 0 else { return nil }
        atexit { if let path = Child.linkDirectory { _ = rmdir(path) } }
        return path
    }()

    let process: Process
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

    private static func release(_ lock: FileHandle?) {
        guard let lock else { return }
        // Another process being spawned may still hold a copy of the descriptor.
        flock(lock.fileDescriptor, LOCK_UN)
        try? lock.close()
    }

    static func launch(_ source: URL, digest: Data, lockDirectory: URL?, country: CountrySnapshot?, delayOnly: Bool, tunGrant: TUNGrant? = nil, dns: Bool = false, measureDNS: Bool = false, probeDirectory: String? = nil) throws -> Child {
        let lock: FileHandle?
        if let directory = lockDirectory {
            let path = directory.appendingPathComponent(".wayline-core.lock").path
            let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw CoreProcessError.unavailable }
            lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CoreProcessError.alreadyRunning }
        } else { lock = nil }
        var launched = false
        defer { if !launched { release(lock) } }

        // Keep the physical path short enough for sockaddr_un.sun_path.
        let root = URL(fileURLWithPath: "/private/tmp/wl-" + UUID().uuidString, isDirectory: true)
        guard mkdir(root.path, 0o700) == 0 else { throw CoreProcessError.unavailable }
        do {
            let core = root.appendingPathComponent("WaylineCore")
            try verifyCopy(source, to: core, digest: digest)
            let process = Process()
            process.executableURL = core
            if let grant = tunGrant {
                guard !delayOnly, !measureDNS, (grant.scope == .dailyIPv4 && !dns) == (lockDirectory != nil) else { throw CoreProcessError.failed }
                let mode: String = switch grant.scope {
                case .dailyIPv4: "run-daily-ipv4-v1"
                #if DEBUG
                case .singleTarget: "run-single-target-v2"
                case .dualTarget: "run-dual-target-v1"
                case .scopedIPv4: "run-scoped-ipv4-v1"
                case .defaultIPv4: "run-default-ipv4-v1"
                case .checkDefault: "check-default-ipv4-v1"
                #endif
                }
                process.arguments = [dns ? "dns-tun-v1" : mode]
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
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
                  fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
                  fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw CoreProcessError.unavailable }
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

    private static func verifyCopy(_ source: URL, to core: URL, digest: Data) throws {
        let manager = FileManager.default
        guard source.isFileURL, digest.count == SHA256.byteCount,
              (try? manager.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType) == .typeRegular,
              (try? manager.copyItem(at: source, to: core)) != nil,
              (try? manager.attributesOfItem(atPath: core.path)[.type] as? FileAttributeType) == .typeRegular,
              manager.isExecutableFile(atPath: core.path),
              let data = try? Data(contentsOf: core, options: .mappedIfSafe), Data(SHA256.hash(data: data)) == digest
        else { throw CoreProcessError.untrustedCore }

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
