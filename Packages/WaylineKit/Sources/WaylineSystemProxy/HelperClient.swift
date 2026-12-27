import WaylineProxyService
import CryptoKit
import Foundation
import ServiceManagement
import os

private enum Command: Sendable {
    case updateCore(Data)
    case launchCore(UUID, Data), stopCore(UUID, Int32)
    case tun(UUID, TUNOperation)
    case dns(UUID,Int32,Int), health, drain, start(UUID, Data), stop(UUID), verify(UUID)
}

private struct CorePipes: Sendable {
    let pid: Int32
    let input, output, lifetime: FileHandle
}

// A handshake authorizes one bounded operation. Reconnection always repeats
// both signature checks, the root check and the version negotiation.
private final class Exchange: @unchecked Sendable {
    private let connection = NSXPCConnection(machServiceName: HelperIdentity.mach, options: .privileged)
    private let continuation = OSAllocatedUnfairLock<CheckedContinuation<CorePipes?, Error>?>(initialState: nil)

    private func finish(_ error: HelperFailure?, pipes: CorePipes? = nil) {
        let pending = continuation.withLock { slot in
            defer { slot = nil }
            return slot
        }
        guard let pending else { return }
        connection.invalidate()
        if let error { pending.resume(throwing: error) } else { pending.resume(returning: pipes) }
    }

    @discardableResult
    func run(_ command: Command, installation: UUID) async throws -> CorePipes? {
        connection.remoteObjectInterface = NSXPCInterface(with: WaylineHelperProtocol.self)
        connection.setCodeSigningRequirement(try HelperIdentity.requirement(client: false))
        connection.resume()
        return try await withCheckedThrowingContinuation { callback in
            continuation.withLock { $0 = callback }
            let timeout: Double = switch command {
            case .tun(_, .stop): 26
            case .updateCore: 60
            default: 10
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in finish(.timeout) }
            guard let remote = connection.remoteObjectProxyWithErrorHandler({ [self] _ in finish(.unavailable) })
                    as? WaylineHelperProtocol else { return finish(.unavailable) }
            let nonce = UUID().uuidString
            let expected = switch command {
            case .updateCore: HelperIdentity.updateCoreVersion
            case .launchCore, .stopCore: HelperIdentity.coreVersion
            case .tun: HelperIdentity.tunVersion
            case .dns: HelperIdentity.dnsVersion
            default: HelperIdentity.version
            }
            remote.handshake(nonce, version: expected) { [self] echo, version, pid, instance in
                guard version == expected else { return finish(.incompatibleProtocol) }
                guard echo == nonce, UUID(uuidString: instance) == installation, pid > 1,
                      pid == connection.processIdentifier, connection.effectiveUserIdentifier == 0 else {
                    return finish(.identity)
                }
                guard continuation.withLock({ $0 != nil }) else { return }
                guard let remote = connection.remoteObjectProxyWithErrorHandler({ [self] _ in finish(.unavailable) })
                        as? WaylineHelperProtocol else { return finish(.unavailable) }
                let reply: @Sendable (Int) -> Void = { [self] result in
                    finish(result == 0 ? nil : HelperFailure(rawValue: result) ?? .unavailable)
                }
                switch command {
                case .launchCore(let session, let country):
                    remote.launchCore(session.uuidString, country: country) { [self] result, pid, input, output, lifetime in
                        guard result == 0 else { return reply(result) }
                        guard pid > 1, let input, let output, let lifetime else { return finish(.invalid) }
                        finish(nil, pipes: CorePipes(pid: pid, input: input, output: output, lifetime: lifetime))
                    }
                case .stopCore(let id, let pid): remote.stopCore(id.uuidString, pid: pid, reply: reply)
                case .tun(let id, let op): remote.tun(id.uuidString, operation: op.rawValue, reply: reply)
                case .dns(let id, let pid, let port): remote.dns(id.uuidString, pid: pid, port: port, reply: reply)
                case .updateCore(let image): remote.updateCore(image, reply: reply)
                case .health: remote.health(reply: reply)
                case .drain: remote.drain(reply: reply)
                case .start(let id, let data): remote.start(id.uuidString, plan: data, reply: reply)
                case .verify(let id): remote.verify(id.uuidString, reply: reply)
                case .stop(let id): remote.stop(id.uuidString, reply: reply)
                }
            }
        }
    }
}

