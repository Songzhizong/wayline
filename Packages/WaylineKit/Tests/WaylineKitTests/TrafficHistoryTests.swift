import Foundation
import Testing
import WaylineDomain
import WaylinePersistence
import WaylineRuntimeAPI

private let hour = Date(timeIntervalSince1970: 1_800_000_000)
private let catalog = RoutingServices()
private let device = UUID()
private func event(_ i: Int, at time: Date = hour, host: String = "login.example.org",
                   isNew: Bool = true, exit: Connection.Exit = .direct) -> TrafficDelta {
    var row = Connection(session: hour, started: time, process: .init(bundleID: "org.example.app"),
                         host: host, ip: "192.0.2.12", port: 443, transport: "TCP", inbound: "HTTP",
                         capture: "", domainSource: nil, origin: .personal, rule: host,
                         exit: exit, revision: device, profile: "")
    row.ended = time
    return TrafficDelta(connection: row, uploaded: i, downloaded: i * 2, isNew: isNew)
}

private func settings(details: Bool = false) -> TrafficPreferences {
    var p = TrafficPreferences()
    p.enabled = true
    p.websites = details
    return p
}

@Test func trafficClientAttributionAndRetention() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let history = TrafficHistory(root: dir)
    let end = hour.addingTimeInterval(3600)
    try await history.configure(settings(), now: hour)
    let epoch = try await history.begin(now: hour)
    func client(_ source: Connection.Source, _ bytes: Int) -> TrafficDelta {
        var row = Connection(session: hour, started: hour, process: .init(), host: "login.example.org",
                             ip: "192.0.2.80", port: 443, transport: "TCP", inbound: "HTTP", capture: "",
                             domainSource: nil, origin: .personal, rule: "", exit: .init(.proxy, "Example", identity: "example"),
                             revision: device, profile: "", source: source)
        row.ended = hour
        return .init(connection: row, uploaded: bytes, downloaded: 0, isNew: true)
    }
    let deltas = [event(100), client(.init(.unknown, ip: "192.0.2.99"), 7), client(.init(.local, ip: "192.0.2.1"), 8),
                  client(.init(.lan, ip: "192.0.2.12", port: 12345), 20), client(.init(.lan, ip: "192.0.2.12", port: 54321), 11),
                  client(.init(.lan, ip: "2001:db8::12"), 9)]
    try await history.append(.init(recording: UUID(), sequence: 1, deltas: deltas, dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: hour)
    let pending = try await history.report(from: hour, to: end, by: .app, limit: 1)
    #expect(pending.rows.first?.key == "org.example.app")
    #expect(pending.identifiedCount == 3 && pending.lanCount == 2)
    try await history.finish(now: hour)
    let restored = TrafficHistory(root: dir)
    _ = try await restored.load(now: hour)
    let sources = try await restored.report(from: hour, to: end, by: .app)
    #expect(sources.rows.map(\.key) == ["org.example.app", "lan:192.0.2.12", "", "lan:2001:db8::12"])
    #expect(sources.lanCount == 2 && sources.rows[1].uploaded == 31 && sources.rows[1].connections == 2)
    let filters: [TrafficDimension: Set<String>] = [.app: ["lan:192.0.2.12", "lan:2001:db8::12"]]
    let selected = try await restored.report(from: hour, to: end, by: .app, selections: filters, includeProxy: true)
    #expect(selected.rows.map(\.proxyBytes) == [31, 9])
    let count = try await restored.report(from: hour, to: end, by: .app, selections: filters, countOnly: true)
    #expect(count.identifiedCount == 2 && count.lanCount == 2)
    #expect(try await restored.report(from: hour, to: end, by: .target).identifiedCount == 0)
    try await restored.clear(.websites, now: hour)
    #expect(try await restored.report(from: hour, to: end, by: .app).rows == sources.rows)
    try await restored.clear(.all, now: hour)
    #expect(try await restored.report(from: hour, to: end, by: .app).rows.isEmpty)
}

