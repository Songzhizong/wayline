import Foundation
import Testing
import WaylineApplication
import WaylineDomain
import WaylineMock
import WaylinePersistence

@MainActor struct ConnectionTests {
    let start = Date(timeIntervalSince1970: 12000)
    func context(_ rules: [PersonalRule] = [], capture: CaptureMode? = .tun, mode: RoutingMode = .rule,
                 listeners: ProxySettings = .init()) -> ConnectionContext {
        ConnectionContext(start: start, capture: capture, mode: mode, profile: "test", revision: UUID(),
                          rules: rules, lan: true, listeners: listeners, primary: .init(.proxy, "Sample", hops: ["A", "B"])) { exit in
            exit == .direct ? .direct : .reject
        }
    }

    @Test func filterByRuleIdentityAndCopyDistinctDestinations() {
        let id = UUID()
        func row(_ host: String?, _ ip: String?, _ rule: UUID?) -> Connection {
            Connection(session: start, started: start, process: .init(), host: host, ip: ip, port: 443,
                       transport: "TCP", inbound: "HTTP", capture: "", domainSource: nil, origin: .personal,
                       rule: "示例规则", ruleID: rule, exit: .direct, revision: UUID(), profile: "test")
        }
        let rows = [row("A.example.org", "192.0.2.12", id), row("a.example.org", nil, UUID()),
                    row(nil, "2001:db8::1", id), row(nil, nil, nil)]
        var filter = ConnectionFilter()
        filter.ruleID = id
        #expect(rows.filter { filter.matches($0) }.map(\.id) == [rows[0].id, rows[2].id])
        filter.transport = "UDP"
        #expect(!filter.matches(rows[0]))
        #expect(Connection.destinationList(rows, field: .domain) == "A.example.org")
        #expect(Connection.destinationList(rows, field: .ip) == "192.0.2.12\n2001:db8::1")
        #expect(Connection.destinationList(rows, field: .address) == "A.example.org:443\n[2001:db8::1]:443")
    }

    @Test func destinationFiltersCombineAcrossHostNamesAndPorts() {
        func row(_ host: String, _ ip: String?, _ port: Int, _ inbound: String = "HTTP", _ transport: String = "TCP") -> Connection {
            Connection(session: start, started: start, process: .init(), host: host, ip: ip, port: port,
                       transport: transport, inbound: inbound, capture: "", domainSource: nil, origin: .configuration,
                       rule: "示例规则", exit: .direct, revision: UUID(), profile: "test")
        }
        let ip = "192.0.2.12"
        let rows = [row("a.example.org", ip, 443), row("b.example.org", ip, 80), row(ip, nil, 443),
                    row("a.example.org", nil, 443), row("b.example.org", ip, 443, "TUN", "UDP")]
        var filter = ConnectionFilter()
        filter.destinationIP = ip
        #expect(rows.count { filter.matches($0) } == 4)
        filter.destinationPort = 443
        #expect(rows.count { filter.matches($0) } == 3)
        filter.inbound = "TUN"
        #expect(rows.filter { filter.matches($0) }.map(\.id) == [rows[4].id])
        filter.transport = "TCP"
        #expect(!rows.contains { filter.matches($0) })
    }

    @Test func refreshPublishesTheSampleTimeEvenWithNoConnections() {
        let store = ConnectionStore()
        store.publish([], at: start)
        #expect(store.sampledAt == start)
        store.publish([], at: start.addingTimeInterval(1))
        #expect(store.sampledAt == start.addingTimeInterval(1))
    }

