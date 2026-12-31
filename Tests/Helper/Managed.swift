
#if MANAGED_RUNTIME
import WaylineRuntimeAPI
import WaylineDomain
#endif

// Compiled only by test-managed-helper.sh alongside the actual XPC endpoints.
nonisolated(unsafe) private let fixtureListener = NSXPCListener.anonymous()
private func wayline_tun_recover_daily(_ requirement: String) -> Int { 0 }

private final class DNSLease {
    var idle = true
    func update(id: UUID, pid: pid_t, port: Int) -> Int { idle = port == 0; return 0 }
    func drain() -> Bool { idle }
}

private final class MemoryBackend: ProxyBackend {
    var current = ProxySnapshot(present: false, enabled: false, configuration: nil)
    func lock() {}
    func unlock() {}
    func preflight() -> [String: Any] { current.configuration ?? [:] }
    var offline = false
    var readable = true
    func targets(_ plan: ProxyPlan) throws -> [String] {
        guard readable else { throw ProxyTransactionError.unavailable }
        return offline ? [] : ["test"]
    }
    func read(_ service: String) -> ProxySnapshot? { current }
    func write(_ snapshot: ProxySnapshot, service: String) { current = snapshot }
    func commit() {}
    func effective(_ plan: ProxyPlan) -> Bool { current.enabled }
    func restored(_ plan: ProxyPlan, services: [String]) -> Bool { !ProxySnapshot.hasConflict(preflight()) }
}

@main private enum ManagedFixture {
    static let installation = UUID()
    #if MANAGED_RUNTIME
    static let work = Bundle.main.bundleURL.deletingLastPathComponent()
    #else
    static let work = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    #endif
    static let id = UUID()
    static var root: String { work.path + "/run/wl-" + id.uuidString }

    @discardableResult
    static func request(_ command: Command) async throws -> CorePipes? {
        try await Exchange().run(command, installation: installation)
    }

    static func reject(_ command: Command, _ expected: HelperFailure) async throws {
        do {
            try await request(command)
            fatalError("Unexpected success")
        } catch let error as HelperFailure {
            precondition(error == expected, "Unexpected Helper status \(error.rawValue)")
        }
    }

    static func echo(_ input: FileHandle, _ output: FileHandle, _ command: String) throws {
        let bytes = Data(command.utf8)
        try input.write(contentsOf: bytes)
        let ack = try output.read(upToCount: bytes.count)
        precondition(ack == bytes)
    }

    static func port(_ output: FileHandle) throws -> Int {
        guard let pair = try output.read(upToCount: 2), pair.count == 2 else { fatalError("No fixture port") }
        return Int(pair[0]) << 8 | Int(pair[1])
    }

    static func exited(_ pipes: CorePipes) throws {
        var poller = pollfd(fd: pipes.lifetime.fileDescriptor, events: Int16(POLLIN), revents: 0)
        precondition(poll(&poller, 1, 7000) > 0)
        let event = try pipes.lifetime.read(upToCount: 1)
        precondition(event == nil && kill(pipes.pid, 0) == -1 && errno == ESRCH)
    }

    static func mode(_ path: String) -> mode_t {
        var info = stat()
        precondition(lstat(path, &info) == 0 && info.st_uid == getuid())
        return info.st_mode & 0o777
    }

    static func checkOtherProxy() async throws {
        let child = Process(), input = Pipe(), output = Pipe()
        let home = work.appending(path: "other")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        child.executableURL = URL(fileURLWithPath: HelperIdentity.coreExecutable)
        child.arguments = ["run-managed-v1"]
        child.currentDirectoryURL = home
        child.environment = ["HOME": home.path, "TMPDIR": home.path, "WAYLINE_APP_PID": String(getpid()),
                             "WAYLINE_APP_UID": String(getuid())]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer { try? input.fileHandleForWriting.close(); child.waitUntilExit() }
        let foreign = try port(output.fileHandleForReading)
        let plan = ProxyPlan(http: foreign, https: nil, socks: nil, services: nil, exceptions: [], simple: true)
        try await reject(.start(UUID(), JSONEncoder().encode(plan)), .identity)
        try await reject(.tun(UUID(), .start), .tunConflict)
    }

