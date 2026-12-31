@testable import WaylinePersistence
import Foundation
import Testing
import WaylineApplication
import WaylineDomain
@testable import WaylineBridgeMihomo
import WaylineRuntimeAPI

struct DNSOutletTests {
    private actor ProbeCounter {
        var active = 0
        var peak = 0

        func probe() async throws -> DNSResponse {
            active += 1
            defer { active -= 1 }
            peak = max(peak, active)
            try await Task.sleep(for: .milliseconds(50))
            throw CancellationError()
        }
    }

    @MainActor @Test(arguments: [1, 2, 8, 64])
    func measurementRespectsConcurrency(limit: Int) async {
        let ids = (0..<10).map(String.init)
        let counter = ProbeCounter()
        let measurement = DNSMeasurement(liveRoutes: DNSRoutes(names: [:], version: "test"))
        var completed = [String]()
        await measurement.run(ids, server: DNSServer(), config: DNSSettings(), network: DNSNetwork(),
                              concurrency: limit, probe: { _, _ in try await counter.probe() }) { id, _ in
            completed.append(id)
            return true
        }
        #expect(await counter.peak == min(limit, ids.count))
        #expect(completed.sorted() == ids.sorted())
    }

    private func sources() throws -> [ConfigurationCatalog] {
        try ["A","B"].map { key in
            let doc = try compilationDocument("""
            proxies:
              - {name: Example, type: http, server: example.invalid, port: 80}
              - {name: Example2, type: http, server: example.invalid, port: 81}
            """)
            return ConfigurationCatalog(doc, label: key)
        }
    }

    @Test func sameNameSeparateSubscriptions() throws {
        let sources = try sources()
        let first = try #require(sources[0].nodes.first?.id)
        let second = try #require(sources[1].nodes.first?.id)
        let rows = DNSOutlet.candidates(in: sources, loaded: [first:"Example", "group:test":"Example"],
                                        regions: [first:.country("JP"), second:.country("HK")], chains: [])
        #expect(rows.count == 5)
        #expect(Set(rows.map(\.id)).count == rows.count)
        var filter = DNSOutletFilter()
        filter.sources = [sources[0].key]
        filter.regions = ["JP"]
        var selected = Set(filter.matches(rows, favorites: []).map(\.id))
        #expect(selected == [first])
        filter.sources = [sources[1].key]
        filter.regions = ["HK"]
        selected.formUnion(filter.matches(rows, favorites: []).map(\.id))
        #expect(selected == [first,second])
        filter.sources.insert(sources[0].key)
        filter.regions.insert("JP")
        filter.search = "EXAMPLE"
        #expect(Set(filter.matches(rows, favorites: []).map(\.id)) == selected)
        filter.favoritesOnly = true
        #expect(filter.matches(rows, favorites: [second]).map(\.id) == [second])
        filter.reconcile(rows.filter { $0.id == first })
        #expect(filter.sources == [sources[0].key])
        #expect(filter.regions == ["JP"])
        #expect(filter.matches(rows, favorites: [second]).isEmpty)
    }

    @Test func outletTypeAndOwnerAreIndependent() throws {
        let catalogs = try sources()
        let group = "group:" + catalogs[0].key + ":test"
        let personal = "group:personal:test"
        let chain = "personal:chain"
        let rows = DNSOutlet.candidates(in: catalogs, loaded: [group: "Same", personal: "Same", chain: "Chain"],
                                        regions: [:], chains: [chain])
        var filter = DNSOutletFilter()
        filter.kind = .group
        #expect(Set(filter.matches(rows, favorites: []).map(\.id)) == [group, personal])
        filter.sources = ["personal"]
        #expect(filter.matches(rows, favorites: []).map(\.id) == [personal])
        filter.kind = .chain
        #expect(filter.matches(rows, favorites: []).map(\.id) == [chain])
        filter.kind = .group
        filter.sources = [catalogs[0].key]
        filter.search = "same"
        #expect(filter.matches(rows, favorites: []).map(\.id) == [group])
        filter.search = "B"
        #expect(filter.matches(rows, favorites: []).isEmpty)
        filter = .init()
        let direct = DNSOutlet(id: "direct", name: "Direct", sourceID: "", source: "", region: .unknown, kind: .builtIn)
        let all = [direct] + rows
        #expect(filter.matches(all, favorites: []).first == direct)
        let results = [direct.id: 18, group: 9, personal: 32]
        let ranked = DNSOutletOrder.fastestFirst.sorted(all) { results[$0] }
        #expect(ranked.prefix(3).map(\.id) == [group, direct.id, personal])
        filter.regions = ["unknown"]
        #expect(!filter.matches(all, favorites: []).contains(direct))
        filter.regions = []
        filter.kind = .node
        #expect(filter.matches(all, favorites: []).count == 4)
    }

