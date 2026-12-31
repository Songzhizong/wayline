import Foundation
import Observation
import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI

@MainActor @Observable
final class NodesViewModel {
    private let service: NodeService
    var nodes: [ProxyNode] { service.nodes }
    private(set) var favorites: Set<String> = []
    private(set) var delays: [String: Int] = [:]
    private(set) var customMeasurements = Set<String>()
    private var testedAt = [String: Date]()
    private let cacheLifetime: TimeInterval
    @ObservationIgnored private var expiration: Task<Void, Never>?
    // Keep click targets still during a batch, then sort once with the new results.
    private var batchOrder: [String: Int]?
    var sortingDelays: [String: Int] { batchOrder ?? delays }
    private(set) var ready = false
    @ObservationIgnored var logEvent: ((ApplicationEvent) -> Void)?
    var errorMessage: String?

    init(service: NodeService, initialDelays: [String: Int] = [:], cacheLifetime: TimeInterval = 30 * 60) {
        self.service = service
        self.cacheLifetime = cacheLifetime
        delays = initialDelays
        tested = Set(initialDelays.keys)
        let now = Date()
        testedAt = initialDelays.mapValues { _ in now }
        scheduleExpiration()
    }

    @ObservationIgnored weak var personal: PersonalModel?
    @ObservationIgnored var globalTestAddress: () -> String = { KernelSettings.SpeedTest.defaultURL }
    private(set) var chainResults = [String: (address: String, result: ChainMeasurement)]()
    struct HopDiagnostic {
        let address: String
        let result: ChainMeasurement?
        let date = Date()
    }
    private(set) var diagnostics = [String: HopDiagnostic]()
    private(set) var diagnosing: String?
    @ObservationIgnored private var diagnostic: Task<Void, Never>?
    private(set) var connections = [String:ServerProbe.State]()
    private(set) var skipped = Set<String>()
    private(set) var tested: Set<String> = []
    private(set) var measuring = false
    private(set) var failed: Set<String> = []
    private(set) var pending: Set<String> = []
    private(set) var active: Set<String> = []
    private(set) var total = 0
    private(set) var batchIDs = Set<String>()
    @ObservationIgnored var completedBatch: (([String: SubscriptionSnapshot.Outcome], Date) async -> Void)?
    @ObservationIgnored var prepareChains: (([ProxyNode], KernelSettings.SpeedTest?, [PersonalLibrary.Chain]) async throws -> NodeMeasurement)?
    @ObservationIgnored var prepare: (([ProxyNode], KernelSettings.SpeedTest?) async throws -> NodeMeasurement)?
    @ObservationIgnored private var batch: Task<Int, Error>?

    // A group draft owns its samples and never publishes them as regular node health.
    func groupMeasurements() -> NodesViewModel {
        let result = NodesViewModel(service: service)
        result.prepare = prepare
        result.personal = personal
        result.useGroupTarget = true
        return result
    }

    private var useGroupTarget = false

    func cancelMeasurement() {
        cancelBatch()
        cancelDiagnostic()
    }

    func cancelBatch() { batch?.cancel() }
    func cancelDiagnostic() { diagnostic?.cancel() }