    static func main() async throws {
        guard getuid() != 0, work.path.hasPrefix("/private/tmp/wlh.") || work.path.hasPrefix("/tmp/wlh.") else {
            exit(64)
        }
        alarm(60)
        if CommandLine.arguments.dropFirst().first == "orphan" {
            let orphan = try ManagedCore(id: id, client: getpid())
            let pipes = try orphan.run(uid: getuid(), country: Data()) {}
            _ = try port(pipes.output)
            try echo(pipes.input, pipes.output, "H")
            _exit(0)
        }

        let requirement = try HelperIdentity.requirement(client: false, core: true)
        let owner = try ListenerOwner(uid: getuid())
        let supervisor = TUNSupervisor(owner: owner, core: requirement)
        let store = MemoryBackend()
        let transaction = ProxyTransaction(backend: store, directory: work.appending(path: "recovery"))
        let lease = HelperLease(transaction: transaction, owns: owner.owns)
        let agent = Service(owner: getuid(), requirement: try HelperIdentity.requirement(client: true), lease: lease,
                            dnsLease: DNSLease(), supervisor: supervisor, installation: installation)
        fixtureListener.delegate = agent
        fixtureListener.resume()
        defer { fixtureListener.invalidate(); withExtendedLifetime(agent) {} }

        #if MANAGED_RUNTIME
        // Send an actual signed Mihomo image through NSXPC before launching it.
        let binary = URL(fileURLWithPath: HelperIdentity.coreExecutable)
        let image = try Data(contentsOf: binary)
        try await request(.updateCore(image))
        let installed = try Data(contentsOf: binary)
        precondition(installed == image)
        try await verifyRuntime(store)
        #else
        let target = URL(fileURLWithPath: HelperIdentity.coreExecutable)
        let original = try Data(contentsOf: target)
        let next = try Data(contentsOf: work.appending(path: "next"))
        precondition(original != next)
        try await reject(.updateCore(Data()), .invalid)
        try await reject(.updateCore(Data(contentsOf: work.appending(path: "check"))), .identity)
        var damaged = next
        damaged[damaged.count / 2] ^= 1
        try await reject(.updateCore(damaged), .identity)
        let dns = UUID()
        try await request(.dns(dns, getpid(), 53))
        try await reject(.updateCore(next), .busy)
        try await request(.dns(dns, getpid(), 0))
        let untouched = try Data(contentsOf: target)
        precondition(untouched == original)
        try await request(.updateCore(next))
        let replaced = try Data(contentsOf: target)
        precondition(replaced == next && mode(target.path) == 0o755)
        precondition(!FileManager.default.fileExists(atPath: target.path + ".update"))
        try ServiceFiles.verifyCore()
        // The signed Core receives exclusively the staged country snapshot,
        // controlled process environment and live stdin/stdout channels.
        let country = Data(repeating: 42, count: 256 << 10)
        let launch = Command.launchCore(id, country)
        let blank = Command.launchCore(id, Data())
        let session = UUID(), proxy = UUID()
        try await reject(.tun(session, .start), .expired)
        precondition(chmod(HelperIdentity.coreExecutable, 0o644) == 0)
        try await reject(blank, .identity)
        precondition(chmod(HelperIdentity.coreExecutable, 0o755) == 0)
        precondition(symlink(work.path, root) == 0)
        try await reject(blank, .unavailable)
        precondition(unlink(root) == 0)
        guard let pipes = try await request(launch) else { fatalError("No handles") }
        let value = try port(pipes.output)
        supervisor.tick()
        precondition(mode(root) == 0o711 && mode(root + "/private") == 0o700)
        precondition(mode(root + "/private/country.snapshot") == 0o600)
        let snapshot = try Data(contentsOf: URL(fileURLWithPath: root + "/private/country.snapshot"))
        precondition(snapshot == country && !ManagedCore.recover(requirement: requirement))
        try await reject(launch, .busy)
        try await reject(.drain, .busy)
        try await reject(.updateCore(original), .busy)
        try await reject(.stopCore(id, pipes.pid + 1), .expired)
        try await reject(.stopCore(UUID(), pipes.pid), .expired)
        try echo(pipes.input, pipes.output, "P")
        try await checkOtherProxy()

        // The simulated system proxy remains independently effective during TUN.
        let plan = ProxyPlan(http: value, https: value, socks: value, services: nil, exceptions: [], simple: true)
        let planBytes = try JSONEncoder().encode(plan)
        let offer = UUID(), takeover = UUID()
        store.current = ProxySnapshot(present: true, enabled: true, configuration: [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": value
        ])
        try await reject(.start(offer, planBytes), .matchingProxy)
        precondition(store.current.configuration?["HTTPSEnable"] == nil)
        var confirmed = plan
        confirmed.confirmation = offer
        try await request(.start(takeover, JSONEncoder().encode(confirmed)))
        try await request(.verify(takeover))
        try await request(.stop(takeover))
        precondition(store.current.configuration?["HTTPEnable"] as? Int == 0)
        store.current = ProxySnapshot(present: false, enabled: false, configuration: nil)
        let interrupted = UUID()
        try await request(.start(interrupted, planBytes))
        store.readable = false
        try await reject(.verify(interrupted), .service)
        store.readable = true
        // An accepted stop reports the retired session's failure. A second
        // request with that ID must agree, even after a lost first reply.
        try await reject(.stop(interrupted), .verificationFailed)
        try await reject(.stop(interrupted), .verificationFailed)
        try await reject(.stop(UUID()), .expired)
        precondition(!store.current.enabled)
        try await request(.start(proxy, planBytes))
        precondition(store.current.enabled)
        try await request(.dns(UUID(), pipes.pid, 1053))
        try await reject(.tun(session, .start), .busy)
        try await request(.dns(UUID(), pipes.pid, 0))
        try await request(.tun(session, .start))
        try await reject(.dns(UUID(), pipes.pid, 1053), .busy)
        let grant = try FileManager.default.destinationOfSymbolicLink(atPath: root + "/grant")
        precondition(grant == session.uuidString && symlink(grant, root + "/mounted") == 0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                group.addTask { try await request(.tun(session, .renew)) }
                group.addTask { try await request(.verify(proxy)) }
            }
            try await group.waitForAll()
        }
        try await reject(.tun(UUID(), .stop), .busy)
        precondition(unlink(root + "/mounted") == 0)
        try await request(.tun(session, .stop))
        store.offline = true
        try await reject(.verify(proxy), .waitingForNetwork)
        store.offline = false
        try await request(.verify(proxy))

