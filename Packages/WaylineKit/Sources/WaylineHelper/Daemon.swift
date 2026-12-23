import Foundation
import WaylineProxyService

private final class Endpoint: NSObject, WaylineHelperProtocol {
    let lease: HelperLease
    let dnsLease: DNSLease
    let instance: String
    private let lock = NSLock()
    private var deadline: ContinuousClock.Instant?

    init(lease: HelperLease, dnsLease: DNSLease, instance: String) {
        self.lease = lease
        self.dnsLease = dnsLease
        self.instance = instance
    }

    func handshake(_ nonce: String, version: Int, reply: @escaping @Sendable (String, Int, Int32, String) -> Void) {
        guard nonce.utf8.count == 36, UUID(uuidString: nonce) != nil,
              (version == HelperIdentity.version || version == HelperIdentity.dnsVersion) else {
            reply("", HelperIdentity.version, 0, "")
            return
        }
        lock.withLock { deadline = .now + .seconds(5) }
        reply(nonce, version, getpid(), instance)
    }

    private func consume() -> Bool {
        lock.withLock {
            defer { deadline = nil }
            return deadline.map { .now < $0 } ?? false
        }
    }

    func start(_ session: String, plan: Data, reply: @escaping @Sendable (Int) -> Void) {
        guard consume(), let id = UUID(uuidString: session), plan.count <= 256 * 1024,
              let decoded = try? JSONDecoder().decode(ProxyPlan.self, from: plan) else {
            return reply(HelperFailure.invalid.rawValue)
        }
        reply(lease.start(id, plan: decoded))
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
        guard consume(), let id = UUID(uuidString: session) else { return reply(HelperFailure.invalid.rawValue) }
        reply(dnsLease.update(id: id, pid: pid, port: port))
    }

    func health(reply: @escaping @Sendable (Int) -> Void) {
        reply(consume() ? lease.health(drain: false) : HelperFailure.invalid.rawValue)
    }

    func drain(reply: @escaping @Sendable (Int) -> Void) {
        reply(consume() && dnsLease.drain() ? lease.health(drain: true) : HelperFailure.busy.rawValue)
    }
}

private final class Service: NSObject, NSXPCListenerDelegate {
    let instance: String
    let owner: uid_t
    let requirement: String
    let lease: HelperLease
    let dnsLease: DNSLease

    init(owner: uid_t, requirement: String, lease: HelperLease, dnsLease: DNSLease, installation: UUID) {
        instance = installation.uuidString
        self.owner = owner
        self.requirement = requirement
        self.lease = lease
        self.dnsLease = dnsLease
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
        connection.exportedObject = Endpoint(lease: lease, dnsLease: dnsLease, instance: instance)
        connection.resume()
        return true
    }
}

@main enum Daemon {
    static func main() {
        let root = HelperIdentity.root
        var path = [CChar](repeating: 0, count: 4096)
        guard getuid() == 0, geteuid() == 0, proc_pidpath(getpid(), &path, 4096) > 0,
              path.withUnsafeBufferPointer({ String(cString: $0.baseAddress!) }) ==
                  HelperIdentity.executable
        else { exit(77) }
        umask(0o077)
        let transaction = ProxyTransaction(backend: MacProxyBackend(),
            directory: URL(fileURLWithPath: root + "/Recovery", isDirectory: true))
        if CommandLine.arguments.dropFirst() == ["--recover"] {
            do {
                try transaction.recover()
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
        let service = Service(owner: uid, requirement: requirement, lease: lease, dnsLease: dns, installation: installation)
        let listener = NSXPCListener(machServiceName: HelperIdentity.mach)
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = service
        listener.resume()
        let observer = MacProxyObserver { lease.tick(network: true) }
        let watch = InstalledFile(path: HelperIdentity.executable)
        let timer = LeaseTimer.start {
            dns.tick()
            if watch.isOriginal {
                lease.tick()
            } else if lease.terminate() == 0 {
                // SuccessfulExit=false prevents launchd from respawning a removed service.
                exit(0)
            }
        }
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        terminate.setEventHandler { @Sendable in
            _ = lease.terminate()
            exit(0)
        }
        terminate.resume()
        withExtendedLifetime((service, listener, observer, timer, terminate)) { dispatchMain() }
    }
}