    @Test func exitRegionStaysWithTheRecordedConnection() throws {
        let store = ConnectionStore(feed: MockConnections())
        func sample(_ country: String) -> ConnectionContext {
            ConnectionContext(start: start, capture: .tun, mode: .global, profile: "fixture", revision: UUID(),
                rules: [], lan: true, primary: .init(.proxy, "示例链路 A", hops: ["香港中转", "出口"],
                    region: .country(country))) { _ in .unknown }
        }
        store.update(sample("US"), at: start)
        let row = try #require(store.active.first { $0.exit.result == .proxy })
        #expect(row.exit.name == "示例链路 A" && row.exit.region == .country("US"))
        store.update(sample("JP"), at: start.addingTimeInterval(1))
        #expect(store.active.first { $0.id == row.id }?.exit.region == .country("US"))
        store.close([row.id], at: start.addingTimeInterval(2))
        #expect(store.recent.first { $0.id == row.id }?.exit.region == .country("US"))
        #expect(Connection.Exit(.proxy, "🇭🇰 香港 01").region == .country("HK"))
        #expect(Connection.Exit(.proxy, "香港中转", region: .unknown).region == nil)
        #expect(Connection.Exit(.proxy, "无地区").region == nil)
        for result in [Connection.Result.direct, .reject, .unknown] {
            #expect(Connection.Exit(result, "日本", region: .country("JP")).region == nil)
        }
    }

    @Test func followDefaultStopsBeforeLaterPersonalRules() throws {
        var follow = PersonalRule()
        follow.ports = "22"
        follow.exit = .unassigned
        var later = follow.copy()
        later.exit = .reject
        for mode in RoutingMode.allCases {
            let store = ConnectionStore(feed: MockConnections())
            store.update(context([follow, later], mode: mode), at: start)
            let hit = try #require(store.active.first { $0.ruleID == follow.id })
            #expect(hit.exit.result == (mode == .global ? .proxy : .direct))
            #expect(hit.origin == .personal)
        }
        follow.enabled = false
        let store = ConnectionStore(feed: MockConnections())
        store.update(context([follow, later]), at: start)
        #expect(store.recent.contains { $0.ruleID == later.id })
    }

    @Test func priorityAndSnapshot() throws {
        var rule = PersonalRule()
        rule.name = "局域网例外"
        rule.addresses = ["192.168.1.0/24"]
        rule.ports = "21-23/80"
        rule.processes = ["ssh"]
        rule.exit = .reject
        for mode in RoutingMode.allCases {
            let store = ConnectionStore(feed: MockConnections())
            store.update(context([rule], mode: mode), at: start)
            let rejected = try #require(store.recent.first { $0.ruleID == rule.id })
            #expect(rejected.port == 22 && rejected.failure != nil)
            #expect(store.active.contains { $0.port == 445 && $0.origin == .preference })
            let row = try #require(store.active.first { $0.process.app == "Telegram" })
            store.update(context(mode: .direct), at: start.addingTimeInterval(2))
            let same = try #require(store.active.first { $0.id == row.id })
            #expect(row.exit == same.exit && row.revision == same.revision)
            #expect(same.downloaded > 0)
        }
    }

    @Test func localOnlyAndFilters() throws {
        let store = ConnectionStore(feed: MockConnections())
        store.update(context(capture: nil), at: start)
        #expect(!store.active.isEmpty)
        #expect(store.active.allSatisfy { $0.inbound != "TUN" && $0.origin != .preference })
        var filter = ConnectionFilter()
        filter.query = "CODE HELPER"
        filter.result = .proxy
        filter.transport = "TCP"
        let matches = store.active.filter { filter.matches($0) }
        #expect(matches.count == 2)
        filter.target = try #require(matches.first).target
        #expect(store.active.filter { filter.matches($0) }.count == 1)
        filter.result = .direct
        #expect(store.active.allSatisfy { !filter.matches($0) })
        filter = ConnectionFilter()
        filter.failedOnly = true
        #expect(store.recent.contains { filter.matches($0) })
    }