        // Let the next TUN grant expire while the system proxy renews. The
        // stand-in notices revocation and removes its own marker. Neither its
        // process nor the verified proxy lease should be replaced.
        let expiring = UUID()
        try await request(.tun(expiring, .start))
        try echo(pipes.input, pipes.output, "M")
        try await request(.tun(expiring, .renew))
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(3050))
            try await request(.verify(proxy))
        }
        supervisor.tick()
        try await reject(.tun(expiring, .renew), .expired)
        try await request(.verify(proxy))
        try await request(.stop(proxy))
        precondition(!store.current.enabled)
        try echo(pipes.input, pipes.output, "P")
        try pipes.input.close()
        try exited(pipes)
        precondition(!FileManager.default.fileExists(atPath: root))

        // Missing lifetime receiver models lost XPC reply and client death.
        // Keep stdin open and ignore SIGTERM to require the independent timer.
        guard let lost = try await request(blank) else { fatalError("No dropped-reply fixture") }
        _ = try port(lost.output)
        try echo(lost.input, lost.output, "H")
        try lost.lifetime.close()
        supervisor.tick()
        precondition(kill(lost.pid, 0) == -1 && errno == ESRCH)

        // An old stop cannot affect the replacement launched with the same
        // application UUID. An unresponsive child must still be reclaimable.
        guard let stuck = try await request(blank) else { fatalError("No replacement") }
        _ = try port(stuck.output)
        try await reject(.stopCore(id, pipes.pid), .expired)
        try echo(stuck.input, stuck.output, "H")
        try await request(.stopCore(id, stuck.pid))
        try exited(stuck)

        // An inconclusive detached-device check retains the recovery record.
        guard let crash = try await request(blank) else { fatalError("No crash fixture") }
        _ = try port(crash.output)
        try await request(.tun(session, .start))
        precondition(symlink(grant, root + "/mounted") == 0)
        precondition(FileManager.default.createFile(atPath: root + "/blocked", contents: Data()))
        try crash.input.write(contentsOf: Data("X".utf8))
        try exited(crash)
        try await reject(blank, .tunRecovery)
        precondition(unlink(root + "/blocked") == 0)
        try await request(.health)
        precondition(!FileManager.default.fileExists(atPath: root))

        let launcher = Process()
        launcher.executableURL = work.appending(path: "check")
        launcher.arguments = ["orphan"]
        try launcher.run()
        launcher.waitUntilExit()
        guard launcher.terminationStatus == 0 else {
            print("Fixture launcher failed", launcher.terminationReason.rawValue, launcher.terminationStatus)
            exit(1)
        }
        precondition(!ManagedCore.recover(requirement: "identifier \"wrong\""))
        precondition(ManagedCore.recover(requirement: requirement))
        let remaining = try FileManager.default.contentsOfDirectory(atPath: work.path + "/run")
        precondition(remaining.isEmpty)
        try await request(.updateCore(original))
        let restored = try Data(contentsOf: target)
        precondition(restored == original)
        print("PASS signed Core update, rollback, rejected images and busy leases")
        print("PASS managed Core XPC pipes, independent leases, listener identity, stale stops, crash and orphan recovery")
        #endif
    }

    #if MANAGED_RUNTIME
    static func verifyRuntime(_ store: MemoryBackend) async throws {
        let base = work.appending(path: "desktop")
        let child = CoreProcess(executable: URL(fileURLWithPath: HelperIdentity.coreExecutable),
                                expectedSHA256: Data(), lockDirectory: base) { id, data in
            guard let result = try await request(.launchCore(id, data)) else { fatalError("no pipes") }
            return (result.pid, result.input, result.output, result.lifetime, {
                _ = try? await request(.stopCore(id, result.pid))
            })
        }
        guard let value = Int(CommandLine.arguments[1]) else { fatalError("missing fixture port") }
        let yaml = Data("""
        mode: rule
        mixed-port: \(value)
        allow-lan: false
        bind-address: 127.0.0.1
        rules: [ "MATCH,REJECT" ]
        """.utf8)
        let api = try await child.start(yaml: yaml)
        guard api.managed, api.pid > 1, try await api.configs().mixedPort == value else { fatalError("invalid child") }
        var proxy = UUID()
        let plan = ProxyPlan(http: value, https: value, socks: value, services: nil, exceptions: [], simple: true)
        try await request(.start(proxy, JSONEncoder().encode(plan)))
        // Network validation can abort before policy publication. The same
        // managed Core must survive a fresh attachment and system proxy changes.
        enum Trial: CaseIterable { case invalidSnapshot, staleSession, proxySwitch, restart }
        for trial in Trial.allCases {
            let session = UUID()
            let before = try await api.configs()
            guard !before.tun.enable, let version = before.dnsVersion else { fatalError("no starting version") }
            try await request(.tun(session, .start))
            try await api.setTUN(session, enabled: true)
            let after = try await api.configs()
            guard after.tun.enable, after.tun.session == session.uuidString else { fatalError("unpublished TUN") }
            var settings = DNSSettings()
            settings.servers = []
            settings.primary = []
            settings.bootstrap = ""
            var host = DNSHost()
            host.name = "relay.example.org"
            host.addresses = "127.0.0.1"
            settings.hosts = [host]
            let routes = DNSRoutes(names: [:], version: version)
            if trial == .staleSession {
                do {
                    try await api.installTUNDNS(UUID(), settings: settings, network: .init(), routes: routes)
                    fatalError("wrong session accepted")
                } catch ControllerError.rejected(409) {}
            }
            if trial != .invalidSnapshot {
                try await api.installTUNDNS(session, settings: settings, network: .init(), routes: routes)
                do {
                    _ = try await api.tunDNS(UUID(), routes: routes, operation: .clear, after: 0)
                    fatalError("wrong DNS owner")
                } catch ControllerError.rejected(409) {}
                var next = settings
                next.record = true
                next.hosts[0].addresses = "192.0.2.12"
                for op in [TUNDNSOperation.stats, .update(next, 1), .clear, .erase, .update(settings, 2)] {
                    let snapshot = try await api.tunDNS(session, routes: routes, operation: op, after: 0)
                    guard snapshot.recording == (op != .stats && op != .update(settings, 2)),
                          snapshot.cursor == 0, snapshot.count == 0 else { fatalError("unexpected DNS snapshot") }
                }
                var query = DNSRequest("probe", config: settings, network: .init(), routes: routes)
                query.domain = host.name
                query.tests = [DNSServer("policy")]
                let result = try await api.probeDNS(session, routes: routes, revision: 2, query: query)
                guard result.records?.first?.address == host.addresses else { fatalError("TUN policy probe") }
                guard result.records?.first?.status == "NOERROR", result.web == nil else { fatalError("unexpected HTTPS") }
                var web = DNSRequest("https", config: settings, network: .init(), routes: routes)
                web.domain = host.name
                web.addresses = [host.addresses]
                for follow in [true, false] {
                    web.follow = follow
                    let verified = try await api.probeDNS(session, routes: routes, revision: 2, query: web)
                    guard verified.records == nil, verified.web?.first?.failure == "skipped" else {
                        fatalError("unexpected loopback HTTPS")
                    }
                }
                for name in ["rule", "direct", "node", "dns-ready"] {
                    var info = stat()
                    guard lstat(Child.linkDirectory! + "/" + name, &info) != 0, errno == ENOENT else {
                        fatalError("unexpected DNS worker")
                    }
                }
            }
            try await request(.tun(session, .renew))
            try await request(.verify(proxy))
            if trial == .proxySwitch {
                try await request(.stop(proxy))
                guard !store.current.enabled, try await api.configs().tun.enable else { fatalError("lost TUN") }
                try await reject(.start(proxy, JSONEncoder().encode(plan)), .busy)
                proxy = UUID()
                try await request(.start(proxy, JSONEncoder().encode(plan)))
            }
            try await api.setTUN(session, enabled: false)
            try await request(.tun(session, .stop))
            try await request(.verify(proxy))
            let detached = try await api.configs()
            let live = try await child.liveController()
            guard live.pid == api.pid, before.generation == detached.generation, !detached.tun.enable,
                  detached.mixedPort == value, detached.dnsVersion == version else { fatalError("lost continuity") }
            print("PASS TUN, session DNS and proxy coexistence", trial)
        }
        try await request(.stop(proxy))
        await child.stop()
        try await request(.health)
        let restarted = try await child.start(yaml: yaml)
        guard api.pid != restarted.pid, try await restarted.configs().mixedPort == value else { fatalError("no fresh instance") }
        precondition(restarted.pid > 1 && kill(restarted.pid, SIGKILL) == 0)
        await child.waitForExit()
        try await request(.health)
        let afterCrash = try await child.start(yaml: yaml)
        guard restarted.pid != afterCrash.pid, try await afterCrash.configs().mixedPort == value else { fatalError("recovery failed") }
        await child.stop()
        try await request(.health)
        print("PASS child crash recovery, full stop, restart, independent leases and cleanup")
    }
    #endif
}
