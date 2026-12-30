import Foundation
import WaylineDomain
import WaylinePersistence

func analysisText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "Analysis", comment: "")
}

enum AnalysisPeriod: String, CaseIterable {
    case hour = "最近 1 小时", today = "今天", yesterday = "昨天", week = "最近 7 天", month = "最近 30 天"
    case thisWeek = "本周", thisMonth = "本月", custom = "自定义范围"

    func interval(now: Date, custom: DateInterval) -> DateInterval {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        func daysAgo(_ days: Int) -> Date { calendar.date(byAdding: .day, value: -days, to: today)! }
        switch self {
        case .hour: return DateInterval(start: now.addingTimeInterval(-3600), end: now)
        case .today: return DateInterval(start: today, end: now)
        case .yesterday: return DateInterval(start: daysAgo(1), end: today)
        case .week, .month: return DateInterval(start: daysAgo(self == .week ? 6 : 29), end: now)
        case .thisWeek, .thisMonth:
            return DateInterval(start: calendar.dateInterval(of: self == .thisWeek ? .weekOfYear : .month, for: now)!.start, end: now)
        case .custom: return custom
        }
    }
}

extension TrafficSummary {
    var bytes: Int { uploaded + downloaded }
}

typealias AnalysisFilters = [TrafficDimension: Set<String>]

enum AnalysisTab: String, CaseIterable {
    case overview = "总览", apps = "应用", websites = "网站", services = "服务", exits = "出口"

    var field: TrafficDimension {
        switch self {
        case .overview: .total
        case .apps: .app
        case .websites: .site
        case .services: .service
        case .exits: .path
        }
    }
}

extension TrafficDimension {
    var tab: AnalysisTab {
        switch self {
        case .app: .apps
        case .service: .services
        case .owner, .path: .exits
        case .site, .host, .ip, .target, .subdomain: .websites
        default: .overview
        }
    }
}

struct AnalysisQuery: Hashable {
    var field = TrafficDimension.total
    var period = AnalysisPeriod.today
    var custom = DateInterval(start: Date.now.addingTimeInterval(-3600), end: .now)
    var zoom: DateInterval?
    var filters = AnalysisFilters()
    var selected: String?
    var detail = TrafficDimension.target
    var limit = 100
    var siteSearch = ""
    var siteOrder = TrafficOrder.total
    var siteLimit = 100

    var tab: AnalysisTab { field.tab }

    func interval(_ now: Date) -> DateInterval {
        zoom ?? period.interval(now: now, custom: custom)
    }

    mutating func filter(_ dimension: TrafficDimension, _ value: String) {
        filters[dimension] = [value]
        limit = 100
    }
}

struct AnalysisSeries: Sendable {
    struct Point: Sendable {
        let time: Date
        var down, up: Int
        let group: Int
        var uploadGroup: Int { -group }
        var downloadY: Int { -down }
    }

    let step: TimeInterval
    let start: Date
    let points: [Point]

    func usesBars(width: Double, end: Date) -> Bool {
        width * step < 12 * end.timeIntervalSince(start)
    }

    init(_ report: TrafficReport, range: DateInterval) {
        let base = Double(report.resolution)
        start = Date(timeIntervalSince1970: ceil(range.start.timeIntervalSince1970 / base) * base)
        // Keep up to a week of hourly slots legible. Sum whole buckets, including partial edges.
        let widths: [Double] = [300, 900, 1800, 3600, 10800, 21600, 43200, 86400]
        step = widths.first { $0 >= base && range.duration <= $0 * 168 } ?? 86400
        var values = [Point]()
        var group = 0
        var gaps = report.gaps[...]
        for row in report.rows {
            guard let seconds = Double(row.key) else { continue }
            let offset = floor((seconds - start.timeIntervalSince1970) / step) * step
            let date = start.addingTimeInterval(offset)
            if let last = values.last, last.time == date {
                values[values.count - 1].down += row.downloaded
                values[values.count - 1].up += row.uploaded
            } else {
                let previous = values.last?.time ?? .distantPast
                while let gap = gaps.first, gap.end <= previous { gaps.removeFirst() }
                if date.timeIntervalSince(previous) > step || (gaps.first?.start ?? .distantFuture) < date.addingTimeInterval(step) {
                    group += 1
                }
                values.append(.init(time: date, down: row.downloaded, up: row.uploaded, group: group))
            }
        }
        points = values
    }
}