    // A diagnostic has its own lifetime. Never publish it as a delay or change retry eligibility.
    func diagnose(_ node: ProxyNode, address: String) async {
        guard diagnosing == nil else { return }
        diagnosing = node.id
        defer { diagnosing = nil; diagnostic = nil }
        let task = Task {
            let probe: NodeMeasurement?
            do { probe = try await prepare?([node], nil) }
            catch is CancellationError { return }
            catch { probe = nil }
            let result: ChainMeasurement?
            do {
                try Task.checkCancellation()
                result = try await probe?.chain?(node, address, .hops)
            } catch is CancellationError {
                await probe?.close()
                return
            } catch RuntimeFailure.invalid, RuntimeFailure.unavailable {
                result = nil
            } catch {
                result = ChainMeasurement(relayMS: nil, exitMS: nil, responseMS: nil)
            }
            await probe?.close()
            guard !Task.isCancelled else { return }
            diagnostics[node.id] = HopDiagnostic(address: address, result: result)
            scheduleExpiration()
        }
        diagnostic = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func needsRetry(_ id: String) -> Bool {
        if connections[id] == .notRun { return false }
        if skipped.contains(id) { return connections[id]?.positive == false && connections[id] != .unsupported }
        return tested.contains(id) && delays[id] == nil
    }

    func latencyLevel(_ id: String, speed: KernelSettings.SpeedTest) -> KernelSettings.SpeedTest.LatencyLevel? {
        guard !pending.contains(id), connections[id] != .notRun else { return nil }
        if let ms = delays[id] { return speed.latencyLevel(milliseconds: ms) }
        if skipped.contains(id), !needsRetry(id) { return nil }
        return tested.contains(id) ? .unavailable : nil
    }

    func delayText(_ id: String, untested: String = String(localized: "未测速")) -> String {
        if active.contains(id) { return String(localized: "测速中", table: "Nodes") }
        if pending.contains(id) { return String(localized: "等待中") }
        if skipped.contains(id) { return connections[id]?.localizedTitle ?? String(localized: "未执行") }
        if connections[id] == .notRun { return String(localized: "未执行") }
        if failed.contains(id) { return String(localized: "失败") }
        if let ms = delays[id] { return "\(ms) ms" }
        return tested.contains(id) ? String(localized: "超时") : untested
    }

    enum MeasurementStatus { case normal, slow, timeout, failure }

    func measurementStatus(_ id: String, speed: KernelSettings.SpeedTest) -> MeasurementStatus? {
        guard tested.contains(id), !pending.contains(id) else { return nil }
        switch latencyLevel(id, speed: speed) {
        case .fast: return .normal
        case .medium, .slow: return .slow
        case .unavailable:
            let timeout = skipped.contains(id) ? connections[id] == .timedOut : !failed.contains(id)
            return timeout ? .timeout : .failure
        case nil:
            return skipped.contains(id) && connections[id]?.positive == true ? .normal : nil
        }
    }

    struct MeasurementSummary {
        var normal = 0
        var slow = 0
        var timeouts = 0
        var failures = 0
        var retry: [ProxyNode] = []
        var latest: Date?
        var count: Int { normal + slow + timeouts + failures }
    }

    func summary(for targets: some Sequence<ProxyNode>, speed: KernelSettings.SpeedTest,
                 retryScope: MeasurementStatus? = nil) -> MeasurementSummary {
        var result = MeasurementSummary()
        guard !tested.isEmpty else { return result }
        for node in targets {
            let id = node.id
            guard let status = measurementStatus(id, speed: speed) else { continue }
            switch status {
            case .normal: result.normal += 1
            case .slow: result.slow += 1
            case .timeout: result.timeouts += 1
            case .failure: result.failures += 1
            }
            if (status == .timeout || status == .failure) && (retryScope == nil || status == retryScope) {
                result.retry.append(node)
            }
            if let date = testedAt[id], date > (result.latest ?? .distantPast) { result.latest = date }
        }
        return result
    }

    private func scheduleExpiration() {
        guard expiration == nil else { return }
        let oldest = [testedAt.values.min(), diagnostics.values.map(\.date).min()].compactMap { $0 }.min()
        guard let oldest else { return }
        let delay = max(0, oldest.addingTimeInterval(cacheLifetime).timeIntervalSinceNow)
        expiration = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            expiration = nil
            let cutoff = Date().addingTimeInterval(-cacheLifetime)
            diagnostics = diagnostics.filter { $0.value.date > cutoff }
            for (id, date) in testedAt where date <= cutoff {
                delays[id] = nil
                testedAt[id] = nil
                customMeasurements.remove(id)
                tested.remove(id)
                failed.remove(id)
                skipped.remove(id)
                chainResults[id] = nil
                if connections.removeValue(forKey: id) != nil { personal?.remember(nil, for: id) }
            }
            scheduleExpiration()
        }
    }