    @Test func latencyOrderUpdatesAsRepliesArrive() throws {
        let rows = DNSOutlet.candidates(in: try sources(), loaded: [:], regions: [:], chains: [])
        let ids = rows.map(\.id)
        try #require(ids.count == 4)
        var order = DNSOutletOrder.original
        var replies = [String:Int]()
        func visible() -> [String] { order.sorted(rows) { replies[$0] }.map(\.id) }
        order.beginMeasurement()
        #expect(order == .fastestFirst)
        #expect(visible() == ids)
        replies[ids[3]] = 102
        #expect(visible() == [ids[3], ids[0], ids[1], ids[2]])
        replies[ids[1]] = 47
        replies[ids[2]] = 47
        #expect(visible() == [ids[1], ids[2], ids[3], ids[0]])
        order.toggle()
        order.beginMeasurement()
        #expect(visible() == [ids[3], ids[1], ids[2], ids[0]])
        replies[ids[3]] = nil
        #expect(visible() == [ids[1], ids[2], ids[0], ids[3]])
        order.toggle()
        replies[ids[3]] = 0
        #expect(visible().first == ids[3])
    }

    @Test func tunMeasurementCompilesOnlySelectedIndependentAdapter() throws {
        let doc = try compilationDocument("""
        proxies:
          - {name: Selected, type: socks5, server: selected.example.org, port: 1080}
          - {name: Other, type: socks5, server: other.example.org, port: 1080}
        """)
        let catalog = ConfigurationCatalog(doc, label: "A")
        let selected = try #require(catalog.nodes.first?.id)
        let selection = ProxySelection(profile: "", groups: [], state: .init())
        let route = GlobalRoute(selection: selection, sources: [catalog], library: nil, primary: nil, pin: nil)
        let library = PersonalLibrary()
        let plan = try ConfigurationComposer.compose(route: route, preview: nil, rules: nil, library: library,
                                                     personal: nil, paused: true, mode: .direct, measurementNodes: [selected])
        let input = RuntimeConfiguration(configuration: plan, documents: [doc.id:doc], library: library,
                                         settings: .init(), target: .localOnly)
        let adapters = try DNSMeasurement.compiledProxies(input, ids: Set(catalog.nodes.map(\.id)))
        let payload = try #require(adapters[selected])
        #expect(adapters.count == 1)
        #expect(payload.contains("selected.example.org"))
        #expect(!payload.contains("other.example.org"))
    }

    @Test func composeOnlySelectedSourceNodes() throws {
        let catalogs = try sources()
        let ids = Set(catalogs.compactMap { $0.nodes.first?.id })
        let filtered = DNSOutlet.independent(ids.union(["missing","group:test","direct","main"]), in: catalogs)
        #expect(filtered == ids)
        let selection = ProxySelection(profile: "", groups: [], state: .init())
        let global = GlobalRoute(selection: selection, sources: catalogs, library: nil, primary: nil, pin: nil)
        let plan = try ConfigurationComposer.compose(route: global, preview: nil, rules: nil, library: .init(),
                                                     personal: nil, paused: true, mode: .direct, measurementNodes: filtered)
        #expect(Set(plan.versions.keys) == Set(catalogs.map(\.id)))
        #expect(Set(plan.dependencies.keys) == ids)
        #expect(DNSOutlet.independent(ids, in: [catalogs[0]]).count == 1)
    }
}

