import Foundation
import WaylineApplication
import WaylineCoreSPI
import WaylineDomain
import WaylineRuntimeAPI

public actor RuntimeSession<Bridge: CoreBridge>: RuntimeService {
    private let bridge: Bridge
    private var resettingTraffic = false
    private var traffic: TrafficRecording?
    private var active: Bridge.State? {
        didSet {
            if oldValue?.status.session != active?.status.session { traffic = nil }
        }
    }
    private var operation = UUID()
    private var pending: Task<RuntimeStatus, Error>?
    private var installing = false
    private var grantConsumed = false
    private var draining: Task<Void, Never>?
    private var connections = LiveConnections()
    private var sampling = false
    private var lastSample = Date.distantPast
    public var status: RuntimeStatus? { active?.status }
    public nonisolated var tunGrant: TUNGrant? { bridge.tunGrant }
    public nonisolated var core: any CoreDefinition.Type { Bridge.self }
    private var changing: Bool { pending != nil || draining != nil }

    public init(bridge: Bridge) { self.bridge = bridge }

    private func activate(_ state: Bridge.State) {
        active = state
        bridge.didActivate(state)
        if let exit = state.grantTermination {
            let revision = state.status.revision
            Task { [weak self] in
                await exit.value
                await self?.grantEnded(revision)
            }
        }
    }

    private func grantEnded(_ revision: UUID) async {
        guard active?.status.revision == revision else { return }
        await stop()
    }

    public func apply(_ input: RuntimeConfiguration, profile: String = "", labels: [String:String] = [:],
                      restart: Bool = false, isCurrent: @escaping @Sendable () async -> Bool = { true }) async throws -> RuntimeStatus {
        try Task.checkCancellation()
        guard draining == nil else { throw CancellationError() }
        let scope = bridge.tunGrant.map(CompilationTarget.tun) ?? .localOnly
        guard input.target == scope, !grantConsumed else { throw RuntimeFailure.scope }
        grantConsumed = bridge.tunGrant != nil
        let token = UUID()
        operation = token
        let previous = pending
        previous?.cancel()
        let task = Task {
            _ = await previous?.result
            try Task.checkCancellation()
            if let old = active, !old.sameAuthentication(input) {
                // Revoke the old listener even if compilation or validation fails.
                active = nil
                connections = LiveConnections()
                await bridge.stop()
                try Task.checkCancellation()
            }
            guard !input.settings.proxy.allowLan else { throw RuntimeFailure.scope }
            RuntimeTrace.current?.record("prepareConfiguration")
            let result = try await bridge.prepare(input, profile: profile, labels: labels,
                                                  reusing: restart ? nil : active)
            try Task.checkCancellation()
            guard await isCurrent() else { throw CancellationError() }
            try Task.checkCancellation()
            switch result {
            case .verified(let state):
                RuntimeTrace.current?.record("existingRuntimeVerified")
                guard bridge.tunGrant == nil else {
                    await bridge.stop()
                    throw RuntimeFailure.mismatch
                }
                activate(state)
                return state.status
            case .ready(let candidate):
                RuntimeTrace.current?.record("installConfiguration")
                return try await install(candidate, restart: restart, token: token, isCurrent: isCurrent)
            }
        }
        pending = task
        defer { if operation == token { pending = nil } }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch { throw RuntimeFailure.sanitized(error) }
    }

    private func install(_ next: Bridge.Candidate, restart: Bool, token: UUID,
                         isCurrent: @Sendable () async -> Bool) async throws -> RuntimeStatus {
        installing = true
        defer { installing = false }
        let old = active
        do {
            let verified = try await bridge.install(next, replacing: old, restart: restart)
            try Task.checkCancellation()
            guard operation == token else { throw CancellationError() }
            if let grant = bridge.tunGrant {
                #if DEBUG
                guard grant.scope != .checkDefault else { throw RuntimeFailure.mismatch }
                #endif
                guard verified.status.session == grant.id,
                      verified.grantTermination != nil, await isCurrent(), !Task.isCancelled,
                      operation == token else { throw RuntimeFailure.mismatch }
            }
            if verified.status.session != old?.status.session { connections = LiveConnections() }
            activate(verified)
            return verified.status
        } catch let rejection as CoreRejection {
            throw rejection.reason
        } catch {
            // A write with unknown outcome invalidates the child. Authentication
            // changes already discarded the old state before preparation.
            active = nil
            connections = LiveConnections()
            await bridge.stop()
            if old == nil, let diagnostic = error as? CompilationDiagnostic { throw diagnostic }
            if old == nil, let conflict = error as? ListenerConflict { throw conflict }
            if old == nil, let failure = error as? RuntimeFailure, failure.isStartupFailure { throw failure }
            // A superseding apply or revocation can arrive while the write or
            // shutdown is in flight. Never restart a listener on a stale grant.
            guard let old, await isCurrent(), !Task.isCancelled, operation == token, draining == nil else {
                throw RuntimeFailure.failed
            }
            do {
                RuntimeTrace.current?.record("restorePreviousConfiguration")
                let restored = try await bridge.restore(old, after: next, isCurrent: isCurrent)
                guard await isCurrent(), !Task.isCancelled, operation == token, draining == nil else {
                    throw CancellationError()
                }
                activate(restored)
                RuntimeTrace.current?.record("previousConfigurationRestored")
            } catch let recovery {
                RuntimeTrace.current?.record("restoreFailed")
                await bridge.stop()
                let candidate = error as? CompilationDiagnostic
                let previous = recovery as? CompilationDiagnostic
                if let diagnostic = candidate ?? previous {
                    // Navigation belongs to the first reported failure only.
                    var reasons: [String] = []
                    if let candidate {
                        reasons.append(String(localized: "新配置 · \(candidate.message)", table: "Runtime"))
                    }
                    if let previous {
                        reasons.append(String(localized: "恢复上一份配置 · \(previous.message)", table: "Runtime"))
                    }
                    reasons.append(String(localized: "未能恢复上一份配置，本地代理已停止。", table: "Runtime"))
                    throw CompilationDiagnostic(diagnostic.code, reasons.joined(separator: " "),
                                                resource: diagnostic.resource, index: diagnostic.index, location: diagnostic.location)
                }
                throw RuntimeFailure.failed
            }
            // LocalProxy reports the verified session separately. Preserve
            // the candidate's source location and confirmed loading failure.
            if let diagnostic = error as? CompilationDiagnostic { throw diagnostic }
            throw RuntimeFailure.restored
        }
    }

    public func stop() async {
        if let draining { await draining.value; return }
        operation = UUID()
        let previous = pending
        previous?.cancel()
        pending = nil
        // Preparation only reads the live state. Revoke its listener immediately
        // even if a compiler takes time to notice cancellation. An install may
        // itself be replacing the child, so settle that write before final teardown.
        let stopBeforeDrain = active != nil && !installing
        active = nil
        connections = LiveConnections()
        let stop = Task {
            if stopBeforeDrain { await bridge.stop() }
            _ = await previous?.result
            if !stopBeforeDrain { await bridge.stop() }
        }
        draining = stop
        await stop.value
        draining = nil
    }

    public func latencyMilliseconds(for node: ProxyNode) async throws -> Int? {
        try await measure { try await bridge.latencyMilliseconds(for: node, in: $0) }
    }

    // Borrow the installed session, never its lifetime. Check each queued request
    // before and after execution, even when preparing a large batch spans an edit.
    public func measurement(extra: RuntimeConfiguration?, aliases: [String: String], test: KernelSettings.SpeedTest,
                            revision: UUID) async throws -> NodeMeasurement {
        let probe = try await measure(revision: revision) {
            try await bridge.measurement(extra: extra, aliases: aliases, test: test, in: $0)
        }
        return NodeMeasurement(latency: { node in
            try await self.measure(revision: revision) { _ in try await probe.latency(node) }
        }, connection: { endpoint in
            try await self.measure(revision: revision) { _ in try await probe.connection(endpoint) }
        }, custom: { node, address in
            guard let custom = probe.custom else { throw RuntimeFailure.unavailable }
            return try await self.measure(revision: revision) { _ in try await custom(node, address) }
        }, chain: { node, address, kind in
            guard let chain = probe.chain else { throw RuntimeFailure.unavailable }
            return try await self.measure(revision: revision) { _ in try await chain(node, address, kind) }
        })
    }

    private func measure<T: Sendable>(revision: UUID? = nil, allowReverification: Bool = false,
                                      _ run: (Bridge.State) async throws -> T) async throws -> T {
        guard let live = active, !changing, revision == nil || live.status.revision == revision else { throw RuntimeFailure.unavailable }
        let stamp = operation
        try Task.checkCancellation()
        let result: Result<T, Error>
        do { result = .success(try await run(live)) }
        catch { result = .failure(RuntimeFailure.sanitized(error)) }
        // A late rejection or timeout is no more current than a late success.
        try Task.checkCancellation()
        // A comparison may finish while an unrelated source is checked.
        // A new install, shutdown or revision still invalidates its result.
        let stable = allowReverification ? !installing && draining == nil : !changing && operation == stamp
        guard stable, active?.status.session == live.status.session, active?.status.revision == live.status.revision else {
            throw CancellationError()
        }
        return try result.get()
    }

    public func exitLookup(_ query: ExitQuery, revision: UUID) async throws -> ExitReply {
        guard let live = active, !changing, live.status.revision == revision else { throw RuntimeFailure.unavailable }
        let stamp = operation
        try Task.checkCancellation()
        let reply = try await bridge.exitLookup(query, in: live)
        try Task.checkCancellation()
        guard stamp == operation, !changing else { throw CancellationError() }
        return reply
    }

    public func ruleHits(revision: UUID) async throws -> [UUID: UInt64] {
        try await measure(revision: revision) { try await bridge.ruleHits(in: $0) }
    }

    public func providerGroup(_ group: ProxyGroup, revision: UUID) async throws -> ProxyGroup? {
        try await measure(revision: revision) { try await bridge.providerGroup(group, in: $0) }
    }

    public func ruleStatistics(revision: UUID) async throws -> [UUID: RuleHits] {
        try await measure(revision: revision) { try await bridge.ruleStatistics(in: $0) }
    }

    public func prepareComparison(_ target: ServiceTarget, input: RuntimeConfiguration?, revision: UUID) async throws -> ServiceProbe {
        guard target.valid, target.outlet.isEmpty else { throw RuntimeFailure.invalid }
        let probe = try await measure(revision: revision) { try await bridge.prepareComparison(target, input: input, in: $0) }
        return { path in
            try await self.measure(revision: revision, allowReverification: true) { _ in try await probe(path) }
        }
    }

    public func checkService(_ target: ServiceTarget, revision: UUID) async throws -> ServiceResult {
        guard target.valid, let live = active, !changing, revision == live.status.revision else {
            throw RuntimeFailure.unavailable
        }
        let stamp = operation
        do {
            try Task.checkCancellation()
            let result = try await bridge.checkService(target, in: live)
            try Task.checkCancellation()
            guard !changing, stamp == operation else { throw CancellationError() }
            return result
        } catch { throw RuntimeFailure.sanitized(error) }
    }

    public func close(_ ids: Set<UUID>) async throws {
        guard let live = active, !changing else { throw RuntimeFailure.unavailable }
        for id in ids where connections.positions[id] != nil {
            guard active?.status.session == live.status.session else { throw CancellationError() }
            // Native Leave can precede the last in-flight write on forced close.
            traffic?.forced.insert(id)
            do { try await bridge.close(id, in: live) }
            catch { throw RuntimeFailure.sanitized(error) }
        }
    }

    public func setTrafficRecording(_ enabled: Bool) async throws {
        guard !changing, !resettingTraffic else { throw CancellationError() }
        guard let live = active else { throw RuntimeFailure.unavailable }
        resettingTraffic = true
        defer { resettingTraffic = false }
        let token = enabled ? UUID() : nil
        traffic = nil
        do { try await bridge.resetTraffic(token, in: live) }
        catch { throw RuntimeFailure.sanitized(error) }
        guard active?.status.session == live.status.session else { throw CancellationError() }
        if let token { traffic = TrafficRecording(token: token, since: Date()) }
    }

    public func sample(eventsAfter id: UInt64, session: UUID?) async throws -> RuntimeSample {
        guard !changing, !sampling else { throw CancellationError() }
        guard let live = active else { throw RuntimeFailure.unavailable }
        sampling = true
        defer { sampling = false }
        let token = operation
        do {
            return try await readSample(live, eventsAfter: session == live.status.session ? id : 0)
        } catch {
            guard token == operation, !changing else { throw CancellationError() }
            throw RuntimeFailure.sanitized(error)
        }
    }

    private func readSample(_ live: Bridge.State, eventsAfter id: UInt64) async throws -> RuntimeSample {
        let recording = traffic?.token
        let started = Date()
        let snapshot = try await bridge.snapshot(live, eventsAfter: id)
        var closed: ClosedTraffic?
        if let traffic, recording == traffic.token, active?.status.session == live.status.session {
            closed = try? await bridge.closedTraffic(traffic.token, after: traffic.cursor, in: live)
        }
        let date = Date()
        guard active?.status.revision == live.status.revision, !changing else { throw CancellationError() }
        let elapsed = max(0.001, date.timeIntervalSince(lastSample))
        connections.update(snapshot.rows, elapsed: elapsed)
        lastSample = date
        var batch: TrafficBatch?
        if let recording, recording == traffic?.token {
            batch = traffic?.consume(active: connections.rows, positions: connections.positions,
                                     closed: closed, started: started)
        }
        var status = live.status
        if !snapshot.removedChoices.isEmpty {
            let updated = try live.retiringChoices(snapshot.removedChoices)
            active = updated
            status = updated.status
        }
        return RuntimeSample(status: status, rows: connections.rows,
                             events: snapshot.events, upload: snapshot.upload, download: snapshot.download,
                             traffic: batch)
    }
}

