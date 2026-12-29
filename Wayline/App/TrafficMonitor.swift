import Foundation
import Observation
import WaylineDomain
import WaylinePersistence
import WaylineRuntimeAPI

/// The connection list can be paused independently of the runtime sampler.
@MainActor @Observable
final class TrafficMonitor {
    let history: TrafficHistory
    let analysis = AnalysisNavigation()
    private let runtime: (any RuntimeService)?
    private(set) var usage: TrafficUsage?
    var enabled: Bool { usage?.preferences.enabled == true }
    private(set) var busy = false
    private(set) var failed = false
    private(set) var session: UUID?
    @ObservationIgnored private(set) var epoch: UUID?
    @ObservationIgnored private var catalog: RoutingServices?
    @ObservationIgnored private var pendingChange: (TrafficPreferences?, TrafficClear?, DateInterval?)?
    @ObservationIgnored private var interrupted = false
    @ObservationIgnored private var writer: Task<Void, Never>?
    @ObservationIgnored private var queued = 0
    @ObservationIgnored private var expiration: Task<Void, Never>?

    init(history: TrafficHistory, runtime: (any RuntimeService)?) {
        self.history = history
        self.runtime = runtime
        Task { await refresh() }
    }

    func refresh() async {
        guard !busy else { return }
        do {
            let status = try await history.load()
            update(status)
        } catch { failed = true }
    }

    private func update(_ status: TrafficUsage) {
        if enabled && !status.preferences.enabled || (status.earliest ?? .distantFuture) > (usage?.earliest ?? .distantFuture) {
            analysis.reset()
        }
        usage = status
        if status.earliest != nil || status.hasGaps { scheduleExpiration() }
    }

    private func scheduleExpiration() {
        guard expiration == nil else { return }
        expiration = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3600))
            self?.expiration = nil
            await self?.refresh()
        }
    }

    // Stop accepting watch deliveries before the last read. A concurrent poll,
    // lost core or failed writer leaves an explicit gap instead of a clean stop.
    private func drain(discard: Bool = false, stopEngine: () async -> Void = {}) async throws {
        let started = epoch
        epoch = nil
        let last = discard || started == nil || interrupted ? nil : try? await runtime?.sample()
        let date = Date()
        // Closing the listener must not wait for a query or a disk transaction.
        await stopEngine()
        await writer?.value
        if discard { return }
        if let started, !interrupted {
            if let last, last.status.session == session, let batch = last.traffic, let catalog {
                try await history.append(batch, epoch: started, catalog: catalog, now: date)
            } else {
                interrupted = true
            }
        }
        if interrupted {
            try await history.finish(incomplete: true)
            interrupted = false
        }
    }

    func change(_ preferences: TrafficPreferences? = nil, clear: TrafficClear? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if preferences != nil || clear != nil {
            let day = clear == .today ? Calendar.current.dateInterval(of: .day, for: .now) : nil
            pendingChange = (preferences, clear, day)
        }
        let (requested, scope, day) = pendingChange ?? (nil, nil, nil)
        do {
            try await drain(discard: scope == .all)
            if session != nil, let runtime, await runtime.status != nil {
                try await runtime.setTrafficRecording(false)
            }
            session = nil
            catalog = nil
            if let scope {
                try await history.clear(scope, confirmedDay: day)
                interrupted = false
                analysis.reset()
            }
            if let requested { try await history.configure(requested) }
            pendingChange = nil
            update(try await history.load())
            failed = false
        } catch {
            interrupted = session != nil || interrupted
            failed = true
        }
    }

    func needsPreparation(_ current: UUID?) -> Bool {
        current != nil && session != current && !busy && !failed && enabled
    }

    func prepare(_ current: UUID?, catalog: @autoclosure () -> RoutingServices) async {
        guard let current, let runtime, needsPreparation(current) else { return }
        busy = true
        defer { busy = false }
        do {
            await writer?.value
            if session != nil {
                epoch = nil
                try await history.finish(incomplete: true)
            }
            let next = try await history.begin()
            try await runtime.setTrafficRecording(true)
            guard await runtime.status?.session == current else { return }
            session = current
            self.catalog = catalog()
            epoch = next
        } catch is CancellationError {
            // The normal sampler retries after an in-flight configuration change.
        } catch { failed = true }
    }

    func receive(_ sample: RuntimeSample, started: UUID?, catalog: RoutingServices) {
        guard let epoch, started == epoch, sample.status.session == session, let batch = sample.traffic else { return }
        self.catalog = catalog
        // If storage falls behind, the next sequence jump records the gap.
        guard queued < 3 else { return }
        let previous = writer
        let date = Date()
        queued += 1
        writer = Task {
            await previous?.value
            defer { queued -= 1 }
            do {
                guard !interrupted else { return }
                try await history.append(batch, epoch: epoch, catalog: catalog, now: date)
                if (usage?.earliest == nil && !batch.deltas.isEmpty) || (batch.incomplete && usage?.hasGaps != true) {
                    update(try await history.usage())
                }
            } catch {
                interrupted = true
                failed = true
                self.epoch = nil
                if let runtime { try? await runtime.setTrafficRecording(false) }
            }
        }
    }

    func stop(stopEngine: () async -> Void = {}) async {
        do {
            try await drain(stopEngine: stopEngine)
            try await history.finish()
        } catch {
            interrupted = true
            failed = true
        }
        session = nil
        catalog = nil
        writer = nil
        await refresh()
    }
}
