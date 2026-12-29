import Foundation
import Observation
import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI

@MainActor @Observable
final class ServiceChecks {
    private(set) var results = [UUID: ServiceResult]()
    private(set) var pending = Set<UUID>()
    private(set) var stale = Set<UUID>()
    @ObservationIgnored private var batch: Task<Void, Never>?
    private var lastRun = Date.now
    private var revision: UUID?
    private var routeChanged = false

    func cancelBatch() {
        batch?.cancel()
        batch = nil
        pending.removeAll()
    }

    func invalidate() {
        cancelBatch()
        stale.formUnion(results.keys)
        revision = nil
        routeChanged = false
        lastRun = .now
    }

    func applied(_ next: UUID) {
        if revision != next {
            let previous = revision
            invalidate()
            revision = next
            routeChanged = previous != nil
        }
    }

    func refresh(_ model: OverviewModel) {
        guard model.running, model.local?.applying == false, model.local?.message == nil,
              !model.power.stopping, pending.isEmpty else { return }
        let settings = model.settings.settings
        let interval = settings.serviceInterval ?? 0
        let due = [60, 300, 900].contains(interval) && Date.now.timeIntervalSince(lastRun) >= Double(interval)
        let changed = routeChanged && settings.checkOnRouteChange == true
        routeChanged = false
        if changed || due { run(model, targets: model.targets) }
    }

    func remove(_ id: UUID) {
        if pending.contains(id) { cancelBatch() }
        results[id] = nil
        stale.remove(id)
    }

    // Keep the previous failures available for a targeted retest after a route change.
    func lastFailures(in targets: [ServiceTarget]) -> [ServiceTarget] {
        targets.filter { results[$0.id]?.isServiceIssue == true }
    }

    func run(_ model: OverviewModel, targets: [ServiceTarget]) {
        guard model.canCheck, pending.isEmpty, !targets.isEmpty else { return }
        let limit = model.settings.settings.kernel.speedTest.concurrencyLimit
        let engine = model.local?.engine
        let version = model.local?.status?.revision
        pending = Set(targets.map(\.id))
        lastRun = .now
        batch = Task { [weak self, weak model] in
            await withTaskGroup(of: (ServiceTarget, ServiceResult).self) { group in
                var queue = targets.makeIterator()
                func enqueue(_ item: ServiceTarget) {
                    group.addTask {
                        if let engine, let version {
                            let result = try? await engine.checkService(item, revision: version)
                            return (item, result ?? ServiceResult(.failed))
                        }
                        try? await Task.sleep(for: .milliseconds(300))
                        return (item, ServiceResult(ServiceResult.classify(code: 200, expected: item.expected), milliseconds: 128, code: 200, outlet: .init(.proxy, String(localized: "模拟")),
                            samples: [.init(steps: [.init(.prepare, 5), .init(.tcp, 20), .init(.tunnel, 15),
                                                    .init(.tlsReply, 41), .init(.tls, 17), .init(.send, 1), .init(.headers, 29)])]))
                    }
                }
                for _ in 0..<limit { if let item = queue.next() { enqueue(item) } }
                for await (item, result) in group {
                    guard !Task.isCancelled, let self, let model else { group.cancelAll(); return }
                    guard model.canCheck, model.local?.status?.revision == version else {
                        self.cancelBatch()
                        group.cancelAll()
                        return
                    }
                    self.pending.remove(item.id)
                    if model.targets.contains(item) {
                        self.results[item.id] = result
                        self.stale.remove(item.id)
                    }
                    if let next = queue.next() { enqueue(next) }
                }
            }
        }
    }
}

extension OverviewModel {
    var targets: [ServiceTarget] { settings.settings.services ?? ServiceTarget.defaults }
    var canCheck: Bool {
        running && !power.stopping && (local == nil || (local?.status != nil && local?.applying == false && local?.message == nil))
    }

    @discardableResult
    func saveTargets(_ items: [ServiceTarget]) -> Bool {
        let before = targets
        if items == before { return true }
        guard settings.update({ $0.services = items }) else { return false }
        for old in before where !items.contains(old) { checks.remove(old.id) }
        return true
    }
}
