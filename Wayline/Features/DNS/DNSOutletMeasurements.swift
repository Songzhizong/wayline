import Foundation
import Observation
import WaylineApplication
import WaylineBridgeMihomo
import WaylineDomain
import WaylineRuntimeAPI

extension DNSModel {
    var personalOutletIssues: [String:String] {
        guard let overview, let catalog = overview.personal.catalog else { return [:] }
        return DNSOutlet.personalIssues(catalog, selection: overview.proxies)
    }

    func personalOutletIssue(_ id: String) -> String? {
        guard !preview, DNSOutlet.isPersonal(id), overview?.personal.catalog != nil else { return nil }
        if catalogOutletName(id) == nil {
            return String(localized: "引用的个人出口已不存在，请重新选择。", table: "DNS")
        }
        return personalOutletIssues[id]
    }

    func catalogOutletName(_ id: String) -> String? {
        if DNSOutlet.isPersonal(id), let catalog = overview?.personal.catalog {
            let name = catalog.groups.first { "group:" + $0.id == id }?.name ??
                catalog.byID.values.first { $0.id == id }?.name
            return name.map { $0 + " · " + String(localized: "我的代理") }
        }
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
        var regions = local?.outletRegions ?? [:]
        if let personal = overview?.personal, let catalog = personal.catalog {
            for node in catalog.servers { regions[node.id] = personal.memberRegion(node) }
        }
        return DNSOutlet.candidates(in: overview?.configurations ?? [], loaded: outlets,
                                    regions: regions, chains: Set((local?.chainHops ?? [:]).keys), personal: overview?.personal.catalog)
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
        let extra = ids.subtracting(live.names.keys).subtracting(["direct", "main"])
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
        guard !extra.isEmpty, let overview else { return }
        let eligible = DNSOutlet.additional(extra, in: overview.configurations, personal: overview.personal.catalog,
                                            selection: overview.proxies)
        for id in extra.subtracting(eligible) { receive(id, nil) }
        func runExtra(_ extra: Set<String>) async throws {
            guard !extra.isEmpty, current() else { return }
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
        // Split only resource failures. Never retry an unavailable process or a stale snapshot.
        func runBatch(_ ids: Set<String>) async throws {
            do { try await runExtra(ids) }
            catch {
                try Task.checkCancellation()
                guard current() else { return }
                guard error is ConfigurationComposer.Issue || (error as? CompilationDiagnostic)?.resource != nil else {
                    throw error
                }
                guard ids.count > 1 else {
                    if let id = ids.first { receive(id, nil) }
                    return
                }
                let left = Set(ids.prefix(ids.count / 2))
                try await runBatch(left)
                try await runBatch(ids.subtracting(left))
            }
        }
        try await runBatch(eligible)
    }
}

@MainActor @Observable
final class DNSOutletMeasurements {
    struct Sample {
        let date = Date.now
        let ms: Int?
        let detail: String
        let timeout: Bool

        init(_ row: DNSRecord?, issue: String? = nil) {
            let attempts = row?.probe?.attempts ?? []
            ms = row.flatMap { $0.status == "NOERROR" && !$0.address.isEmpty ? $0.ms : nil }
            timeout = ["budget", "timeout"].contains(attempts.last?.failure ?? "")
            if let issue { detail = issue }
            else if let failure = attempts.last, !failure.failure.isEmpty {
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
    var issues = [String:String]()
    private(set) var samples = [String:Sample]()
    private(set) var pending = Set<String>()
    private(set) var total = 0
    private(set) var error: String?
    private var task: Task<Void,Never>?
    var running: Bool { task != nil }
    private var initialized = false

    func load(model: DNSModel, server: DNSServer) {
        rows = model.outletCandidates
        issues = model.personalOutletIssues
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
                    self.samples[id] = Sample(row, issue: self.issues[id])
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
