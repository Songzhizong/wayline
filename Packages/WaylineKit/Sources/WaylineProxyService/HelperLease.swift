import Foundation
import os

public enum ProxyRecoveryOutcome: Sendable, Equatable {
    case retry, external, ended, bypassChanged, ownershipLost, verificationFailed

    // Interpret only the cause of a retired lease after cleanup.
    // Busy on a new start or an in-flight stop is not that signal.
    public init(retired failure: HelperFailure) throws {
        switch failure {
        case .busy, .recovery: self = .retry
        case .conflict, .changed: self = .external
        case .expired: self = .ended
        case .bypassChanged: self = .bypassChanged
        case .ownershipLost: self = .ownershipLost
        case .verificationFailed: self = .verificationFailed
        default: throw failure
        }
    }

    // Busy/identity on a stop reject the request. They are not the
    // retirement cause and must leave the original ID pending.
    public init(stopFailure failure: HelperFailure) throws {
        switch failure {
        case .expired, .changed, .bypassChanged, .ownershipLost, .verificationFailed: try self.init(retired: failure)
        default: throw failure
        }
    }

    // Retry after a successful stop only if the application still wants capture.
    fileprivate var stopCode: Int {
        switch self {
        case .retry: 0
        case .external: HelperFailure.changed.rawValue
        case .ended: HelperFailure.expired.rawValue
        case .bypassChanged: HelperFailure.bypassChanged.rawValue
        case .ownershipLost: HelperFailure.ownershipLost.rawValue
        case .verificationFailed: HelperFailure.verificationFailed.rawValue
        }
    }
}

/// One instance per daemon. All transaction and owner access is serialized by gate.
public final class HelperLease: @unchecked Sendable {
    private let gate = NSLock()
    private let transaction: ProxyTransaction
    private let owns: (ProxyPlan) -> Bool
    private let now: () -> ContinuousClock.Instant
    private let log = Logger(subsystem: HelperIdentity.label, category: "lease")
    private var active: (id: UUID, pid: Int32, plan: ProxyPlan, until: ContinuousClock.Instant)?
    private var drainedUntil: ContinuousClock.Instant?
    // A nil cause means the client released a live lease for a listener
    // change or shutdown. Only the client knows whether it wants to resume.
    private var previous: (id: UUID, cause: HelperFailure?)?
    private var offer: (id: UUID, pid: Int32, plan: ProxyPlan, conflict: LocalProxyConflict)?
    private var retryAfter: ContinuousClock.Instant?

    public init(transaction: ProxyTransaction,
                now: @escaping () -> ContinuousClock.Instant = { .now },
                owns: @escaping (ProxyPlan) -> Bool) {
        self.transaction = transaction
        self.now = now
        self.owns = owns
    }

    private func failure(_ error: Error) -> HelperFailure {
        if let failure = error as? HelperFailure { return failure }
        if error is LocalProxyConflict { return .conflict }
        switch error as? ProxyTransactionError {
        case .conflict: return .conflict
        case .busy: return .busy
        case .changed: return .changed
        case .bypassChanged: return .bypassChanged
        // A network switch with reapply disabled ends the lease. Only a proxy
        // edit may enter the client's external proxy recovery policy.
        case .targetsChanged: return .expired
        case .recovery, .journal: return .recovery
        default: return .service
        }
    }

    private func recover(force: Bool = false) throws {
        if !force, active == nil, transaction.pending, let retryAfter, now() < retryAfter {
            throw HelperFailure.recovery
        }
        active = nil
        guard transaction.pending else { return }
        do {
            try transaction.recover()
            retryAfter = nil
            log.notice("Proxy settings restored")
        } catch {
            let result = failure(error)
            if !transaction.pending, result == .changed || result == .bypassChanged, let previous,
               previous.cause != .expired, previous.cause != .identity {
                self.previous = (previous.id, result)
            }
            retryAfter = transaction.pending ? now() + .seconds(30) : nil
            let reason = (error as? ProxyTransactionError).map { String(describing: $0) } ?? "backend"
            log.error("Recovery ended with code \(self.failure(error).rawValue, privacy: .public) reason=\(reason, privacy: .public)")
            throw transaction.pending ? HelperFailure.recovery : failure(error)
        }
    }

    private func perform(_ body: () throws -> Void) -> Int {
        gate.withLock { result(body) }
    }

    private func result(_ body: () throws -> Void) -> Int {
        do {
            try body()
            return 0
        } catch {
            if case HelperFailure.waitingForNetwork = error { return HelperFailure.waitingForNetwork.rawValue }
            let code = failure(error).rawValue
            log.error("Lease request failed with code \(code, privacy: .public)")
            return code
        }
    }

    public func health(drain: Bool) -> Int {
        perform {
            // Health is a preflight for a new owner. An outstanding lease
            // must never be reported as a clean, recovered system.
            guard active == nil else { throw HelperFailure.busy }
            try recover()
            if drain { drainedUntil = now() + .seconds(60) }
        }
    }

    /// A live proxy is compatible only with the same authenticated application.
    public func permitsTUN(pid: Int32) -> Bool {
        perform {
            if let active {
                guard active.pid == pid else { throw HelperFailure.busy }
                try check(renew: false, network: false)
            } else {
                try recover()
            }
        } == 0
    }