/// The controller can enumerate stable flows in a different order on every poll.
/// Share the ordered array with consumers until the next counter update.
private struct LiveConnections {
    private(set) var rows = [Connection]()
    private(set) var positions = [UUID: Int]()

    mutating func update(_ observations: [CoreObservation], elapsed: TimeInterval) {
        guard !observations.isEmpty else {
            self = LiveConnections()
            return
        }
        var seen = Set<UUID>(minimumCapacity: observations.count)
        let previousCount = rows.count
        // As with a dictionary assignment, the last observation of an ID wins.
        for item in observations.reversed() where seen.insert(item.id).inserted {
            if let index = positions[item.id] {
                rows[index].up = Int(Double(max(0, item.uploaded - rows[index].uploaded)) / elapsed)
                rows[index].down = Int(Double(max(0, item.downloaded - rows[index].downloaded)) / elapsed)
                rows[index].uploaded = item.uploaded
                rows[index].downloaded = item.downloaded
            } else {
                var row = item.resolve()
                row.uploaded = item.uploaded
                row.downloaded = item.downloaded
                rows.append(row)
            }
        }
        let added = rows.count != previousCount
        guard added || seen.count != previousCount else { return }
        if rows.count != seen.count { rows.removeAll { !seen.contains($0.id) } }
        if added { rows.sort { $0.started > $1.started } }
        positions = Dictionary(minimumCapacity: rows.count)
        for index in rows.indices { positions[rows[index].id] = index }
    }
}
