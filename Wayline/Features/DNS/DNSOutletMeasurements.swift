import Foundation
import Observation
import WaylineApplication
import WaylineBridgeMihomo
import WaylineDomain

extension DNSModel {
    func sourceNodeName(_ id: String) -> String? {
        guard let sources = overview?.configurations else { return nil }
        for source in sources where !source.blocked {
            if let node = source.node(id: id) { return node.name + " · " + source.label }
        }
        return nil
    }

    func loadedGroup(_ id: String) -> DNSOutlet? {
        guard let name = outlets[id] else { return nil }
        return DNSOutlet.loaded(id: id, name: name, catalogs: overview?.configurations ?? [], regions: [:], chains: [])
    }

    var outletCandidates: [DNSOutlet] {
        let builtIns = [
            DNSOutlet(id: "direct", name: String(localized: "直连"), sourceID: "", source: "", region: .unknown, kind: .builtIn),
            DNSOutlet(id: "main", name: String(localized: "跟随主要出口"), sourceID: "", source: "", region: .unknown, kind: .builtIn)
        ]
        return builtIns + proxyOutlets
    }

    private var proxyOutlets: [DNSOutlet] {
        if preview {
            let personal = String(localized: "我的代理")
            return [
                DNSOutlet(id: "group:personal:sample", name: String(localized: "示例策略组 A", table: "DNS"),
                          sourceID: "personal", source: personal, region: .unknown, kind: .group),
                DNSOutlet(id: "group:A:sample", name: String(localized: "示例策略组 B", table: "DNS"),
                          sourceID: "A", source: String(localized: "示例订阅 \("A")", table: "DNS"), region: .unknown, kind: .group),
                DNSOutlet(id: "personal:chain", name: String(localized: "示例代理链", table: "DNS"),
                          sourceID: "personal", source: personal, region: .unknown, kind: .chain)
            ] + ["HK","HK","JP","JP","SG","US"].enumerated().map { index, code in
                let key = index.isMultiple(of: 2) ? "A" : "B"
                let number = String(format: "%02d", index + 1)
                return DNSOutlet(id: "sample-\(index)", name: String(localized: "示例节点 \(number)", table: "DNS"),
                                 sourceID: key, source: String(localized: "示例订阅 \(key)", table: "DNS"), region: .country(code))
            }
        }
        return DNSOutlet.candidates(in: overview?.configurations ?? [], loaded: outlets,
                                    regions: local?.outletRegions ?? [:], chains: Set((local?.chainHops ?? [:]).keys))
    }

    var favoriteOutlets: Set<String> {
        if preview { return ["sample-0", "sample-1"] }
        guard let overview else { return [] }
        return overview.nodes.favorites
    }

    func measure(_ ids: Set<String>, server: DNSServer, config: DNSSettings,
                 receive: @escaping @MainActor @Sendable (String, DNSRecord?) -> Void) async throws {
        guard !preview else { throw DNSIssue(String(localized: "模拟模式未接管网络，无法执行真实查询。", table: "DNS")) }
        let state = try probeNetwork()
        let context = probeContext
        let probe = tunMode ? tunProbe : nil
        let config = try measurementSettings(config, network: state)
        guard local?.measurementReady != false else { throw DNSIssue(String(localized: "出口不可用")) }
        let concurrency = speedTest.concurrency
        let live = routeSnapshot
        let generation = overview?.generation
        let network = local?.networkRevision
        let extra = DNSOutlet.independent(ids.subtracting(live.names.keys), in: overview?.configurations ?? [])
        let loaded = ids.subtracting(extra)
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && !self.readOnly && self.probeContext == context &&
                self.local?.measurementReady != false && self.routeSnapshot == live &&
                self.overview?.generation == generation && self.local?.networkRevision == network &&
                (try? self.probeNetwork()) == state
        }
        let deliver: @MainActor @Sendable (String, DNSRecord?) -> Bool = { id, row in
            guard current() else { return false }
            receive(id, row)
            return true
        }
        let measurement = DNSMeasurement(liveRoutes: live, protectedCore: protectedCore)
        if !loaded.isEmpty {
            let liveProbe: DNSMeasurement.Probe? = probe.map { send in
                { @Sendable _, request in try await send(live, context.revision, request, nil) }
            }
            await measurement.run(loaded.sorted(), server: server, config: config, network: state,
                                  concurrency: concurrency, probe: liveProbe, receive: deliver)
        }
        try Task.checkCancellation()
        guard current() else { return }
        if !extra.isEmpty {
            guard let local else { throw DNSIssue(String(localized: "出口不可用")) }
            let input = try await local.measurementInput(extra, usingTUN: probe != nil)
            guard current() else { return }
            if let probe {
                let adapters = try await Task.detached { try DNSMeasurement.compiledProxies(input, ids: extra) }.value
                guard current() else { return }
                await measurement.run(extra.sorted(), server: server, config: config, network: state,
                                      concurrency: concurrency, probe: { id, request in
                    guard let adapter = adapters[id] else { throw DNSOutletUnavailable() }
                    return try await probe(live, context.revision, request, adapter)
                }, receive: deliver)
                return
            }
            let session = try await makeDNSMeasurement(input)
            if current() {
                await session.run(extra.sorted(), server: server, config: config, network: state,
                                  concurrency: concurrency, receive: deliver)
            }
            await session.close()
        }
    }
}