@Test func trafficPrivacyAndRecovery() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let history = TrafficHistory(root: dir)
    let initial = try await history.load(now: hour)
    #expect(!initial.preferences.enabled && !initial.preferences.websites)
    #expect(!FileManager.default.fileExists(atPath: dir.path))
    try await history.configure(settings(), now: hour)
    let first = try await history.begin(now: hour)
    let batch = TrafficBatch(recording: UUID(), sequence: 1, deltas: [event(42)], dropped: 0, incomplete: false)
    let end = hour.addingTimeInterval(3600)
    try await history.append(batch, epoch: first, catalog: catalog, now: hour)
    try await history.append(batch, epoch: first, catalog: catalog, now: hour)
    let pending = try await history.report(from: hour, to: end)
    #expect(pending.rows.first?.connections == 1)
    #expect(try await history.report(from: hour, to: end, by: .host).rows.first?.key == "")
    try await history.flush(now: hour)
    #expect(try await history.report(from: hour, to: end).rows == pending.rows)
    func checkFiles() throws {
        let folder = dir.appending(path: "NetworkHistory")
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o600)
            let data = try Data(contentsOf: url)
            #expect(data.range(of: Data("login.example.org".utf8)) == nil)
            #expect(data.range(of: Data("192.0.2.12".utf8)) == nil)
        }
    }
    try checkFiles()
    try await history.configure(settings(details: true), now: hour)
    let second = try await history.begin(now: hour)
    try await history.append(batch, epoch: second, catalog: catalog, now: hour)
    try await history.flush(now: hour)
    #expect(try await history.report(from: hour, to: end, matching: [.host: "login.example.org"]).rows.first?.uploaded == 42)
    try await history.clear(.websites, now: hour)
    try await history.append(batch, epoch: second, catalog: catalog, now: hour)
    try checkFiles()
    let restored = TrafficHistory(root: dir)
    #expect(try await restored.load(now: hour).preferences.websites)
    let apps = try await restored.report(from: hour, to: end, by: .app)
    #expect(apps.rows.first?.connections == 2 && apps.rows.first?.uploaded == 84)
    try await restored.clear(.all, now: hour)
    #expect(try await restored.report(from: hour, to: end).rows.isEmpty)
}

@Test func trafficCompactionGapsAndClearing() async throws {
    let history = TrafficHistory(root: nil)
    let window = UUID()
    let end = hour.addingTimeInterval(3600)
    try await history.configure(settings(details: true), now: hour)
    let token = try await history.begin(now: hour)
    let services = try RoutingServices(entries: ["alpha": [RoutingAddress("+.example.org")]])
    for i in [1,3] {
        let time = hour.addingTimeInterval(Double(i) * 300)
        let sample = TrafficBatch(recording: window, sequence: UInt64(i), deltas: [event(i, at: time, isNew: i == 1)], dropped: 0, incomplete: false)
        try await history.append(sample, epoch: token, catalog: services, now: time)
    }
    let early = try await history.report(from: hour, to: end, by: .service, matching: [.app:"org.example.app"])
    #expect(early.rows.first?.key == "alpha" && early.gaps.count == 1)
    #expect(early.rows.first?.connections == 1 && early.rows.first?.uploaded == 4)
    #expect(try await history.report(from: hour, to: hour.addingTimeInterval(600)).rows.first?.uploaded == 1)
    let later = hour.addingTimeInterval(8 * 86400)
    _ = try await history.load(now: later)
    let compacted = try await history.report(from: hour, to: end, by: .service)
    #expect(compacted.resolution == 3600 && compacted.rows == early.rows)
    let late = try await history.report(from: hour, to: end, by: .service, matching: [.app:"org.example.app"])
    #expect(late.rows == early.rows)
    try await history.rebuild()
    #expect(try await history.report(from: hour, to: end, by: .service).rows == early.rows)
    let next = TrafficBatch(recording: window, sequence: 4, deltas: [event(6, at: later)], dropped: 0, incomplete: false)
    try await history.append(next, epoch: token, catalog: services, now: later)
    try await history.clear(.today, now: later)
    try await history.append(next, epoch: token, catalog: services, now: later)
    #expect(try await history.report(from: hour, to: later.addingTimeInterval(3600)).rows.first?.uploaded == 4)
    _ = try await history.load(now: hour.addingTimeInterval(31 * 86400))
    #expect(try await history.report(from: hour, to: end).rows.isEmpty)
}