public actor HelperClient {
    private var session: UUID?
    // Proxy publication and DNS have independent leases in the daemon.
    // A proxy transition may span several DNS heartbeats.
    enum Transition {
        case idle, proxy, maintenance

        func allowsDNS(port: Int) -> Bool {
            self != .maintenance || port == 0
        }
    }
    private var transition = Transition.idle
    private let perform: @MainActor @Sendable (ServiceOperation) throws -> Void
    private let log = Logger(subsystem: HelperIdentity.label, category: "lifecycle")

    public init(perform: @escaping @MainActor @Sendable (ServiceOperation) throws -> Void) {
        self.perform = perform
    }

    public nonisolated var registration: ServiceRegistration {
        .resolve(absent: ServiceFiles.absent, installation: ServiceFiles.installation(owner: getuid()),
                 status: SMAppService.statusForLegacyPlist(at: URL(fileURLWithPath: HelperIdentity.plist)))
    }
    public var status: String { registration.description }

    private func requireInstalledApp() throws {
        #if DEBUG
        guard Bundle.main.bundleIdentifier == HelperIdentity.clientID else { throw HelperFailure.installation }
        #endif
        guard Bundle.main.bundleURL.resolvingSymlinksInPath().path == HelperIdentity.app,
              getuid() != 0, getuid() == geteuid() else { throw HelperFailure.installation }
    }

    private func request(_ command: Command) async throws {
        try requireInstalledApp()
        let state = registration
        let target = try state.target()
        switch command {
        case .updateCore, .launchCore, .stopCore: throw HelperFailure.invalid
        case .tun(_, .start):
            try state.requirePermission()
            try ServiceFiles.verifyManagedInstallation()
        case .health:
            try ServiceFiles.verifyManagedInstallation()
        case .start, .dns:
            #if !DEBUG
            try HelperCode.verify(installed: URL(fileURLWithPath: HelperIdentity.executable),
                                  bundled: Bundle.main.bundleURL.appending(path: "Contents/Helpers/WaylineHelper"),
                                  requirement: HelperIdentity.requirement(client: false))
            #endif
            if case .dns(_, _, let port) = command, port != 0 { try state.requirePermission() }
            if case .start = command { try state.requirePermission() }
        case .stop, .drain, .verify, .tun: break
        }
        do {
            try await Exchange().run(command, installation: target)
        } catch HelperFailure.unavailable {
            // A transition to disabled can invalidate an in-flight connection.
            if case .pending = registration { throw HelperFailure.approval }
            throw HelperFailure.unavailable
        }
    }

    /// Only the newly installed, signed app supplies the bytes. No client paths
    /// are opened with root privileges, even when the upgrade came from a script.
    public static func synchronizeCore(installation: UUID) async throws {
        let app = Bundle.main.bundleURL
        guard getuid() != 0, getuid() == geteuid(), app.path == HelperIdentity.app,
              let service = try ServiceFiles.reusableInstallation(for: app),
              service.id == installation else { throw HelperFailure.installation }
        guard service.updateCore else { return }
        let state = SMAppService.statusForLegacyPlist(at: URL(fileURLWithPath: HelperIdentity.plist))
        try ServiceRegistration.resolve(absent: false, installation: installation, status: state).requirePermission()
        let image = try Data(contentsOf: app.appending(path: "Contents/Helpers/WaylineCore"))
        let digest = try Data(contentsOf: app.appending(path: "Contents/Resources/Core.sha256"))
        guard Data(SHA256.hash(data: image)) == digest else { throw HelperFailure.identity }
        try await Exchange().run(.updateCore(image), installation: installation)
        guard ServiceFiles.installation(owner: getuid()) == installation else { throw HelperFailure.changed }
        try ServiceFiles.verifyManagedInstallation()
    }

    public func verifyTUNInstallation() async throws {
        try requireInstalledApp()
        let state = registration
        try state.requirePermission()
        try ServiceFiles.verifyManagedInstallation()
        // Verify the live daemon before replacing a working local instance.
        // A health check deliberately rejects a published system proxy.
        try await Exchange().run(session.map(Command.verify) ?? .health, installation: state.target())
    }

    // No automatic authorization. With no compatible service, the app may
    // still run its ordinary local proxy. Once a launch has been requested
    // never start another process on an ambiguous result.
    public func launchCore(_ id: UUID, country: Data) async throws ->
        (pid: Int32, input: FileHandle, output: FileHandle, lifetime: FileHandle, stop: @Sendable () async -> Void)? {
        guard case .eligible(let installation) = registration else { return nil }
        guard transition != .maintenance else { throw HelperFailure.busy }
        do {
            try requireInstalledApp()
            try ServiceFiles.verifyManagedInstallation()
        } catch {
            return nil
        }
        try Task.checkCancellation()
        guard let pipes = try await Exchange().run(.launchCore(id, country), installation: installation)
        else { throw HelperFailure.unavailable }
        let pid = pipes.pid
        return (pid, pipes.input, pipes.output, pipes.lifetime, {
            _ = try? await Exchange().run(.stopCore(id, pid), installation: installation)
        })
    }

    public func tun(_ id: UUID, operation: TUNOperation) async throws {
        guard transition != .maintenance else { throw HelperFailure.busy }
        try await request(.tun(id, operation))
    }

    public func dns(_ session: UUID, pid: Int32, port: Int) async throws {
        guard transition.allowsDNS(port: port) else { throw HelperFailure.busy }
        try await request(.dns(session, pid, port))
    }

    public func health() async throws {
        try await request(.health)
        log.notice("Root XPC identity, installation, protocol and recovery verified")
    }

    public func register() async throws { try await install(activate: false) }
    public func activate() async throws { try await install(activate: true) }

    private func install(activate: Bool) async throws {
        guard transition == .idle, session == nil else { throw HelperFailure.busy }
        try requireInstalledApp()
        transition = .maintenance
        defer { transition = .idle }
        if let operation = try registration.registrationAction(activate: activate) {
            if case .activate = operation {
                // An idle job can be woken by XPC without any administrator UI.
                do { try await health(); return }
                catch HelperFailure.unavailable { }
            }
            try Task.checkCancellation()
            try await perform(operation)
        }
        try await health()
    }

    public func unregister() async throws {
        guard transition == .idle, session == nil else { throw HelperFailure.busy }
        let state = registration
        if state == .absent { return }
        try requireInstalledApp()
        transition = .maintenance
        defer { transition = .idle }
        let target: UUID
        switch state {
        case .absent, .incomplete: throw HelperFailure.incomplete
        case .pending(let id), .eligible(let id), .unconfirmed(let id): target = id
        }
        // An unreachable service may only be removed if the privileged
        // preflight independently proves both job and process are absent.
        do {
            try HelperCode.verifyPublisher(at: URL(fileURLWithPath: HelperIdentity.executable),
                                           requirement: HelperIdentity.requirement(client: false))
        } catch RetiredServiceError.differentSigner {
            try await perform(.removeRetired(target))
            guard ServiceFiles.absent else { throw HelperFailure.service }
            return
        }
        let drained: Bool
        do {
            try await Exchange().run(.drain, installation: target)
            drained = true
        } catch HelperFailure.unavailable {
            drained = false
        }
        try await perform(.remove(target, drained: drained))
        guard ServiceFiles.absent else { throw HelperFailure.service }
    }

    public func start(_ plan: ProxyPlan, session id: UUID = UUID(), confirming: UUID? = nil) async throws {
        guard transition == .idle, session == nil else { throw HelperFailure.busy }
        try plan.validate()
        transition = .proxy
        defer { transition = .idle }
        var plan = plan
        plan.confirmation = confirming
        do {
            try await request(.start(id, JSONEncoder().encode(plan)))
            session = id
        } catch {
            if let failure = error as? HelperFailure, [.timeout, .unavailable].contains(failure) {
                try? await request(.stop(id))
            }
            throw error
        }
    }

    public func verify() async throws {
        guard let session else { throw HelperFailure.expired }
        do { try await request(.verify(session)) }
        catch HelperFailure.unavailable { try await request(.verify(session)) }
    }

    public func stop() async throws {
        guard transition == .idle else { throw HelperFailure.busy }
        guard let id = session else { return }
        transition = .proxy
        defer { transition = .idle; session = nil }
        try await request(.stop(id))
    }
}