    func clearPersonalDelays() {
        chainResults.removeAll()
        diagnostics.removeAll()
        cancelMeasurement()
        connections = connections.filter { !$0.key.hasPrefix("personal:") }
        personal?.clearResolved()
        skipped.removeAll()
        failed = failed.filter { !$0.hasPrefix("personal:") }
        delays = delays.filter { !$0.key.hasPrefix("personal:") }
        customMeasurements = customMeasurements.filter { !$0.hasPrefix("personal:") }
        testedAt = testedAt.filter { !$0.key.hasPrefix("personal:") }
        tested = tested.filter { !$0.hasPrefix("personal:") }
    }

    func clearDelays() {
        batchOrder = nil
        expiration?.cancel()
        expiration = nil
        chainResults.removeAll()
        diagnostics.removeAll()
        cancelMeasurement()
        connections.removeAll()
        personal?.clearResolved()
        skipped.removeAll()
        failed.removeAll()
        delays.removeAll()
        testedAt.removeAll()
        customMeasurements.removeAll()
        tested.removeAll()
    }

    func reloadFavorites() async {
        do { favorites = try await service.favorites() }
        catch { logEvent?(.favoritesFailed); errorMessage = String(localized: "无法重新读取收藏。", table: "Nodes") }
    }

    func load() async {
        do {
            favorites = try await service.favorites()
            errorMessage = nil
            ready = true
        } catch is CancellationError {
            return
        } catch {
            logEvent?(.favoritesFailed)
            errorMessage = error.localizedDescription
        }
    }