@Test func trafficHundredThousandReplay() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let history = TrafficHistory(root: dir)
    try await history.configure(settings(details: true), now: hour)
    let epoch = try await history.begin(now: hour)
    let id = UUID()
    for i in 0..<100 {
        let now = hour.addingTimeInterval(Double(i))
        let events = (0..<1000).map { event(4096, at: now, host: "s\(i * 1000 + $0).example.org") }
        try await history.append(TrafficBatch(recording: id, sequence: UInt64(i+1), deltas: events, dropped: 0, incomplete: false),
                                 epoch: epoch, catalog: catalog, now: now)
    }
    try await history.finish(now: hour.addingTimeInterval(101))
    let report = try await history.report(from: hour, to: hour.addingTimeInterval(3600))
    #expect(report.rows.first?.uploaded == 409_600_000 && report.rows.first?.downloaded == 819_200_000)
    #expect(report.rows.first?.connections == 100_000)
    let targets = try await history.report(from: hour, to: hour.addingTimeInterval(3600), by: .target, limit: 3)
    #expect(targets.rows.count == 3 && targets.identifiedCount == 100_000)
    let timeline = try await history.report(from: hour, to: hour.addingTimeInterval(3600), by: .timeline)
    #expect(timeline.rows.map(\.connections) == [100_000])
    let bytes = try await history.usage().bytes
    #expect(bytes > 0)
}

@Test func trafficWindowRotationRetentionAndRecovery() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let end = hour.addingTimeInterval(3600)
    let later = hour.addingTimeInterval(2 * 86400)
    let id = UUID()
    let services = try RoutingServices(entries: ["alpha": [RoutingAddress("+.example.org")],
                                                 "beta": [RoutingAddress("login.example.org")]])
    do {
        let history = TrafficHistory(root: root)
        try await history.configure(settings(), now: hour)
        let token = try await history.begin(now: hour)
        let a = TrafficBatch(recording: id, sequence: 1, deltas: [event(10)], dropped: 0, incomplete: false)
        try await history.append(a, epoch: token, catalog: services, now: hour)
        let b = TrafficBatch(recording: id, sequence: 2, deltas: [], dropped: 0, incomplete: false)
        try await history.append(b, epoch: token, catalog: services, now: hour.addingTimeInterval(60))
        let c = TrafficBatch(recording: id, sequence: 3, deltas: [event(20)], dropped: 0, incomplete: false)
        try await history.append(c, epoch: token, catalog: services, now: hour.addingTimeInterval(61))
        let live = try await history.report(from: hour, to: end, by: .service)
        #expect(live.rows.first?.key == ":ambiguous" && live.rows.first?.uploaded == 30)
        // Simulate a process disappearing before its second minute is committed.
    }
    let recovered = TrafficHistory(root: root)
    let usage = try await recovered.load(now: end)
    #expect(usage.preferences.enabled && usage.hasGaps)
    let report = try await recovered.report(from: hour, to: end)
    #expect(report.rows.first?.uploaded == 10 && report.partial)
    var shorter = TrafficPreferences()
    shorter.days = 1
    try await recovered.configure(shorter, now: later)
    #expect(try await recovered.report(from: hour, to: end).rows.isEmpty)
    #expect(try await recovered.usage().preferences == shorter)
}

@Test func trafficCorruptDatabaseIsNotReplaced() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appending(path: "NetworkHistory")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appending(path: "traffic.sqlite")
    let invalid = Data("invalid database".utf8)
    try invalid.write(to: url)
    let history = TrafficHistory(root: root)
    await #expect(throws: (any Error).self) { try await history.load() }
    #expect(try Data(contentsOf: url) == invalid)
}