    // Independent XPC connections can deliver a compensating stop before
    // start passes the supervisor gate. Fence that ID for the handshake lifetime.
    private var cancelled: [UUID: ContinuousClock.Instant] = [:]

    public func start(_ id: UUID, plan: ProxyPlan, pid: Int32 = 0, validUntil: ContinuousClock.Instant? = nil) -> Int {
        perform {
            cancelled = cancelled.filter { $0.value > now() }
            guard validUntil.map({ now() < $0 }) ?? true, cancelled[id] == nil,
                  active == nil, previous?.id != id, drainedUntil.map({ now() >= $0 }) ?? true
            else { throw HelperFailure.busy }
            let previousOffer = offer
            offer = nil
            var plan = plan
            let confirmation = plan.confirmation
            plan.confirmation = nil
            try recover()
            guard (try? plan.validate()) != nil else { throw HelperFailure.invalid }
            guard owns(plan) else { throw HelperFailure.identity }
            log.notice("Signed listeners verified, starting proxy transaction")
            var approved: LocalProxyConflict?
            if let confirmation {
                guard let previousOffer, previousOffer.id == confirmation, previousOffer.pid == pid,
                      previousOffer.plan == plan else { throw HelperFailure.changed }
                approved = previousOffer.conflict
            }
            do {
                try transaction.start(plan, session: id, approved: approved)
            } catch let conflict as LocalProxyConflict {
                offer = (id, pid, plan, conflict)
                throw conflict.reason
            } catch {
                // Distinguish a rejected apply with pending rollback from
                // an unknown or expired session after a lost XPC response.
                if transaction.pending { previous = (id, .recovery) }
                throw error
            }
            active = (id, pid, plan, now() + .seconds(12))
            log.notice("Proxy transaction persisted, applied and verified")
        }
    }

    private func invalidation(_ plan: ProxyPlan, until: ContinuousClock.Instant) -> HelperFailure? {
        if now() >= until { return .expired }
        return owns(plan) ? nil : .identity
    }

    public func stop(_ id: UUID) -> Int {
        gate.withLock {
            if let lease = active {
                guard lease.id == id else { return HelperFailure.busy.rawValue }
                previous = (id, invalidation(lease.plan, until: lease.until))
                do { try recover() }
                catch let error as HelperFailure where error == .changed || error == .bypassChanged {
                    // recover recorded the change unless the lease had already ended.
                } catch { return failure(error).rawValue }
            } else if previous?.id != id {
                cancelled = cancelled.filter { $0.value > now() }
                cancelled[id] = now() + .seconds(5)
            }
            // Use the same result for immediate cleanup and every later poll.
            guard !transaction.pending else { return HelperFailure.recovery.rawValue }
            guard let previous, previous.id == id else { return HelperFailure.expired.rawValue }
            guard let cause = previous.cause else { return 0 }
            if cause == .identity { return HelperFailure.ownershipLost.rawValue }
            let outcome = (try? ProxyRecoveryOutcome(retired: cause)) ?? .verificationFailed
            return outcome.stopCode
        }
    }

    private func check(renew: Bool, network: Bool) throws {
        guard let lease = active else { throw HelperFailure.expired }
        var offline = false
        do {
            if let cause = invalidation(lease.plan, until: lease.until) { throw cause }
            if renew || network {
                do {
                    try transaction.verify(session: lease.id)
                } catch ProxyTransactionError.offline {
                    // The saved settings still match. Keep checking ownership and
                    // the journal while there is no primary to publish them on.
                    offline = true
                } catch ProxyTransactionError.targetsChanged where lease.plan.reapply {
                    try transaction.recover()
                    guard owns(lease.plan) else { throw HelperFailure.identity }
                    try transaction.start(lease.plan, session: lease.id)
                }
            }
            if renew { active?.until = now() + .seconds(12) }
        } catch {
            let cause = failure(error)
            previous = (lease.id, cause)
            do { try recover() }
            catch let result as HelperFailure where result == .changed || result == .bypassChanged {
                if cause == .expired || cause == .identity { throw cause }
                throw result
            }
            throw error
        }
        if renew && offline { throw HelperFailure.waitingForNetwork }
    }

    public func verify(_ id: UUID) -> Int {
        gate.withLock {
            // A poll of a retired lease reports existing state, not another failed recovery.
            guard active?.id == id else {
                if transaction.pending && active == nil { return HelperFailure.recovery.rawValue }
                guard let previous, previous.id == id else { return HelperFailure.expired.rawValue }
                // A failed handoff may itself have needed a rollback. Once the
                // journal is gone, retry the handoff rather than report pending forever.
                let cause = previous.cause ?? .expired
                return (cause == .recovery ? HelperFailure.busy : cause).rawValue
            }
            return result { try check(renew: true, network: false) }
        }
    }

    /// Independent of all client requests, including after a simultaneous crash.
    public func terminate() -> Int {
        perform {
            drainedUntil = now() + .seconds(60)
            try recover(force: true)
        }
    }

    public func tick(network: Bool = false) {
        _ = perform {
            if active != nil {
                try check(renew: false, network: network)
            } else if transaction.pending, retryAfter.map({ now() >= $0 }) ?? true {
                try recover()
            }
        }
    }
}