    func measure(_ targets: [ProxyNode], concurrency: Int, chainOverride: String? = nil, test: KernelSettings.SpeedTest? = nil) async throws -> Int {
        guard !measuring else { throw CancellationError() }
        var seen = Set<String>()
        let nodes = targets.filter { seen.insert($0.id).inserted }
        guard !nodes.isEmpty else { return 0 }
        batchOrder = delays
        measuring = true
        pending = seen
        batchIDs = seen
        total = nodes.count
        defer {
            batchOrder = nil
            measuring = false
            pending.removeAll()
            active.removeAll()
            batchIDs.removeAll()
            batch = nil
        }
        let task = Task {
            try Task.checkCancellation()
            let servers = useGroupTarget ? [:] : personal?.servers ?? [:]
            let global = test?.effectiveURL ?? globalTestAddress()
            let addresses = Dictionary(uniqueKeysWithValues: (personal?.value.chains ?? []).map {
                (PersonalLibrary.key($0.id), chainOverride ?? $0.testAddress ?? global)
            })
            let limit = min(KernelSettings.SpeedTest.concurrencyRange.upperBound, max(1, concurrency))
            let targets = nodes.filter { servers[$0.id]?.preferences.mode != .connection }
            // Endpoint checks need the same core, but no compiled outbound or credentials.
            let hasEndpoint = nodes.contains {
                guard let server = servers[$0.id] else { return false }
                return server.preferences.mode == .connection && server.endpoint?.canProbe == true
            }
            let probe: NodeMeasurement?
            do {
                if targets.isEmpty && !hasEndpoint { probe = nil }
                else if let prepare { probe = try await prepare(targets, test) }
                else {
                    probe = NodeMeasurement(latency: { [service] in try await service.latency(for: $0) },
                        connection: { _ in ServerProbe(.reachable) },
                        custom: { [service] node, _ in try await service.latency(for: node) },
                        chain: { [service] node, _, _ in
                            ChainMeasurement(relayMS: nil, exitMS: nil, responseMS: try await service.latency(for: node))
                        })
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                // A broken target configuration need not prevent an endpoint-only batch.
                if hasEndpoint, !targets.isEmpty, let prepare {
                    probe = try? await prepare([], test)
                } else { probe = nil }
            }
            let (count, completed) = await collect(nodes, probe, servers: servers, addresses: addresses, custom: test != nil, limit: limit)
            await probe?.close()
            try Task.checkCancellation()
            if test == nil, !completed.isEmpty {
                await completedBatch?(completed, .now)
            }
            return count
        }
        batch = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private enum Outcome: Sendable {
        case measured(Int?), chain(String, ChainMeasurement), connection(ServerProbe), unavailable, failed, cancelled
    }

    // Refill a slot as soon as it finishes. One unavailable member must not
    // cancel the other requests or hold their results behind a slow node.
    private func collect(_ nodes: [ProxyNode], _ probe: NodeMeasurement?, servers: [String:PersonalServer],
                         addresses: [String:String], custom: Bool, limit: Int) async -> (Int, [String: SubscriptionSnapshot.Outcome]) {
        return await withTaskGroup(of: (String, Outcome).self) { group in
            var queue = nodes.makeIterator()
            var completed = [String: SubscriptionSnapshot.Outcome]()
            var count = 0
            @MainActor func enqueue() {
                guard !Task.isCancelled, let node = queue.next() else { return }
                active.insert(node.id)
                let server = servers[node.id]
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        if let address = addresses[node.id] {
                            guard let check = probe?.chain else { return (node.id, .unavailable) }
                            return (node.id, .chain(address, try await check(node, address, .latency)))
                        }
                        if let server, server.preferences.mode == .connection {
                            guard let endpoint = server.endpoint, endpoint.canProbe else {
                                return (node.id, .connection(ServerProbe(.unsupported)))
                            }
                            guard let probe else { return (node.id, .unavailable) }
                            return (node.id, .connection(try await probe.connection(endpoint)))
                        }
                        // URLTest owns the entire dial and timeout budget. Its result
                        // does not identify the entry IP or the failed transport stage.
                        guard let probe else { return (node.id, .unavailable) }
                        if let server, server.preferences.mode == .custom {
                            guard let custom = probe.custom else { return (node.id, .unavailable) }
                            return (node.id, .measured(try await custom(node, server.preferences.address)))
                        }
                        return (node.id, .measured(try await probe.latency(node)))
                    } catch is CancellationError { return (node.id, .cancelled) }
                    catch RuntimeFailure.invalid, RuntimeFailure.unavailable { return (node.id, .unavailable) }
                    catch { return (node.id, .failed) }
                }
            }
            for _ in 0..<limit { enqueue() }
            for await (id, result) in group {
                guard !Task.isCancelled else { group.cancelAll(); break }
                pending.remove(id)
                active.remove(id)
                // Commit both columns and retry eligibility together. Until this
                // point a cancelled item retains its last unexpired measurement.
                var connection: ServerProbe?
                var latency: Int?
                var failure = false
                var connectionOnly = false
                switch result {
                case .cancelled: enqueue(); continue
                case .connection(let result):
                    connectionOnly = true
                    connection = result
                case .chain(let address, let result):
                    chainResults[id] = (address, result)
                    latency = result.responseMS
                    failure = latency == nil && !result.timedOut
                case .failed, .unavailable:
                    chainResults[id] = nil
                    if case .failed = result { failure = true }
                    else { connection = ServerProbe(.notRun) }
                case .measured(let ms):
                    latency = ms
                }
                // Only results from this invocation count. A cancelled or unavailable node
                // must not borrow a valid sample from the previous batch.
                if !connectionOnly, connection == nil, !id.hasPrefix("personal:") {
                    completed[id] = latency.map { .latency($0) } ?? (failure ? .failure : .timeout)
                }
                connections[id] = connection?.state
                if servers[id] != nil {
                    if connection == nil { connections[id] = latency == nil ? .unconfirmed : .reachable }
                    personal?.remember(connection?.ip, for: id)
                }
                if latency != nil || connection?.state.positive == true { count += 1 }
                if failure { failed.insert(id) } else { failed.remove(id) }
                if connectionOnly { skipped.insert(id) } else { skipped.remove(id) }
                if custom { customMeasurements.insert(id) } else { customMeasurements.remove(id) }
                tested.insert(id)
                delays[id] = latency
                testedAt[id] = Date()
                scheduleExpiration()
                enqueue()
            }
            return (count, completed)
        }
    }

    func removeFavorite(_ id: String) async {
        guard favorites.contains(id) else { return }
        await toggleFavorite(id)
    }

    func toggle(_ node: ProxyNode) async { await toggleFavorite(node.id) }

    private func toggleFavorite(_ id: String) async {
        guard ready else { return }
        ready = false
        defer { ready = true }
        do {
            favorites = try await service.toggling(id, in: favorites)
            logEvent?(.favoritesSaved)
        } catch {
            logEvent?(.favoritesFailed)
            errorMessage = error.localizedDescription
        }
    }
}