    @Test func newConnectionsUseStartTimeAcrossActiveAndRecent() {
        let store = ConnectionStore()
        let since = start.addingTimeInterval(1)
        func connection(_ date: Date, internalFlow: Bool = false) -> Connection {
            Connection(session: start, started: date, process: .init(isCore: internalFlow),
                       host: "example.org", ip: nil, port: 443, transport: "TCP",
                       inbound: internalFlow ? "Inner" : "TUN", capture: "", domainSource: nil,
                       origin: .configuration, rule: "MATCH", exit: .direct, revision: UUID(), profile: "test")
        }
        let old = connection(start), fresh = connection(since)
        let later = connection(since.addingTimeInterval(1)), core = connection(since, internalFlow: true)
        var filter = ConnectionFilter()
        filter.startedSince = since
        // A delayed sample may include a connection already open when the filter was enabled.
        store.publish([old, fresh, later, core], at: since.addingTimeInterval(2))
        #expect(filter.tabCount(store.active) == 2)
        #expect(store.active.filter { filter.matches($0) }.map(\.id) == [fresh.id, later.id])
        filter.query = "example.org"
        filter.result = .proxy
        #expect(!filter.matches(fresh) && filter.matches(fresh, ignoringResult: true))
        #expect(!filter.matches(old, ignoringResult: true))
        filter.result = .direct
        store.publish([later, core], at: since.addingTimeInterval(3))
        #expect(filter.tabCount(store.active) == 1 && filter.tabCount(store.recent) == 1)
        #expect(store.recent.filter { filter.matches($0) }.map(\.id) == [fresh.id])
        filter.hideInternal = false
        #expect(filter.tabCount(store.active) == 2 && filter.matches(core))
        filter.toggleNewOnly()
        #expect(filter.startedSince == nil && filter.query == "example.org" && filter.result == .direct)
        #expect(filter.tabCount(store.recent) == 2 && filter.matches(old))
    }

    @Test func recentPreviewKeepsStableOrderAcrossBothKindsOfClosure() {
        let store = ConnectionStore()
        func flow(_ offset: Double, core: Bool = false) -> Connection {
            Connection(session: start, started: start.addingTimeInterval(offset), process: .init(isCore: core),
                       host: "example.org", ip: nil, port: 443, transport: "TCP", inbound: "HTTP",
                       capture: "", domainSource: nil, origin: .configuration, rule: "MATCH",
                       exit: .direct, revision: UUID(), profile: "test")
        }
        let older = flow(0), stillActive = flow(1), hidden = flow(4, core: true)
        var ended = flow(1), missing = flow(3)
        missing.down = 100
        store.publish([missing, ended, older], at: start.addingTimeInterval(5))
        ended.ended = start.addingTimeInterval(6)
        ended.up = 200
        let now = start.addingTimeInterval(7)
        store.publish([older, ended, hidden, stillActive], at: now)
        #expect(store.active.map(\.id) == [older.id, hidden.id, stillActive.id])
        #expect(store.recent.map(\.id) == [ended.id, missing.id])
        #expect(store.recent.map(\.ended) == [ended.ended, now])
        #expect(store.recent.allSatisfy { $0.up == 0 && $0.down == 0 })
        let expected = store.overviewConnections.sorted { $0.started > $1.started }
        for limit in 0...6 {
            #expect(store.latestConnections(limit: limit).map(\.id) == expected.prefix(limit).map(\.id))
        }
        let current = store.active
        store.publish(current, at: now.addingTimeInterval(1800))
        #expect(store.recent.map(\.id) == [missing.id])
    }

    @Test func closeAndExpire() throws {
        let store = ConnectionStore(feed: MockConnections())
        let config = context()
        store.update(config, at: start)
        let ids = Set(store.active.prefix(2).map(\.id))
        let count = store.active.count
        store.close(ids, at: start)
        store.close(ids, at: start)
        store.update(config, at: start.addingTimeInterval(1))
        #expect(store.active.count == count - 2)
        #expect(store.recent.filter { ids.contains($0.id) }.count == 2)
        store.update(config, at: start.addingTimeInterval(10))
        #expect(store.active.count == count)
        #expect(ids.isDisjoint(with: store.active.map(\.id)))
        store.clear()
        #expect(store.recent.isEmpty)
        store.update(nil, at: start.addingTimeInterval(11))
        #expect(store.active.isEmpty && store.recent.count == count)
        store.update(nil, at: start.addingTimeInterval(1812))
        #expect(store.recent.isEmpty)
    }