@Test func tunDNSControllerAdmitsFullMeasurementBatch() async throws {
    // Hold every connection open so queued requests cannot reuse an earlier slot.
    let directory = URL(fileURLWithPath: "/private/tmp").appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appending(path: "probe.sock").path
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(listener >= 0)
    defer { close(listener) }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    let count = KernelSettings.SpeedTest.concurrencyRange.upperBound
    try #require(bound == 0 && listen(listener, Int32(count)) == 0)
    let api = MihomoController(socketPath: path, pid: getpid())
    let routes = DNSRoutes(names: [:], version: "test")
    let session = UUID()
    try await withThrowingTaskGroup(of: Void.self) { group in
        var peers = [Int32]()
        defer {
            group.cancelAll()
            for peer in peers { close(peer) }
        }
        for _ in 0..<count {
            group.addTask {
                let query = DNSRequest("measure", config: DNSSettings(), network: DNSNetwork(), routes: routes)
                _ = try? await api.probeDNS(session, routes: routes, revision: 1, query: query)
            }
        }
        for _ in 0..<count {
            var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            try #require(poll(&ready, 1, 5000) > 0, "Only \(peers.count) simultaneous DNS probes")
            let peer = accept(listener, nil, nil)
            try #require(peer >= 0)
            peers.append(peer)
        }
    }
}