@Test func trafficSelectionAndProxyShare() async throws {
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(details: true), now: hour)
    let epoch = try await history.begin(now: hour)
    let id = UUID()
    let proxy = event(1, exit: .init(.proxy, "示例节点 01")).connection
    let first = TrafficDelta(connection: proxy, uploaded: 10, downloaded: 40, isNew: true)
    try await history.append(.init(recording: id, sequence: 1, deltas: [first], dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: hour)
    try await history.flush(now: hour)
    let more = [event(5), event(20, host: "example.org"), event(9, host: "other.example.org")]
    try await history.append(.init(recording: id, sequence: 2, deltas: more, dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: hour)
    let end = hour.addingTimeInterval(3600)
    var filters: [TrafficDimension: Set<String>] = [.target: ["login.example.org", "example.org"], .app: ["org.example.app"]]
    let all = try await history.report(from: hour, to: end, by: .app, selections: filters, includeProxy: true)
    #expect(all.rows.first?.connections == 3)
    #expect(all.rows.first?.proxyBytes == 50)
    #expect(all.rows.first?.uploaded == 35)
    let paths = try await history.report(from: hour, to: end, by: .path, selections: filters)
    #expect(Set(paths.rows.map(\.key)) == [":代理", ":直连"])
    filters[.result] = [Connection.Result.direct.rawValue]
    let direct = try await history.report(from: hour, to: end, by: .target, selections: filters, includeProxy: true, limit: 1)
    #expect(direct.identifiedCount == 2 && direct.rows.first?.proxyBytes == 0)
    filters[.app] = []
    #expect(try await history.report(from: hour, to: end, by: .target, selections: filters).rows.isEmpty)
}

@Test func trafficWebsiteDimensionsAndPrivacy() async throws {
    let suffixes = RuleDomainScopes(list: "org\nco.uk\ngithub.io\n*.ck\n!www.ck")
    #expect(suffixes.site("api.login.example.co.uk") == "example.co.uk")
    #expect(suffixes.site("api.example.github.io") == "example.github.io")
    #expect(suffixes.site("api.www.ck") == "www.ck")
    #expect(suffixes.site("192.0.2.12") == "192.0.2.12")
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(details: true), now: hour)
    let epoch = try await history.begin(now: hour)
    let end = hour.addingTimeInterval(3600)
    let events = [event(20, host: "example.org"), event(10, host: "example.net"), event(1, host: "example.net")]
    try await history.append(.init(recording: UUID(), sequence: 1, deltas: events, dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: hour)
    let list = try await history.report(from: hour, to: end, by: .site, selections: [.app: ["org.example.app"]],
                                        search: "EXAMPLE", orderBy: .starts, identifiedOnly: true, limit: 1)
    #expect(list.identifiedCount == 2 && list.rows.first?.key == "example.net")
    let apps = try await history.report(from: hour, to: end, by: .app, selections: [.site: ["example.net"], .ip: ["192.0.2.12"]])
    #expect(apps.rows.first?.connections == 2 && apps.rows.first?.uploaded == 11)
    try await history.clear(.websites, now: hour)
    #expect(try await history.report(from: hour, to: end, by: .site, selections: [:], identifiedOnly: true).rows.isEmpty)
    #expect(try await history.report(from: hour, to: end).rows.first?.uploaded == 31)
}

@Test func trafficSourcesKeepDistinctPaths() async throws {
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(), now: hour)
    let epoch = try await history.begin(now: hour)
    let source = UUID().uuidString
    let personal = "personal:" + UUID().uuidString
    let ids = [source + ":1", source + ":2", personal, "unresolved"]
    var deltas = ids.map { event(10, exit: .init(.proxy, "示例节点 01", identity: $0)) }
    deltas.append(event(100))
    try await history.append(.init(recording: UUID(), sequence: 1, deltas: deltas, dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: hour)
    let end = hour.addingTimeInterval(3600)
    let owners = try await history.report(from: hour, to: end, by: .owner, selections: [.result: ["代理"]])
    #expect(Set(owners.rows.map(\.key)) == [source, personal, ""])
    #expect(owners.rows.first?.downloaded == 40)
    let paths = try await history.report(from: hour, to: end, by: .path, selections: [.owner: [source], .result: ["代理"]])
    #expect(Set(paths.rows.map(\.key)) == Set(ids.prefix(2)))
    #expect(paths.rows.reduce(0) { $0 + $1.downloaded } == owners.rows.first?.downloaded)
}

@Test func trafficSiteScopeRespectsNestedAndPrivateSuffixes() {
    let scopes = RuleDomainScopes(list: "org\nco.uk\ncloud.example.org\ngithub.io\n*.ck\n!www.ck")
    #expect(scopes.coversSubdomains("example.co.uk"))
    #expect(scopes.coversSubdomains("example.github.io"))
    #expect(!scopes.coversSubdomains("github.io"))
    #expect(!scopes.coversSubdomains("example.org"))
    #expect(scopes.site("one.cloud.example.org") == "one.cloud.example.org")
    #expect(scopes.site("two.cloud.example.org") == "two.cloud.example.org")
    #expect(scopes.domainSite("192.0.2.12") == nil)
    #expect(scopes.domainSite("2001:db8::1") == nil)
    #expect(scopes.site("a.www.ck") == "www.ck")
}

@Test func trafficLiveBucketAndCancelledRead() async throws {
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(details: true), now: hour)
    let epoch = try await history.begin(now: hour)
    let now = hour.addingTimeInterval(0.25)
    try await history.append(.init(recording: UUID(), sequence: 1, deltas: [event(10)], dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: now)
    let page = try await history.report(from: hour, to: now, now: now)
    #expect(page.rows.first?.uploaded == 10)
    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await history.report(from: hour, to: now, now: now)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    try await history.flush(now: now)
    #expect(try await history.report(from: hour, to: now, now: now).rows == page.rows)
}

@Test func trafficWholeHoursBetweenPartialEdges() async throws {
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(details: true), now: hour)
    let epoch = try await history.begin(now: hour)
    let id = UUID()
    let end = hour.addingTimeInterval(7500)
    let start = hour.addingTimeInterval(300)
    let deltas = [event(100, at: hour), event(1, at: start), event(2, at: hour.addingTimeInterval(3600)),
                  event(3, at: hour.addingTimeInterval(6900), host: "other.example.org"),
                  event(4, at: hour.addingTimeInterval(7200)), event(200, at: end)]
    try await history.append(.init(recording: id, sequence: 1, deltas: deltas, dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: end)
    let pending = [event(5, at: hour.addingTimeInterval(4200)), event(6, at: start, host: "third.example.org")]
    try await history.append(.init(recording: id, sequence: 2, deltas: pending, dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: end)
    for _ in 0..<2 {
        await history.releaseReportCache()
        for field in [TrafficDimension.total, .app, .service, .outlet, .result] {
            let report = try await history.report(from: start, to: end, by: field, now: end)
            let joint = try await history.report(from: start, to: end, by: field, selections: [.inbound: ["HTTP"]], now: end)
            #expect(report.rows == joint.rows)
            #expect(report.rows.first?.uploaded == 21 && report.rows.first?.connections == 6)
        }
        let count = try await history.report(from: start, to: end, by: .target, selections: [:], countOnly: true, now: end)
        #expect(count.rows.isEmpty && count.identifiedCount == 3)
        let subset = try await history.report(from: start, to: end, by: .target, selections: [.app: ["org.example.app"]],
                                              search: "other", countOnly: true, now: end)
        #expect(subset.identifiedCount == 1)
        try await history.flush(now: end)
    }
}

@Test func trafficShortConnectionBucketAttribution() async throws {
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(details: true), now: hour)
    let epoch = try await history.begin(now: hour)
    let end = hour.addingTimeInterval(600)
    func flow(ended: TimeInterval, bytes: Int) -> TrafficDelta {
        var row = event(0).connection
        row.failure = "example"
        row.ended = hour.addingTimeInterval(ended)
        return TrafficDelta(connection: row, uploaded: bytes, downloaded: 0, isNew: true)
    }
    let deltas = [flow(ended: 299, bytes: 5), flow(ended: 300, bytes: 7), event(0, at: hour)]
    try await history.append(.init(recording: UUID(), sequence: 1, deltas: deltas, dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: end)
    for _ in 0..<2 {
        let rows = try await history.report(from: hour, to: end, by: .timeline, now: end).rows
        #expect(rows.map(\.connections) == [3, 0])
        #expect(rows.map(\.uploaded) == [5, 7])
        #expect(rows.map(\.failures) == [1, 1])
        #expect(rows.map(\.last) == [hour.addingTimeInterval(299), hour.addingTimeInterval(300)])
        await history.releaseReportCache()
        try await history.flush(now: end)
    }
}

@Test func trafficAdjacentUpdatesKeepKeysAndRollbackOnOverflow() async throws {
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(details: true), now: hour)
    let epoch = try await history.begin(now: hour)
    let id = UUID()
    let row = event(1).connection
    let large = TrafficDelta(connection: row, uploaded: Int.max, downloaded: 0, isNew: false)
    let failed = TrafficBatch(recording: id, sequence: 1, deltas: [event(4, host: "other.example.org"), large, event(1)],
                              dropped: 0, incomplete: false)
    await #expect(throws: (any Error).self) {
        try await history.append(failed, epoch: epoch, catalog: catalog, now: hour)
    }
    let deltas = [event(1), event(2), event(3, host: "other.example.org"), event(4, isNew: false)]
    try await history.append(.init(recording: id, sequence: 1, deltas: deltas, dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: hour)
    let report = try await history.report(from: hour, to: hour.addingTimeInterval(300), by: .target)
    #expect(report.gaps.isEmpty)
    #expect(report.rows.map(\.uploaded) == [7, 3])
    #expect(report.rows.map(\.connections) == [2, 1])
}

@Test func trafficExpiredTargetsLeaveDiskWhenPaused() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let history = TrafficHistory(root: root)
    try await history.configure(settings(details: true), now: hour)
    let epoch = try await history.begin(now: hour)
    try await history.append(.init(recording: UUID(), sequence: 1, deltas: [event(12)], dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: hour)
    var paused = TrafficPreferences()
    paused.days = 1
    try await history.configure(paused, now: hour)
    let folder = root.appending(path: "NetworkHistory")
    let needle = Data("login.example.org".utf8)
    #expect(try Data(contentsOf: folder.appending(path: "traffic.sqlite")).range(of: needle) != nil)
    let expired = try await history.load(now: hour.addingTimeInterval(25 * 3600))
    #expect(expired.earliest == nil)
    for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
        #expect(try Data(contentsOf: file).range(of: needle) == nil)
    }
}