    @Test func largeClosureBatchPreservesHistoryPriorityAndActiveTail() {
        let store = ConnectionStore()
        let rows = (0..<503).map { _ in
            Connection(session: start, started: start, process: .init(), host: "example.org", ip: nil,
                       port: 443, transport: "TCP", inbound: "HTTP", capture: "", domainSource: nil,
                       origin: .configuration, rule: "MATCH", exit: .direct, revision: UUID(), profile: "test")
        }
        store.publish(rows, at: start)
        var explicit = rows[501]
        explicit.ended = start
        store.publish([explicit, rows[502]], at: start)
        #expect(store.recent.map(\.id) == [explicit.id] + rows.prefix(499).map(\.id))
        var burst = rows
        for index in 0..<502 { burst[index].ended = start }
        store.publish(burst, at: start)
        #expect(store.recent.map(\.id) == rows.prefix(500).map(\.id))
        #expect(store.active.map(\.id) == [rows[502].id])
    }

    @Test func listenersAndLimits() {
        let store = ConnectionStore(feed: MockConnections())
        var proxy = ProxySettings()
        proxy.mixedPort.enabled = false
        proxy.httpPort.enabled = true
        let http = context(capture: nil, listeners: proxy)
        store.update(http, at: start)
        #expect(!store.active.isEmpty)
        #expect(store.active.allSatisfy { $0.transport == "TCP" && $0.inbound == "HTTP" })
        proxy.httpPort.enabled = false
        let tun = context(listeners: proxy)
        store.update(tun, at: start)
        #expect(store.active.allSatisfy { $0.inbound == "TUN" })
        for i in 1...35 {
            let date = start.addingTimeInterval(Double(i * 10))
            store.close(Set(store.active.map(\.id)), at: date)
            store.update(tun, at: date)
        }
        #expect(store.recent.count == 500)
        #expect(Set(store.recent.map(\.id)).count == 500)
    }

    @Test func bundleAndPatternScope() throws {
        let owner = Connection.Process(name: "App Helper", path: "/A.app/Contents/MacOS/App Helper")
        var rule = PersonalRule()
        rule.bundlePaths = ["/A.app"]
        rule.addresses = ["*.example.org"]
        rule.transport = .tcp
        func matches(_ host: String) -> Bool {
            RuleCoverage.matches(rule, process: owner, hosts: [host], port: 443, transport: "TCP")
        }
        #expect(matches("api.example.org"))
        #expect(!matches("example.org"))
        rule.bundlePaths = nil
        rule.processPatterns = ["/A.app/*/App Helper"]
        #expect(!matches("api.example.org"))
        rule.processPatterns = ["/A.app/*/MacOS/App H?lper"]
        #expect(matches("api.example.org"))
        rule.enabled = false
        #expect(!matches("api.example.org"))
    }

    @Test func connectionSourcesStaySeparateAcrossPortsAndHistory() throws {
        let store = ConnectionStore(feed: MockConnections(preview: true))
        store.update(context(), at: start)
        let lan = store.active.filter { $0.source.kind == .lan }
        let groups = Dictionary(grouping: lan, by: \.sourceKey)
        #expect(groups.count == 2)
        #expect(groups.values.allSatisfy { Set($0.compactMap { $0.source.port }).count == 2 })
        #expect(lan.allSatisfy { $0.process.app == nil && $0.source.ip == $0.sourceLabel })
        let sameTarget = lan.filter { $0.host == "www.example.org" }
        #expect(Set(sameTarget.map(\.sourceLabel)) == ["192.0.2.20", "192.0.2.21"])
        var filter = ConnectionFilter()
        filter.query = "192.0.2.20"
        let matches = store.active.filter { filter.matches($0) }
        #expect(matches.count == 2)
        let row = try #require(matches.first)
        #expect(row.source.ip == filter.query)
        #expect(Connection.destinationList([row], field: .ip) != filter.query)
        store.close([row.id], at: start)
        #expect(store.recent.contains { $0.id == row.id && filter.matches($0) && $0.sourceKey == row.sourceKey })
        filter.query = ""
        filter.sourceKey = row.sourceKey
        #expect(store.active.filter { filter.matches($0) }.count == 1)
        filter.identified = false
        #expect(!filter.matches(row))
    }

