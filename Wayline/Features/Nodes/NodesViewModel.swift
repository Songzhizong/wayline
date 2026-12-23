import Foundation
import Observation
import WaylineApplication
import WaylineDomain

@MainActor @Observable
final class NodesViewModel {
    private let service: NodeService
    var nodes: [ProxyNode] { service.nodes }
    private(set) var favorites: Set<String> = []
    private(set) var delays: [String: Int] = [:]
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
    @ObservationIgnored var timeout: () -> Int = { 5 }
    @ObservationIgnored var probeServer: ServerProbe.Run = { _, _ in ServerProbe(.unsupported) }
    private(set) var connections = [String:ServerProbe.State]()
    private(set) var connecting = Set<String>()
    private(set) var skipped = Set<String>()
    private(set) var tested: Set<String> = []
    private(set) var measuring = false
    private(set) var failed: Set<String> = []
    private(set) var pending: Set<String> = []
    private(set) var active: Set<String> = []
    private(set) var total = 0
    @ObservationIgnored var prepare: (([ProxyNode], KernelSettings.SpeedTest?) async throws -> NodeMeasurement)?
    @ObservationIgnored private var batch: Task<Int, Error>?

    func cancelMeasurement() { batch?.cancel() }

    func needsRetry(_ id: String) -> Bool {
        if skipped.contains(id) { return connections[id]?.positive == false && connections[id] != .unsupported }
        return tested.contains(id) && delays[id] == nil
    }

    func latencyLevel(_ id: String, speed: KernelSettings.SpeedTest) -> KernelSettings.SpeedTest.LatencyLevel? {
        guard !pending.contains(id) else { return nil }
        if let ms = delays[id] { return speed.latencyLevel(milliseconds: ms) }
        if skipped.contains(id), !needsRetry(id) { return nil }
        return tested.contains(id) ? .unavailable : nil
    }

    func delayText(_ id: String, untested: String = String(localized: "未测速")) -> String {
        if active.contains(id) { return String(localized: "测速中", table: "Nodes") }
        if pending.contains(id) { return String(localized: "等待中") }
        if skipped.contains(id) { return connections[id]?.localizedTitle ?? String(localized: "未执行") }
        if failed.contains(id) { return String(localized: "失败") }
        if let ms = delays[id] { return "\(ms) ms" }
        return tested.contains(id) ? String(localized: "超时") : untested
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

    func summary(for targets: some Sequence<ProxyNode>, speed: KernelSettings.SpeedTest) -> MeasurementSummary {
        var result = MeasurementSummary()
        let tested = self.tested
        guard !tested.isEmpty else { return result }
        for node in targets where tested.contains(node.id) {
            let id = node.id
            switch latencyLevel(id, speed: speed) {
            case .fast: result.normal += 1
            case .medium, .slow: result.slow += 1
            case .unavailable:
                if skipped.contains(id) ? connections[id] == .timedOut : !failed.contains(id) {
                    result.timeouts += 1
                } else {
                    result.failures += 1
                }
                result.retry.append(node)
            case nil:
                guard !pending.contains(id), skipped.contains(id), connections[id]?.positive == true else { continue }
                result.normal += 1
            }
            if let date = testedAt[id], date > (result.latest ?? .distantPast) { result.latest = date }
        }
        return result
    }

    private func scheduleExpiration() {
        guard expiration == nil, let oldest = testedAt.values.min() else { return }
        let delay = max(0, oldest.addingTimeInterval(cacheLifetime).timeIntervalSinceNow)
        expiration = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            expiration = nil
            let cutoff = Date().addingTimeInterval(-cacheLifetime)
            for (id, date) in testedAt where date <= cutoff {
                delays[id] = nil
                testedAt[id] = nil
                tested.remove(id)
                failed.remove(id)
                skipped.remove(id)
                chainResults[id] = nil
                if !pending.contains(id) { connections[id] = nil }
            }
            scheduleExpiration()
        }
    }

    func clearPersonalDelays() {
        chainResults.removeAll()
        cancelMeasurement()
        connections.removeAll()
        skipped.removeAll()
        failed = failed.filter { !$0.hasPrefix("personal:") }
        delays = delays.filter { !$0.key.hasPrefix("personal:") }
        testedAt = testedAt.filter { !$0.key.hasPrefix("personal:") }
        tested = tested.filter { !$0.hasPrefix("personal:") }
    }

    func clearDelays() {
        expiration?.cancel()
        expiration = nil
        chainResults.removeAll()
        cancelMeasurement()
        connections.removeAll()
        skipped.removeAll()
        failed.removeAll()
        delays.removeAll()
        testedAt.removeAll()
        tested.removeAll()
    }

    func reloadFavorites() async {
        do { favorites = try await service.favorites() }
        catch { logEvent?(.favoritesFailed); errorMessage = String(localized: "无法重新读取收藏。", table: "Nodes") }
    }

