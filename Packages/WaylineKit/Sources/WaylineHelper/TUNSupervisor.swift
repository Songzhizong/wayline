import CWaylineTUN
import Foundation
import WaylineProxyService

/// Serialize managed Core ownership, TUN admission, DNS and proxy publication,
/// and maintenance. Only the Core creates a device or installs new routes.
final class TUNSupervisor: @unchecked Sendable {
    private let gate = NSLock()
    private let owner: ListenerOwner
    private let requirement: String
    private var managed: ManagedCore?
    private var active: (id: UUID, until: ContinuousClock.Instant)?
    private var pending: Bool
    private var drainedUntil: ContinuousClock.Instant?

    init(owner: ListenerOwner, core: String) {
        self.owner = owner
        requirement = core
        pending = !ManagedCore.recover(requirement: core) || wayline_tun_recover_daily(core) != 0
    }

    private func recover() -> Int {
        if pending && managed == nil {
            // Retain recovery of legacy external-FD records after an upgrade.
            pending = !ManagedCore.recover(requirement: requirement) || wayline_tun_recover_daily(requirement) != 0
        }
        return pending ? HelperFailure.tunRecovery.rawValue : 0
    }

    private func reap() {
        guard let child = managed, !child.process.isRunning else { return }
        managed = nil
        owner.register(nil)
        active = nil
        pending = !child.cleanup()
    }

    func launch(_ id: UUID, pid: pid_t, country: Data) throws -> ManagedCore.Handles {
        try gate.withLock {
            reap()
            guard managed == nil, drainedUntil.map({ .now >= $0 }) ?? true else { throw HelperFailure.busy }
            guard recover() == 0 else { throw HelperFailure.tunRecovery }
            let child = try ManagedCore(id: id, client: pid)
            do {
                let handles = try child.run(uid: owner.uid, country: country) { [weak self] in self?.tick() }
                managed = child
                owner.register(child.process)
                return handles
            } catch {
                pending = !child.cleanup()
                throw error
            }
        }
    }

    func stop(_ id: UUID, pid: pid_t, child: pid_t) -> Int {
        gate.withLock {
            reap()
            guard let current = managed else { return recover() }
            guard current.id == id, current.client == pid, current.process.processIdentifier == child else {
                return HelperFailure.expired.rawValue
            }
            return shutdown(grace: .seconds(2))
        }
    }

    private func shutdown(grace: DispatchTimeInterval) -> Int {
        managed?.stop(grace: grace)
        reap()
        return managed == nil && !pending ? 0 : HelperFailure.tunRecovery.rawValue
    }

    func tick() {
        gate.withLock {
            reap()
            guard let child = managed else { return }
            if child.abandoned {
                _ = shutdown(grace: .seconds(0))
            } else if let active, active.until <= .now {
                _ = revoke(child, id: active.id)
            }
        }
    }

    func whenIdle(proxyOwner: pid_t? = nil, drain: Bool = false, replacingCore: Bool = false, _ body: () -> Int) -> Int {
        gate.withLock {
            reap()
            if replacingCore, let drainedUntil, .now < drainedUntil { return HelperFailure.busy.rawValue }
            guard managed == nil || (!drain && !replacingCore),
                  active == nil || proxyOwner == managed?.client,
                  proxyOwner == nil || managed == nil || managed?.client == proxyOwner else {
                return HelperFailure.busy.rawValue
            }
            let result = recover()
            guard result == 0 else { return result }
            let code = body()
            if drain && code == 0 { drainedUntil = .now + .seconds(60) }
            return code
        }
    }

    func terminate() {
        gate.withLock {
            drainedUntil = .now + .seconds(60)
            _ = shutdown(grace: .seconds(0))
        }
    }

    private func matches(_ name: String, in child: ManagedCore, id: UUID) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: child.directory + "/" + name)) == id.uuidString
    }

    private func revoke(_ child: ManagedCore, id: UUID) -> Int {
        // Normally the controller has already closed the listener. If the
        // application stopped renewing, allow the Core to notice revocation
        // and keep the local proxy alive. Escalate only if it cannot detach.
        if matches("grant", in: child, id: id), unlink(child.directory + "/grant") == 0 {
            var info = stat()
            for _ in 0..<60 {
                if lstat(child.directory + "/mounted", &info) != 0 && errno == ENOENT {
                    active = nil
                    return 0
                }
                if !child.process.isRunning { break }
                usleep(50_000)
            }
        }
        return shutdown(grace: .seconds(0))
    }

    func request(_ id: UUID, pid: pid_t, operation: TUNOperation, available: () -> Bool) -> Int {
        gate.withLock {
            reap()
            if operation == .stop && active == nil { return recover() }
            guard let child = managed, child.client == pid else { return HelperFailure.expired.rawValue }
            if let current = active {
                guard current.id == id else { return HelperFailure.busy.rawValue }
                switch operation {
                case .start: return HelperFailure.busy.rawValue
                case .renew:
                    guard current.until > .now, matches("grant", in: child, id: id),
                          matches("mounted", in: child, id: id) else {
                        _ = revoke(child, id: id)
                        return HelperFailure.expired.rawValue
                    }
                    active = (id, .now + .seconds(12))
                    return 0
                case .stop: return revoke(child, id: id)
                }
            }
            guard operation == .start else { return HelperFailure.expired.rawValue }
            guard drainedUntil.map({ .now >= $0 }) ?? true, available() else { return HelperFailure.busy.rawValue }
            guard !owner.otherProxyRunning() else { return HelperFailure.tunConflict.rawValue }
            guard symlink(id.uuidString, child.directory + "/grant") == 0 else {
                return HelperFailure.tunRecovery.rawValue
            }
            // Allow the first DNS launch and listener setup to complete.
            active = (id, .now + .seconds(30))
            return 0
        }
    }
}
