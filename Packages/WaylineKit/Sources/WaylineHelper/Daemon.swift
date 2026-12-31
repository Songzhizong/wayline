import CWaylineTUN
import Foundation
import WaylineProxyService

private final class Endpoint: NSObject, WaylineHelperProtocol {
    let lease: HelperLease
    let dnsLease: DNSLease
    let supervisor: TUNSupervisor
    let instance: String
    private let lock = NSLock()
    private let pid: pid_t
    private var handshakeVersion = 0
    private var deadline: ContinuousClock.Instant?

    init(lease: HelperLease, dnsLease: DNSLease, supervisor: TUNSupervisor, pid: pid_t, instance: String) {
        self.lease = lease
        self.dnsLease = dnsLease
        self.supervisor = supervisor
        self.instance = instance
        self.pid = pid
    }

    func handshake(_ nonce: String, version: Int, reply: @escaping @Sendable (String, Int, Int32, String) -> Void) {
        guard nonce.utf8.count == 36, UUID(uuidString: nonce) != nil,
              [HelperIdentity.version, HelperIdentity.dnsVersion, HelperIdentity.coreVersion,
               HelperIdentity.tunVersion, HelperIdentity.updateCoreVersion].contains(version) else {
            reply("", HelperIdentity.version, 0, "")
            return
        }
        lock.withLock { handshakeVersion = version; deadline = .now + .seconds(5) }
        reply(nonce, version, getpid(), instance)
    }

    private func consume(_ version: Int = HelperIdentity.version) -> Bool {
        lock.withLock {
            defer { deadline = nil }
            guard handshakeVersion == version else { return false }
            return deadline.map { .now < $0 } ?? false
        }
    }

    func start(_ session: String, plan: Data, reply: @escaping @Sendable (Int) -> Void) {
        let validUntil = ContinuousClock.now + .seconds(5)
        guard consume(), let id = UUID(uuidString: session), plan.count <= 256 * 1024,
              let decoded = try? JSONDecoder().decode(ProxyPlan.self, from: plan) else {
            return reply(HelperFailure.invalid.rawValue)
        }
        reply(supervisor.whenIdle(proxyOwner: pid) { lease.start(id, plan: decoded, pid: pid, validUntil: validUntil) })
    }

    func verify(_ session: String, reply: @escaping @Sendable (Int) -> Void) {
        guard consume(), let id = UUID(uuidString: session) else { return reply(HelperFailure.invalid.rawValue) }
        reply(lease.verify(id))
    }

    func stop(_ session: String, reply: @escaping @Sendable (Int) -> Void) {
        guard consume(), let id = UUID(uuidString: session) else { return reply(HelperFailure.invalid.rawValue) }
        reply(lease.stop(id))
    }

    func dns(_ session: String, pid: Int32, port: Int, reply: @escaping @Sendable (Int) -> Void) {
        guard consume(HelperIdentity.dnsVersion), let id = UUID(uuidString: session) else {
            return reply(HelperFailure.invalid.rawValue)
        }
        if port == 0 { reply(dnsLease.update(id: id, pid: pid, port: port)) }
        else { reply(supervisor.whenIdle { dnsLease.update(id: id, pid: pid, port: port) }) }
    }

    func tun(_ session: String, operation: Int, reply: @escaping @Sendable (Int) -> Void) {
        guard consume(HelperIdentity.tunVersion), let id = UUID(uuidString: session), let operation = TUNOperation(rawValue: operation)
        else { return reply(HelperFailure.invalid.rawValue) }
        reply(supervisor.request(id, pid: pid, operation: operation) {
            dnsLease.idle && lease.permitsTUN(pid: pid)
        })
    }

    func launchCore(_ session: String, country: Data,
                    reply: @escaping @Sendable (Int, Int32, FileHandle?, FileHandle?, FileHandle?) -> Void) {
        guard consume(HelperIdentity.coreVersion), let id = UUID(uuidString: session), id.uuidString == session,
              country.count <= 32 << 20 else { return reply(HelperFailure.invalid.rawValue, 0, nil, nil, nil) }
        do {
            let handles = try supervisor.launch(id, pid: pid, country: country)
            reply(0, handles.pid, handles.input, handles.output, handles.lifetime)
            // NSXPC duplicates these handles during reply encoding. In particular,
            // the daemon must never keep an extra writer on the Core's stdin.
            handles.close()
        } catch {
            reply(((error as? HelperFailure) ?? .service).rawValue, 0, nil, nil, nil)
        }
    }

