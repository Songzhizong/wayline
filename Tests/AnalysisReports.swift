import Foundation
import WaylineDomain
import WaylinePersistence
import WaylineRuntimeAPI

@main struct AnalysisReports {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let end = start.addingTimeInterval(3600)
    static let app = "org.example.app"
    static let node = "Example 01"
    static let ip = "192.0.2.12"
    static let revision = UUID()

    static func event(_ host: String, _ bytes: Int, _ exit: Connection.Exit, at time: Date = start) -> TrafficDelta {
        var row = Connection(session: start, started: time, process: .init(bundleID: app), host: host,
                             ip: ip, port: 443, transport: "TCP", inbound: "HTTP", capture: "",
                             domainSource: nil, origin: .configuration, rule: "", exit: exit, revision: revision, profile: "")
        row.ended = time
        return .init(connection: row, uploaded: bytes / 4, downloaded: bytes - bytes / 4, isNew: true)
    }

    static func reconcile() async throws {
        let history = TrafficHistory(root: nil)
        var settings = TrafficPreferences()
        settings.enabled = true
        settings.websites = true
        try await history.configure(settings, now: start)
        let catalog = try RoutingServices(entries: [
            "alpha": [try RoutingAddress("one.example.org"), try RoutingAddress("two.example.org"), try RoutingAddress("shared.example.org")],
            "beta": [try RoutingAddress("shared.example.org")]
        ])
        let epoch = try await history.begin(now: start)
        let later = start.addingTimeInterval(301)
        let events = [event("one.example.org", 60_000_000, .init(.proxy, node, identity: node)),
                      event("two.example.org", 30_000_000, .direct)]
        try await history.append(.init(recording: revision, sequence: 1, deltas: events, dropped: 0, incomplete: false),
                                 epoch: epoch, catalog: catalog, now: start)
        try await history.flush(now: start)
        let sample = TrafficBatch(recording: revision, sequence: 3, deltas: [
            event("one.example.org", 10_000_000, .unknown, at: later)
        ], dropped: 1, incomplete: true)
        for _ in 0..<2 { try await history.append(sample, epoch: epoch, catalog: catalog, now: later) }
        var query = AnalysisQuery(period: .custom, custom: DateInterval(start: start, end: end))
        for tab in AnalysisTab.allCases {
            query.field = tab.field
            query.detail = tab == .apps ? .target : tab == .services ? .site : .app
            let page = try await history.analysis(query, now: end)
            precondition(page.total == (tab == .exits ? 60_000_000 : 100_000_000))
            precondition(page.proxy == 60_000_000 && page.connections == (tab == .exits ? 1 : 3))
            precondition(page.series.points.reduce(0) { $0 + $1.down + $1.up } == page.total)
            precondition(page.timeline.gaps.count == 1)
            let series = page.series
            precondition(series.step == 300 && series.points.allSatisfy { $0.downloadY == -$0.down })
            precondition(!series.usesBars(width: 144, end: end))
            precondition(series.usesBars(width: 143, end: end))
            let week = DateInterval(start: start, duration: 7 * 86400)
            let merged = AnalysisSeries(page.timeline, range: week)
            precondition(merged.step == 3600 && merged.usesBars(width: 600, end: week.end))
            precondition(merged.points.count == 1 && merged.points[0].up + merged.points[0].down == page.total)
            if tab != .exits {
                precondition(page.series.points.count == 2 && page.series.points.first?.group != page.series.points.last?.group)
            }
            if tab == .services {
                precondition(page.paths == 2 && page.details.first?.key == "example.org" && page.details.first?.bytes == page.total)
            }
        }
        let mixed = [event("shared.example.org", 100, .direct), event(ip, 200, .direct), event("", 300, .unknown)]
        try await history.append(.init(recording: revision, sequence: 4, deltas: mixed, dropped: 0, incomplete: false),
                                 epoch: epoch, catalog: catalog, now: later)
        query.field = .service
        query.selected = ":ambiguous"
        let ambiguous = try await history.analysis(query, now: end)
        precondition(ambiguous.total == 100 && ambiguous.items.rows.reduce(0) { $0 + $1.bytes } == 100_000_600)
        query.field = .ip
        query.selected = ip
        let all = try await history.analysis(query, now: end)
        precondition(all.total == 100_000_600)
        query.filter(.target, ip)
        let literals = try await history.analysis(query, now: end)
        precondition(literals.total == 500)
        query.field = .host
        query.selected = nil
        let domains = try await history.analysis(query, now: end)
        precondition(domains.items.rows.isEmpty && domains.total == 0)
        try await history.clear(.websites, now: end)
        settings.websites = false
        try await history.configure(settings, now: end)
        let next = try await history.begin(now: end)
        try await history.append(.init(recording: revision, sequence: 1, deltas: mixed, dropped: 0, incomplete: false),
                                 epoch: next, catalog: catalog, now: end)
        query.filters = [:]
        for field in [TrafficDimension.site, .ip, .host] {
            query.field = field
            let page = try await history.analysis(query, now: end)
            precondition(page.items.rows.isEmpty && page.selected == nil && page.total == 0)
        }
        query.field = .total
        let overview = try await history.analysis(query, now: end)
        precondition(overview.total == 100_001_200 && overview.targets.identifiedCount == 0)
        print("Reconciliation, gaps, service attribution, IP scope and privacy passed")
    }

