import Foundation
import os

/// One instance per daemon. All transaction and owner access is serialized by gate.
public final class HelperLease: @unchecked Sendable {
    private let gate = NSLock()
    private let transaction: ProxyTransaction
    private let owns: (ProxyPlan) -> Bool
    private let now: () -> ContinuousClock.Instant
    private let log = Logger(subsystem: HelperIdentity.label, category: "lease")
    private var active: (id: UUID, pid: Int32, plan: ProxyPlan, until: ContinuousClock.Instant)?
    private var drainedUntil: ContinuousClock.Instant?
    private var previous: (UUID, HelperFailure)?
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
        case .changed, .targetsChanged: return .changed
        case .recovery, .journal: return .recovery
        default: return .service
        }
    }

    private func recover() throws {
        active = nil
        guard transaction.pending else { return }
        do {
            try transaction.recover()
            log.notice("Proxy settings restored")
        } catch {
            retryAfter = now() + .seconds(30)
            log.error("Recovery ended with code \(self.failure(error).rawValue, privacy: .public)")
            throw transaction.pending ? HelperFailure.recovery : failure(error)
        }
    }

    private func perform(_ body: () throws -> Void) -> Int {
        gate.withLock {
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

    public func start(_ id: UUID, plan: ProxyPlan, pid: Int32 = 0) -> Int {
        perform {
            guard active == nil, previous?.0 != id, drainedUntil.map({ now() >= $0 }) ?? true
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
            }
            active = (id, pid, plan, now() + .seconds(12))
            log.notice("Proxy transaction persisted, applied and verified")
        }
    }

    public func stop(_ id: UUID) -> Int {
        perform {
            guard active == nil || active?.id == id else { throw HelperFailure.busy }
            if active == nil, previous?.0 == id, previous?.1 == .changed { throw HelperFailure.changed }
            previous = (id, .expired)
            try recover()
        }
    }

    private func check(renew: Bool, network: Bool) throws {
        guard let lease = active else { throw HelperFailure.expired }
        var offline = false
        do {
            guard now() < lease.until else { throw HelperFailure.expired }
            guard owns(lease.plan) else { throw HelperFailure.identity }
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
            previous = (lease.id, failure(error))
            try recover()
            throw error
        }
        if renew && offline { throw HelperFailure.waitingForNetwork }
    }

    public func verify(_ id: UUID) -> Int {
        perform {
            guard active?.id == id else {
                if transaction.pending && active == nil { throw HelperFailure.recovery }
                throw previous?.0 == id ? previous!.1 : HelperFailure.expired
            }
            try check(renew: true, network: false)
        }
    }

    /// Independent of all client requests, including after a simultaneous crash.
    public func terminate() -> Int {
        perform {
            drainedUntil = now() + .seconds(60)
            try recover()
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