    func stopCore(_ session: String, pid: Int32, reply: @escaping @Sendable (Int) -> Void) {
        guard consume(HelperIdentity.coreVersion), let id = UUID(uuidString: session),
              id.uuidString == session, pid > 1 else { return reply(HelperFailure.invalid.rawValue) }
        reply(supervisor.stop(id, pid: self.pid, child: pid))
    }

    func updateCore(_ image: Data, reply: @escaping @Sendable (Int) -> Void) {
        guard consume(HelperIdentity.updateCoreVersion), !image.isEmpty, image.count <= 256 << 20 else {
            return reply(HelperFailure.invalid.rawValue)
        }
        reply(supervisor.whenIdle(replacingCore: true) {
            guard dnsLease.idle else { return HelperFailure.busy.rawValue }
            let status = lease.health(drain: false)
            guard status == 0 else { return status }
            do {
                try CoreUpdate.install(image)
                return 0
            } catch { return ((error as? HelperFailure) ?? .service).rawValue }
        })
    }

    func health(reply: @escaping @Sendable (Int) -> Void) {
        reply(consume() ? supervisor.whenIdle { lease.health(drain: false) } : HelperFailure.invalid.rawValue)
    }

    func drain(reply: @escaping @Sendable (Int) -> Void) {
        reply(consume() ? supervisor.whenIdle(drain: true) {
            dnsLease.drain() ? lease.health(drain: true) : HelperFailure.busy.rawValue
        } : HelperFailure.invalid.rawValue)
    }
}

private final class Service: NSObject, NSXPCListenerDelegate {
    let instance: String
    let owner: uid_t
    let requirement: String
    let lease: HelperLease
    let dnsLease: DNSLease
    let supervisor: TUNSupervisor

    init(owner: uid_t, requirement: String, lease: HelperLease, dnsLease: DNSLease, supervisor: TUNSupervisor, installation: UUID) {
        instance = installation.uuidString
        self.owner = owner
        self.requirement = requirement
        self.lease = lease
        self.dnsLease = dnsLease
        self.supervisor = supervisor
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == owner else { return false }
        #if DEBUG
        var path = [CChar](repeating: 0, count: 4096)
        guard let app = ServiceFiles.installedClient,
              proc_pidpath(connection.processIdentifier, &path, 4096) > 0,
              path.withUnsafeBufferPointer({ String(cString: $0.baseAddress!) }) == app + "/Contents/MacOS/Wayline"
        else { return false }
        #endif
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: WaylineHelperProtocol.self)
        connection.exportedObject = Endpoint(lease: lease, dnsLease: dnsLease, supervisor: supervisor, pid: connection.processIdentifier, instance: instance)
        connection.resume()
        return true
    }
}