    static func timeRanges() {
        let now = start.addingTimeInterval(1234)
        let hours: [TimeInterval] = [1, 3, 6, 12, 24, 72, 168, 336, 672]
        var query = AnalysisQuery()
        precondition(query.interval(now).duration == 6 * 3600)
        precondition(AnalysisPeriod.allCases.count == hours.count + 1 && AnalysisPeriod.allCases.last == .custom)
        for (period, duration) in zip(AnalysisPeriod.allCases, hours) {
            query.period = period
            let range = query.interval(now)
            precondition(range.end == now && range.duration == duration * 3600)
            precondition(query.interval(now.addingTimeInterval(30)).start == range.start.addingTimeInterval(30))
        }
        query.custom = DateInterval(start: start, end: end)
        query.period = .custom
        query.zoom = DateInterval(start: start, duration: 300)
        precondition(query.interval(now) == query.zoom)
        query.zoom = nil
        precondition(query.interval(now) == query.custom)
        print("Rolling periods, default, zoom and custom range passed")
    }

    static func main() async throws {
        timeRanges()
        try await reconcile()
        let history = TrafficHistory(root: nil)
        var settings = TrafficPreferences()
        settings.enabled = true
        settings.websites = true
        try await history.configure(settings, now: start)
        let epoch = try await history.begin(now: start)
        let catalog = RoutingServices()
        var query = AnalysisQuery(period: .custom, custom: DateInterval(start: start, end: end))
        let large = CommandLine.arguments.contains("--large")
        let count = large ? 3000 : 100
        let proxy = Connection.Exit(.proxy, node, identity: node)
        // Repeat the same 100,000 hosts to measure the effect of aggregation on 3M inputs.
        for batch in 0..<count {
            let events = (0..<1000).map { index in
                event("s\((batch % 100) * 1000 + index).example.org", 4000, large && index.isMultiple(of: 2) ? proxy : .direct)
            }
            try await history.append(.init(recording: revision, sequence: UInt64(batch + 1), deltas: events, dropped: 0, incomplete: false),
                                     epoch: epoch, catalog: catalog, now: start)
        }
        try await history.finish(now: end)
        for field in [TrafficDimension.total, .app, .site, .service, .path] {
            query.field = field
            query.detail = field == .app ? .target : field == .service ? .site : .app
            let clock = ContinuousClock.now
            let page = try await history.analysis(query, now: end)
            print(field, page.total, clock.duration(to: .now))
            let proxyBytes = large ? count * 2_000_000 : 0
            precondition(page.proxy == proxyBytes && page.total == (field == .path ? proxyBytes : count * 4_000_000))
            if field == .site { precondition(page.items.rows.first?.key == "example.org") }
        }
        query.field = .host
        query.filter(.app, app)
        query.selected = "s99999.example.org"
        let clock = ContinuousClock.now
        let deepLink = try await history.analysis(query, now: end)
        precondition(deepLink.items.identifiedCount == 100_000 && deepLink.items.rows.count == 100)
        precondition(deepLink.total == count * 40)
        print("host from app", deepLink.total, clock.duration(to: .now))
    }
}