    @Test func isolatedReviewData() throws {
        let library = try MockConnections.previewLibrary()
        let catalog = PersonalCatalog(library, document: try PersonalEditor.document(library))
        let store = ConnectionStore(feed: MockConnections(preview: true))
        let config = ConnectionContext(start: start, capture: .tun, mode: .rule, profile: "review",
            revision: library.revision, rules: library.rules, lan: true, primary: .init(.proxy, "默认")) { exit in
                if case .personal(let id) = exit, let node = catalog.byID[id] { return .init(.proxy, node.name) }
                return .reject
            }
        store.update(config, at: start)
        #expect(store.active.count == 36)
        #expect(store.recent.count == 3)
        #expect(Set(store.active.map(\.inbound)) == ["TUN", "HTTP", "SOCKS5", "Inner"])
        #expect(store.active.contains { $0.rule == "TG 专用" && $0.exit.name == "新加坡 02" })
        #expect(store.active.contains { $0.rule == "开发工具" && $0.exit.name == "美国 01" })
        #expect(store.active.contains { $0.rule == "镜像下载" && $0.exit.name == "双跳代理" })
        #expect(store.active.contains { $0.target == "[2001:db8::42]:853" })
        let internalRow = try #require(store.active.first { $0.isInternal })
        var filter = ConnectionFilter()
        #expect(store.overviewConnections.count == 38)
        #expect(!store.overviewConnections.contains { $0.isInternal })
        #expect(filter.tabCount(store.active) == 35)
        #expect(store.active.filter { filter.matches($0) }.count == 35)
        #expect(!filter.matches(internalRow, ignoringResult: true))
        filter.hideInternal = false
        #expect(filter.tabCount(store.active) == 36)
        filter.query = "双跳代理"
        #expect(filter.matches(internalRow))
        filter.query = "美国 01"
        #expect(filter.matches(internalRow))
        filter.query = ""
        filter.origin = .kernel
        filter.sourceKey = internalRow.sourceKey
        filter.inbound = internalRow.inbound
        filter.exit = internalRow.exit.name
        filter.target = internalRow.target
        filter.setHideInternal(true, in: store.active)
        #expect(filter == ConnectionFilter())
        #expect(filter.tabCount([internalRow]) == 0)
        store.close([internalRow.id], at: start)
        let archived = try #require(store.recent.first { $0.id == internalRow.id })
        #expect(filter.tabCount(store.recent) == 3)
        #expect(!filter.matches(archived))
        #expect(!store.overviewConnections.contains { $0.id == archived.id })
        filter.hideInternal = false
        #expect(filter.tabCount(store.recent) == 4)
        #expect(filter.matches(archived) && archived.relayPaths == internalRow.relayPaths)
        #expect(store.recent.contains { $0.rule == "阻止跟踪" && $0.exit == .reject })
    }
}

@Test func relayRegionUsesTheFinalNodeAndRespectsUnknownMetadata() {
    let path = Connection.RelayPath(chain: "香港中转", finalNode: "🇯🇵 东京")
    #expect(path.region == .country("JP"))
    #expect(Connection.RelayPath(chain: "香港中转", finalNode: nil).region == nil)
    #expect(Connection.RelayPath(chain: nil, finalNode: "东京", region: .unknown).region == nil)
}