@main enum Daemon {
    #if DEBUG
    // Keep the recovery process outside the worker that owns the control
    // socket and directory lock. Never re-execute argv[0] or a client path.
    private static func supervise(_ session: UUID, uid: uid_t, pid: pid_t, core: String, workerMode: String) -> Int32 {
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(getpid(), &path, 4096) > 0 else { return 1 }
        let binary = URL(fileURLWithPath: path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
        let stage = binary.deletingLastPathComponent()
        var folder = stat(), file = stat()
        guard stage.deletingLastPathComponent().path == "/private/var/run",
              stage.lastPathComponent.hasPrefix("wayline."),
              lstat(stage.path, &folder) == 0, folder.st_uid == 0,
              folder.st_mode & S_IFMT == S_IFDIR, folder.st_mode & 0o022 == 0,
              lstat(binary.path, &file) == 0, file.st_uid == 0,
              file.st_mode & S_IFMT == S_IFREG, file.st_mode & 0o022 == 0, file.st_nlink == 1
        else { return 1 }
        let worker = Process()
        worker.executableURL = binary
        worker.arguments = [workerMode, session.uuidString, String(uid), String(pid)]
        worker.environment = [:]
        do { try worker.run() } catch { return 1 }
        worker.waitUntilExit()
        if worker.terminationReason == .exit && (0...3).contains(worker.terminationStatus) {
            return worker.terminationStatus
        }
        // A crash cannot execute the worker's normal cleanup. Preserve an
        // unsuccessful start result even when independent recovery succeeds.
        return wayline_tun_recover(session.uuidString, core) == 0 ? 4 : 3
    }
    #endif

    static func main() {
        let args = CommandLine.arguments
        #if DEBUG
        // Explicit root grant for the signed development app. Never exposed over
        // the installed proxy/DNS XPC protocol.
        if args.count >= 3, let session = UUID(uuidString: args[2]), getuid() == 0, geteuid() == 0 {
            umask(0o077)
            if args.count == 3, args[1] == "--recover-tun",
               let core = try? HelperIdentity.requirement(client: false, core: true) {
                exit(wayline_tun_recover(session.uuidString, core))
            }
            if args.count == 5, ["--single-target", "--dual-target", "--dual-worker", "--default-ipv4", "--default-worker", "--check-default",
                                 "--scoped-ipv4", "--scoped-worker"].contains(args[1]), let uid = uid_t(args[3]),
               let pid = pid_t(args[4]), let app = try? HelperIdentity.requirement(client: true),
               let core = try? HelperIdentity.requirement(client: false, core: true) {
                let workers = ["--dual-target": "--dual-worker", "--default-ipv4": "--default-worker",
                               "--scoped-ipv4": "--scoped-worker"]
                if let worker = workers[args[1]] {
                    exit(supervise(session, uid: uid, pid: pid, core: core, workerMode: worker))
                }
                let scope: TUNScope
                switch args[1] {
                case "--single-target": scope = TUN_SINGLE
                case "--dual-worker": scope = TUN_DUAL
                case "--scoped-worker": scope = TUN_SCOPED_IPV4
                case "--default-worker": scope = TUN_DEFAULT_IPV4
                case "--check-default": scope = TUN_CHECK_DEFAULT
                default: exit(1)
                }
                exit(wayline_tun_start(session.uuidString, uid, pid, app, core, scope))
            }
        }
        #endif
        let root = HelperIdentity.root
        var path = [CChar](repeating: 0, count: 4096)
        guard getuid() == 0, geteuid() == 0, proc_pidpath(getpid(), &path, 4096) > 0,
              path.withUnsafeBufferPointer({ String(cString: $0.baseAddress!) }) ==
                  HelperIdentity.executable
        else { exit(77) }
        umask(0o077)
        guard let core = try? HelperIdentity.requirement(client: false, core: true) else { exit(77) }
        let transaction = ProxyTransaction(backend: MacProxyBackend(),
            directory: URL(fileURLWithPath: root + "/Recovery", isDirectory: true))
        if args.dropFirst() == ["--recover"] {
            do {
                let recovered = ManagedCore.recover(requirement: core)
                let tunResult = wayline_tun_recover_daily(core)
                try transaction.recover()
                guard recovered, tunResult == 0 else { throw HelperFailure.tunRecovery }
                print(String(localized: "Wayline 恢复检查完成。", table: "Runtime"))
                exit(0)
            } catch {
                print(String(localized: "恢复未通过核验，请检查系统网络设置和受保护的恢复记录。", table: "Runtime"))
                exit(1)
            }
        }
        guard CommandLine.arguments.count == 1,
              let text = try? String(contentsOfFile: root + "/owner", encoding: .utf8),
              let uid = uid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), uid != 0,
              let installation = ServiceFiles.installation(owner: uid),
              let owner = try? ListenerOwner(uid: uid),
              let requirement = try? HelperIdentity.requirement(client: true)
        else { exit(77) }
        let lease = HelperLease(transaction: transaction, owns: owner.owns)
        lease.tick()
        let dns = DNSLease(owner: owner)
        let supervisor = TUNSupervisor(owner: owner, core: core)
        let service = Service(owner: uid, requirement: requirement, lease: lease, dnsLease: dns, supervisor: supervisor, installation: installation)
        let listener = NSXPCListener(machServiceName: HelperIdentity.mach)
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = service
        listener.resume()
        let observer = MacProxyObserver { lease.tick(network: true) }
        let watch = InstalledFile(path: HelperIdentity.executable)
        let timer = LeaseTimer.start {
            dns.tick()
            supervisor.tick()
            if watch.isOriginal {
                lease.tick()
            } else if lease.terminate() == 0 {
                supervisor.terminate()
                // SuccessfulExit=false prevents launchd from respawning a removed service.
                exit(0)
            }
        }
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        terminate.setEventHandler { @Sendable in
            _ = lease.terminate()
            supervisor.terminate()
            exit(0)
        }
        terminate.resume()
        withExtendedLifetime((service, listener, observer, timer, terminate)) { dispatchMain() }
    }
}