struct AnalysisSnapshot: Sendable {
    let series: AnalysisSeries
    let range: DateInterval
    let items, apps, targets, timeline: TrafficReport
    let selected: TrafficSummary?
    let results, services, outlets, details, inbounds: [TrafficSummary]
    let paths: Int

    var total: Int { results.reduce(0) { $0 + $1.bytes } }
    var connections: Int { results.reduce(0) { $0 + $1.connections } }
    var failures: Int { results.reduce(0) { $0 + $1.failures } }
    var proxy: Int { results.first { $0.key == Connection.Result.proxy.rawValue }?.bytes ?? 0 }
}

extension TrafficHistory {
    // One actor turn keeps the chart, rankings and totals on the same side of a flush.
    func analysis(_ query: AnalysisQuery, now: Date = .now) throws -> AnalysisSnapshot {
        let range = query.interval(now)
        var filters = query.filters
        let page = query.tab
        if page == .exits {
            let proxy: Set<String> = [Connection.Result.proxy.rawValue]
            filters[.result] = filters[.result]?.intersection(proxy) ?? proxy
        }
        func read(_ dimension: TrafficDimension, limit: Int = 100, proxy: Bool = false, list: Bool = false, countOnly: Bool = false) throws -> TrafficReport {
            try report(from: range.start, to: range.end, by: dimension, selections: filters,
                       includeProxy: proxy, search: list ? query.siteSearch : "", orderBy: list ? query.siteOrder : .total,
                       identifiedOnly: dimension.tab == .websites && dimension != .target, countOnly: countOnly, limit: limit, now: now)
        }
        let items = try read(page == .overview ? .app : query.field,
                             limit: page == .overview ? 5 : page == .websites ? query.siteLimit : Int.max,
                             proxy: page != .overview, list: page == .websites)
        var selected: TrafficSummary?
        if page != .overview {
            if let key = query.selected {
                selected = items.rows.first { $0.key == key }
                // A deep link can point past the first page of the website ranking.
                if selected == nil, page == .websites, query.siteSearch.isEmpty, filters[query.field]?.contains(key) != false {
                    filters[query.field] = [key]
                    selected = try read(query.field, limit: 1, proxy: true).rows.first
                }
            } else { selected = items.rows.first }
            // Never fall back to all traffic when the selected object has no matching rows.
            filters[query.field] = selected.map { [$0.key] } ?? []
        }
        let results = try read(.result).rows
        let timeline = try read(.timeline)
        let appLimit = query.detail == .app && page != .exits ? query.limit + 1 : 5
        let apps = page == .apps || page == .overview ? items : try read(.app, limit: appLimit, proxy: true)
        let targetField: TrafficDimension = query.field == .site ? .subdomain : .target
        let needsTargets = page == .overview || page == .apps || query.field == .site
        let showTargets = query.detail == targetField && page != .overview
        let targets = needsTargets ? try read(targetField, limit: showTargets ? query.limit + 1 : 1, proxy: showTargets, countOnly: !showTargets) : items
        var details = [TrafficSummary](), services = [TrafficSummary](), outlets = [TrafficSummary]()
        var paths = 0
        if page == .overview || page == .exits {
            services = try read(.service, limit: 5).rows
            if page == .overview && results.contains(where: { $0.key == Connection.Result.proxy.rawValue }) {
                filters[.result] = [Connection.Result.proxy.rawValue]
                outlets = try read(.path, limit: 5).rows
            }
        } else {
            if query.detail == targetField { details = targets.rows }
            else if query.detail == .app { details = apps.rows }
            else if query.detail != .result { details = try read(query.detail, limit: query.limit + 1, proxy: true).rows }
            if page == .services {
                // Direct is one known path. Unknown, rejected and unidentified proxy results are not nodes.
                let known: Set<String> = [Connection.Result.direct.rawValue, Connection.Result.proxy.rawValue]
                filters[.result] = filters[.result]?.intersection(known) ?? known
                paths = try read(.outlet, countOnly: true).identifiedCount
                if results.contains(where: { $0.key == Connection.Result.direct.rawValue }) { paths += 1 }
            }
            if page == .websites { services = try read(.service).rows }
        }
        return AnalysisSnapshot(series: AnalysisSeries(timeline, range: range),
                                range: range, items: items, apps: apps, targets: targets, timeline: timeline, selected: selected,
                                results: results, services: services, outlets: outlets, details: details,
                                inbounds: page == .apps ? try read(.inbound).rows : [], paths: paths)
    }
}