extension DNSOutletTests {
    @Test func dnsPersonalResourcesAreIndependentOfMainRoute() throws {
        let docs = try ["a", "b"].map { host in
            try compilationDocument("proxies: [{name: Same, type: http, server: \(host).example.org, port: 80}]")
        }
        let sources = docs.map { ConfigurationCatalog($0, label: $0.id.uuidString) }
        let refs = docs.map { PersonalLibrary.GroupNode(source: $0.id, original: "Same") }
        var group = PersonalLibrary.Entry(yaml: """
        {name: Auto, type: url-test, url: https://example.org/check, interval: 60, proxies: ['\(refs[0].key)', '\(refs[1].key)']}
        """)
        group.memberNodes = refs
        let nested = PersonalLibrary.Entry(yaml: "{name: Pick, type: select, proxies: [Auto, Chain], default-selected: Chain}")
        let server = PersonalLibrary.Entry(yaml: "{name: Exit, type: http, server: exit.example.org, port: 80}")
        let chain = PersonalLibrary.Chain(name: "Chain", relay: .node(docs[0].id, "Same"), exit: .personal(server.id))
        var library = PersonalLibrary()
        library.servers = [server]
        library.chains = [chain]
        library.groups = [group, nested]
        let key = PersonalLibrary.key
        let auto = "group:" + key(group.id), pick = "group:" + key(nested.id)
        let ids: Set<String> = [auto, pick, key(server.id), key(chain.id)]
        let document = try PersonalEditor.document(library)
        for available in [sources, Array(sources.prefix(1)), sources] {
            let catalog = PersonalCatalog(library, document: document,
                external: Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0.personalEndpoints) }))
            let selection = ProxySelection(profile: "", groups: catalog.groups, state: .init())
            let route = GlobalRoute(selection: selection, sources: available, library: catalog, primary: nil, pin: nil)
            let rows = DNSOutlet.candidates(in: available, loaded: [auto: "Old"], regions: [:], chains: [], personal: catalog)
            #expect(rows.filter { $0.sourceID == "personal" }.count == 4)
            #expect(rows.first { $0.id == auto }?.name == "Auto")
            #expect(rows.first { $0.id == key(chain.id) }?.kind == .chain)
            var filter = DNSOutletFilter()
            filter.toggleSource("personal")
            filter.kind = .group
            var reversed = DNSOutletFilter()
            reversed.kind = .group
            reversed.toggleSource("personal")
            #expect(filter == reversed)
            #expect(Set(filter.matches(rows, favorites: []).map(\.id)) == [auto, pick])
            filter.toggleSource(sources[0].key)
            filter.regions = ["JP"]
            filter.search = "Auto"
            #expect(filter.matches(rows, favorites: []).map(\.id) == [auto])
            filter.toggleSource(nil)
            #expect(filter.sources.isEmpty && filter.kind == .group && filter.search == "Auto")
            let roots = DNSOutlet.additional(ids.union(["group:personal:deleted"]), in: available,
                                              personal: catalog, selection: selection)
            let plan = try ConfigurationComposer.compose(route: route, preview: nil, rules: nil, library: library,
                personal: catalog, paused: false, mode: .direct, measurementNodes: roots)
            #expect(plan.fallback == ProxyMember.direct.id && plan.personal.isEmpty)
            if available.count == 1 {
                #expect(roots == [key(server.id), key(chain.id)])
                #expect(plan.dependencies[auto] == nil && plan.dependencies[pick] == nil)
                #expect(DNSOutlet.personalIssues(catalog, selection: selection)[pick]?.contains("Auto") == true)
                continue
            }
            #expect(roots == ids)
            #expect(plan.selections[pick] == key(chain.id))
            #expect(plan.versions.count == 2)
            let input = RuntimeConfiguration(configuration: plan, documents: Dictionary(uniqueKeysWithValues: docs.map { ($0.id, $0) }),
                                             library: library, settings: .init(), target: .localOnly)
            let labels = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.name) })
            let candidate = try MihomoBridge.Candidate(input, profile: "", labels: labels)
            #expect(roots.isSubset(of: Set(candidate.dnsNames.keys)))
            #expect(candidate.dnsNames["main"] == nil)
            let paths = try DNSMeasurement.compiledProxies(input, ids: roots)
            let automatic = try #require(paths[auto])
            #expect(automatic.contains("a.example.org") && automatic.contains("b.example.org"))
            #expect(!automatic.contains("exit.example.org"))
            #expect(try YAML.parse(automatic).sequence?.last?["type"]?.string == "url-test")
            let fixed = try YAML.parse(#require(paths[key(chain.id)]))
            #expect(fixed.sequence?.count == 2)
            #expect(fixed[1]?["dialer-proxy"]?.string == fixed[0]?["name"]?.string)
            let parent = try YAML.parse(#require(paths[pick]))
            #expect(parent.sequence?.count == 5)
            #expect(parent.sequence?.last?["default-selected"]?.string == fixed[1]?["name"]?.string)
            #expect(try YAML.parse(#require(paths[key(server.id)])).sequence?.count == 1)

            var state = SessionState()
            state.mockSelections["personal"] = [key(nested.id): auto]
            let changed = ProxySelection(profile: "", groups: catalog.groups, state: state)
            let newRoute = GlobalRoute(selection: changed, sources: available, library: catalog, primary: nil, pin: nil)
            let updated = try ConfigurationComposer.compose(route: newRoute, preview: nil, rules: nil, library: library,
                personal: catalog, paused: false, mode: .direct, measurementNodes: [pick])
            #expect(updated.selections[pick] == auto)
            #expect(updated.fallback == plan.fallback && updated.versions == plan.versions)
            let next = RuntimeConfiguration(configuration: updated, documents: Dictionary(uniqueKeysWithValues: docs.map { ($0.id, $0) }),
                                            library: library, settings: .init(), target: .localOnly)
            let after = try MihomoBridge.Candidate(next, profile: "", labels: labels)
            #expect(after.dnsNames[pick] == candidate.dnsNames[pick])
            let recompiled = try DNSMeasurement.compiledProxies(next, ids: [pick])
            let selector = try YAML.parse(#require(recompiled[pick])).sequence?.last
            #expect(selector?["default-selected"]?.string == candidate.dnsNames[auto])
        }
    }

    @Test func dnsPersonalRouteSurvivesReloadAndKeepsDirectOnlyConstraints() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = DNSSettings()
        let route = "group:" + PersonalLibrary.key(UUID())
        settings.servers[0].route = route
        try DNSFiles(root: root).save(settings)
        let saved = try DNSFiles(root: root).read()
        #expect(saved.servers[0].route == route)
        for transport in ["UDP", "DoQ"] {
            var invalid = saved
            invalid.servers[0].transport = transport
            invalid.servers[0].address = "192.0.2.1"
            #expect(throws: DNSIssue.self) { try invalid.validate() }
            invalid.servers[0].route = "direct"
            try invalid.validate()
        }
        settings.node = settings.servers[0].id
        #expect(throws: DNSIssue.self) { try settings.validate() }
    }
}