@Test func trafficGapsSpanDroppedBatchesAndInterruptedTail() async throws {
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(), now: hour)
    let epoch = try await history.begin(now: hour)
    let id = UUID()
    for (sequence, time) in [(1, 1), (4, 305)] {
        try await history.append(.init(recording: id, sequence: UInt64(sequence), deltas: [], dropped: 0, incomplete: false),
                                 epoch: epoch, catalog: catalog, now: hour.addingTimeInterval(Double(time)))
    }
    let end = hour.addingTimeInterval(650)
    try await history.finish(now: end, incomplete: true)
    _ = try await history.begin(now: end)
    let report = try await history.report(from: hour, to: end, now: end)
    #expect(report.gaps == [DateInterval(start: hour.addingTimeInterval(1), duration: 304),
                            DateInterval(start: hour.addingTimeInterval(305), duration: 345)])
}

@Test func trafficHistoricalIntervalReflectsStoredPrecision() async throws {
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(), now: hour)
    let epoch = try await history.begin(now: hour)
    try await history.append(.init(recording: UUID(), sequence: 1, deltas: [event(12)], dropped: 0, incomplete: false),
                             epoch: epoch, catalog: catalog, now: hour)
    let a = hour.addingTimeInterval(60)
    #expect(try await history.historicalInterval(from: a, to: a.addingTimeInterval(300)).range == nil)
    let interval = try await history.historicalInterval(from: a, to: a.addingTimeInterval(600))
    #expect(interval.range == DateInterval(start: hour.addingTimeInterval(300), duration: 300))
    _ = try await history.load(now: hour.addingTimeInterval(8 * 86400))
    let coarse = try await history.historicalInterval(from: a, to: a.addingTimeInterval(600))
    #expect(coarse.step == 3600 && coarse.range == nil)
}