@MainActor @Observable
final class DNSOutletMeasurements {
    struct Sample {
        let date = Date.now
        let ms: Int?
        let detail: String
        let timeout: Bool

        init(_ row: DNSRecord?) {
            let attempts = row?.probe?.attempts ?? []
            ms = row.flatMap { $0.status == "NOERROR" && !$0.address.isEmpty ? $0.ms : nil }
            timeout = ["budget", "timeout"].contains(attempts.last?.failure ?? "")
            if let failure = attempts.last, !failure.failure.isEmpty {
                detail = failure.failureTitle
            } else if let row, row.status != "NOERROR" {
                detail = DNSRecord.statusTitle(row.status)
            } else if ms != nil {
                detail = "example.com · A"
            } else {
                detail = String(localized: "没有可用的测试结果。", table: "DNS")
            }
        }
    }

    var filter = DNSOutletFilter()
    var selected = Set<String>()
    var order = DNSOutletOrder.original
    var rows = [DNSOutlet]()
    private(set) var samples = [String:Sample]()
    private(set) var pending = Set<String>()
    private(set) var total = 0
    private(set) var error: String?
    private var task: Task<Void,Never>?
    var running: Bool { task != nil }
    private var initialized = false

    func load(model: DNSModel, server: DNSServer) {
        rows = model.outletCandidates
        if !initialized && !rows.isEmpty {
            initialized = true
            if let saved = model.outletFilters[server.id] { filter = saved }
        }
        filter.reconcile(rows)
        selected.formIntersection(rows.map(\.id))
        expire()
    }

    func visible(favorites: Set<String>) -> [DNSOutlet] {
        let matches = filter.matches(rows, favorites: favorites)
        return order.sorted(matches) { samples[$0]?.ms }
    }

    func start(_ ids: Set<String>, model: DNSModel, server: DNSServer, config: DNSSettings) {
        guard !running, !ids.isEmpty else { return }
        order.beginMeasurement()
        error = nil
        for id in ids { samples.removeValue(forKey: id) }
        total = ids.count
        pending = ids
        task = Task {
            do {
                try await model.measure(ids, server: server, config: config) { id, row in
                    guard !Task.isCancelled else { return }
                    self.samples[id] = Sample(row)
                    self.pending.remove(id)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = (error as? DNSIssue)?.localizedDescription ??
                    String(localized: "无法完成 DNS 测速，请检查服务器和查询出口。", table: "DNS")
            }
            guard !Task.isCancelled else { return }
            pending.removeAll()
            task = nil
        }
    }

    func expire() { samples = samples.filter { $0.value.date.timeIntervalSinceNow > -300 } }

    func stop(reset: Bool = false) {
        task?.cancel()
        task = nil
        pending.removeAll()
        error = nil
        if reset { samples.removeAll() }
    }
}