    func load() async {
        do {
            favorites = try await service.favorites()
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
        total = nodes.count
        defer {
            batchOrder = nil
            measuring = false
            pending.removeAll()
            active.removeAll()
            connecting.removeAll()
            batch = nil
        }
        let task = Task {
            try Task.checkCancellation()
            let servers = personal?.servers ?? [:]
            let global = test?.effectiveURL ?? globalTestAddress()
            let addresses = Dictionary(uniqueKeysWithValues: (personal?.value.chains ?? []).map {
                (PersonalLibrary.key($0.id), chainOverride ?? $0.testAddress ?? global)
            })
            let limit = min(KernelSettings.SpeedTest.concurrencyRange.upperBound, max(1, concurrency))
            let targets = nodes.filter { servers[$0.id]?.preferences.mode != .connection }
            let probe: NodeMeasurement?
            do {
                if targets.isEmpty { probe = nil }
                else if let prepare { probe = try await prepare(targets, test) }
                else {
                    probe = NodeMeasurement(latency: { [service] in try await service.latency(for: $0) },
                        custom: { [service] node, _ in try await service.latency(for: node) },
                        chain: { [service] node, _ in
                            ChainMeasurement(relayMS: nil, exitMS: nil, responseMS: try await service.latency(for: node))
                        })
                }
            } catch {
                // A broken target configuration must not suppress independent endpoint probes.
                guard !Task.isCancelled, nodes.contains(where: { servers[$0.id] != nil }) else { throw error }
                probe = nil
            }
            let count = await collect(nodes, probe, servers: servers, addresses: addresses, limit: limit, seconds: test?.timeout ?? timeout())
            await probe?.close()
            try Task.checkCancellation()
            return count
        }
        batch = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private enum Outcome: Sendable {
        case measured(Int?), chain(String, ChainMeasurement), failed, skipped, cancelled
    }

    // Refill a slot as soon as it finishes. One unavailable member must not
    // cancel the other requests or hold their results behind a slow node.
    private func collect(_ nodes: [ProxyNode], _ probe: NodeMeasurement?, servers: [String:PersonalServer],
                         addresses: [String:String], limit: Int, seconds: Int) async -> Int {
        let run = probeServer
        return await withTaskGroup(of: (String, Outcome).self) { group in
            var queue = nodes.makeIterator()
            var count = 0
            @MainActor func enqueue() {
                guard !Task.isCancelled, let node = queue.next() else { return }
                active.insert(node.id)
                let server = servers[node.id]
                if server != nil { connecting.insert(node.id) }
                group.addTask { [weak self] in
                    do {
                        try Task.checkCancellation()
                        if let address = addresses[node.id] {
                            guard let check = probe?.chain else { return (node.id, .failed) }
                            return (node.id, .chain(address, try await check(node, address)))
                        }
                        if let server {
                            let result: ServerProbe
                            if let endpoint = server.endpoint { result = await run(endpoint, seconds) }
                            else { result = ServerProbe(.unsupported) }
                            try Task.checkCancellation()
                            await self?.connected(result, id: node.id)
                            // A preflight can reach a different DNS address than the full probe.
                            if server.preferences.mode == .connection {
                                return (node.id, .skipped)
                            }
                            if server.preferences.mode == .custom {
                                guard let custom = probe?.custom else { return (node.id, .failed) }
                                return (node.id, .measured(try await custom(node, server.preferences.address)))
                            }
                        }
                        guard let probe else { return (node.id, .failed) }
                        return (node.id, .measured(try await probe.latency(node)))
                    } catch is CancellationError { return (node.id, .cancelled) }
                    catch { return (node.id, .failed) }
                }
            }
            for _ in 0..<limit { enqueue() }
            for await (id, result) in group {
                guard !Task.isCancelled else { group.cancelAll(); break }
                pending.remove(id)
                active.remove(id)
                switch result {
                case .cancelled: enqueue(); continue
                case .skipped:
                    failed.remove(id)
                    tested.insert(id)
                    delays[id] = nil
                    if connections[id]?.positive == true { count += 1 }
                case .chain(let address, let result):
                    chainResults[id] = (address, result)
                    tested.insert(id)
                    delays[id] = result.responseMS
                    if result.responseMS == nil && !result.timedOut { failed.insert(id) }
                    else { failed.remove(id) }
                    if result.responseMS != nil { count += 1 }
                case .failed:
                    chainResults[id] = nil
                    tested.insert(id)
                    failed.insert(id)
                    delays[id] = nil
                case .measured(let latency):
                    failed.remove(id)
                    tested.insert(id)
                    delays[id] = latency
                    if latency != nil {
                        if servers[id] != nil { connections[id] = .reachable }
                        count += 1
                    }
                }
                if case .skipped = result { skipped.insert(id) } else { skipped.remove(id) }
                testedAt[id] = Date()
                scheduleExpiration()
                enqueue()
            }
            return count
        }
    }

    private func connected(_ result: ServerProbe, id: String) {
        guard !Task.isCancelled else { return }
        connecting.remove(id)
        connections[id] = result.state
        if let ip = result.ip { personal?.remember(ip, for: id) }
    }

    func toggle(_ node: ProxyNode) async {
        guard ready else { return }
        ready = false
        defer { ready = true }
        do {
            favorites = try await service.toggling(node, in: favorites)
            logEvent?(.favoritesSaved)
        } catch {
            logEvent?(.favoritesFailed)
            errorMessage = error.localizedDescription
        }
    }
}