@Test func trafficClearPreservesBothSidesOfConfirmedDay() async throws {
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(), now: hour)
    let day = DateInterval(start: hour, duration: 86400)
    let begin = day.start.addingTimeInterval(-60)
    let end = day.end.addingTimeInterval(60)
    _ = try await history.begin(now: begin)
    try await history.finish(now: end, incomplete: true)
    try await history.clear(.today, now: end, confirmedDay: day)
    let report = try await history.report(from: begin, to: end, now: end)
    #expect(report.gaps == [DateInterval(start: begin, end: day.start), DateInterval(start: day.end, end: end)])
}

@Test func trafficTimelineMergesPendingAndCommittedBuckets() async throws {
    let history = TrafficHistory(root: nil)
    try await history.configure(settings(details: true), now: hour)
    let epoch = try await history.begin(now: hour)
    let token = UUID()
    let now = hour.addingTimeInterval(620)
    let selected = "login.example.org"
    for sequence in 1...2 {
        let batch = [event(sequence), event(20, host: "other.example.org"),
                     event(3, at: hour.addingTimeInterval(300))]
        try await history.append(.init(recording: token, sequence: UInt64(sequence), deltas: batch,
                                       dropped: 0, incomplete: false), epoch: epoch, catalog: catalog, now: now)
        if sequence == 1 { try await history.flush(now: now) }
    }
    let report = try await history.report(from: hour, to: now, by: .timeline, matching: [.host: selected], now: now)
    #expect(report.rows.map(\.uploaded) == [3, 6])
    #expect(report.rows.map(\.downloaded) == [6, 12])
    #expect(report.rows.map(\.connections) == [2, 2])
    try await history.flush(now: now)
    let saved = try await history.report(from: hour, to: now, by: .timeline, matching: [.host: selected], now: now)
    #expect(saved.rows == report.rows)
}
