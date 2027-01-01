import Foundation
import WaylineDomain
import WaylineRuntimeAPI

public struct TrafficPreferences: Sendable, Equatable {
    public var enabled = false
    public var websites = false
    public var days = 30
    public init() {}
}

public struct TrafficUsage: Sendable {
    public let preferences: TrafficPreferences
    public let earliest: Date?
    public let bytes: Int64
    public let hasGaps: Bool
}

public enum TrafficClear: String, Sendable { case today, websites, all }
public enum TrafficDimension: String, Sendable, CaseIterable {
    // The v1 app column stores the initiating client. source identifies the exit subscription.
    case total, app, host, ip, service, outlet, source, rule, result, inbound, target, timeline, path, site, owner, subdomain

    fileprivate var column: String {
        switch self {
        case .site: "traffic_site(host)"
        case .subdomain: "CASE WHEN host<>traffic_site(host) THEN host ELSE '' END"
        case .owner: "CASE WHEN source<>'' THEN source WHEN outlet LIKE 'personal:%' THEN outlet ELSE '' END"
        case .path: "coalesce(nullif(outlet,''),':'||result)"
        case .target: "coalesce(nullif(host,''),ip)"
        case .total: "''"
        default: rawValue
        }
    }

    var fast: Bool { [.total, .app, .service, .outlet, .result].contains(self) }
}

public enum TrafficOrder: String, Sendable {
    case total = "sum(up)+sum(down)", proxy = "sum(proxied)", uploaded = "sum(up)", downloaded = "sum(down)"
    case starts = "sum(starts)", failures = "sum(failures)", recent = "max(last)"
}

public struct TrafficSummary: Sendable, Equatable {
    public let key: String
    public let uploaded, downloaded, connections, failures: Int
    public let proxyBytes: Int?
    public let last: Date
}

public struct TrafficReport: Sendable {
    public let rows: [TrafficSummary]
    /// Unique nonempty keys before limiting the ranking, across the whole selected period.
    public let identifiedCount: Int
    /// LAN IPs among the identified clients, including those outside the top rows.
    public let lanCount: Int
    public let resolution: Int
    public let gaps: [DateInterval]
    public let partial: Bool
}

/// No database is opened for a fresh, opted-out installation. A nil root is an isolated preview.
public actor TrafficHistory {
    private let file: URL?
    private var db: TrafficDatabase?
    private var preferences = TrafficPreferences()
    private var epoch = UUID()
    private var window: UUID?
    private var sequence: UInt64 = 0
    private var lastSample: Date?
    private var lastCommit = Date.distantPast
    private var lastMaintenance = Int.min
    private var dirty = false
    private var checkpointPending = false
    private var services: TrafficServices?
    private var activeServices = [UUID: String]()
    private static let dimensions = "app,host,ip,service,outlet,source,rule,result,inbound"
    private static let sums = "sum(up),sum(down),sum(starts),sum(failures),max(last)"
    private static let add = """
        ON CONFLICT DO UPDATE SET up=up+excluded.up,down=down+excluded.down,
        starts=starts+excluded.starts,failures=failures+excluded.failures,last=max(last,excluded.last)
        """
    private static let columns = """
        (bucket INTEGER,step INTEGER,app TEXT,host TEXT,ip TEXT,service TEXT,outlet TEXT,
        source TEXT,rule TEXT,result TEXT,inbound TEXT,up INTEGER,down INTEGER,starts INTEGER,
        failures INTEGER,last INTEGER,PRIMARY KEY(bucket,step,\(dimensions))) WITHOUT ROWID
        """

    public init(root: URL?) {
        file = root?.appending(path: "NetworkHistory/traffic.sqlite")
    }

    /// Drop evictable SQLite pages without closing the recording window or flushing pending rows.
    public func releaseReportCache() {
        db?.releaseCache()
    }

    public func load(now: Date = .now) throws -> TrafficUsage {
        if db == nil, let file, FileManager.default.fileExists(atPath: file.path) {
            try open(now)
        }
        try maintain(now)
        return try usage()
    }

    private func transaction(_ db: TrafficDatabase, _ work: (TrafficDatabase) throws -> Void) throws {
        try db.run("BEGIN")
        do {
            try work(db)
            try db.run("COMMIT")
        } catch {
            try? db.run("ROLLBACK")
            throw error
        }
    }

    private func open(_ now: Date) throws {
        let storage = try TrafficDatabase(file: file)
        if try storage.number("PRAGMA user_version") == 0 {
            try transaction(storage) { storage in
                try storage.run("""
                    CREATE TABLE settings(enabled INTEGER,websites INTEGER,days INTEGER,interrupted INTEGER);
                    INSERT INTO settings VALUES(0,0,30,0);
                    CREATE TABLE joint \(Self.columns);
                    CREATE TABLE hourly(bucket INTEGER,kind TEXT,value TEXT,up INTEGER,down INTEGER,
                        starts INTEGER,failures INTEGER,last INTEGER,PRIMARY KEY(bucket,kind,value)) WITHOUT ROWID;
                    CREATE TABLE gaps(begin INTEGER PRIMARY KEY,finish INTEGER);
                    PRAGMA user_version=1;
                    """)
            }
        }
        try storage.run("CREATE TEMP TABLE pending \(Self.columns); CREATE TEMP TABLE holes(begin INTEGER PRIMARY KEY,finish INTEGER);")
        let s = try storage.prepare("SELECT * FROM settings")
        guard try s.next(), [1,7,30].contains(s.int(2)), [0,1].contains(s.int(0)), [0,1].contains(s.int(1)) else {
            throw TrafficStorageError.invalid
        }
        var value = TrafficPreferences()
        value.enabled = s.int(0) == 1
        value.websites = value.enabled && s.int(1) == 1
        value.days = s.int(2)
        let interrupted = s.int(3)
        guard try !s.next() else { throw TrafficStorageError.invalid }
        if interrupted > 0 {
            try storage.run("INSERT OR REPLACE INTO gaps VALUES(\(interrupted),\(max(interrupted + 1, Int(now.timeIntervalSince1970)))); UPDATE settings SET interrupted=0")
        }
        preferences = value
        db = storage
        lastCommit = now
    }

    public func usage() throws -> TrafficUsage {
        var bytes: Int64 = 0
        if let file {
            for suffix in ["", "-wal", "-shm"] {
                let path = file.path + suffix
                if FileManager.default.fileExists(atPath: path) {
                    bytes += (try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
                }
            }
        }
        let first = try db?.number("SELECT min(v) FROM (SELECT min(bucket) v FROM joint UNION ALL SELECT min(bucket) FROM pending)") ?? 0
        let gap = try db?.number("SELECT EXISTS(SELECT 1 FROM gaps UNION ALL SELECT 1 FROM holes)") ?? 0
        return TrafficUsage(preferences: preferences, earliest: first > 0 ? Date(timeIntervalSince1970: Double(first)) : nil,
                            bytes: bytes, hasGaps: gap != 0)
    }

    public func configure(_ value: TrafficPreferences, now: Date = .now) throws {
        guard [1,7,30].contains(value.days), value.enabled || !value.websites else { throw TrafficStorageError.invalid }
        if db == nil {
            if !value.enabled { return }
            try open(now)
        }
        guard let db else { return }
        try finish(now: now)
        try transaction(db) { db in
            try db.run("UPDATE settings SET enabled=\(value.enabled ? 1 : 0),websites=\(value.websites ? 1 : 0),days=\(value.days)")
            try prune(db, now, days: value.days)
        }
        preferences = value
        lastMaintenance = Int(now.timeIntervalSince1970) / 3600
        try checkpoint()
    }

    /// Invalidates any pending deliveries from the previous runtime or privacy scope.
    public func begin(now: Date = .now) throws -> UUID {
        guard preferences.enabled, let db else { throw TrafficStorageError.invalid }
        try finish(now: now)
        try db.run("UPDATE settings SET interrupted=\(Int(now.timeIntervalSince1970))")
        lastCommit = now
        lastSample = now
        return epoch
    }

    public func finish(now: Date = .now, incomplete: Bool = false) throws {
        if incomplete, let db, let lastSample {
            try markGap(db, from: lastSample, to: now)
            dirty = true
        }
        epoch = UUID()
        services = nil
        activeServices.removeAll()
        sequence = 0
        window = nil
        try flush(now: now)
        try db?.run("UPDATE settings SET interrupted=0 WHERE interrupted<>0")
        lastSample = nil
    }

    private func markGap(_ db: TrafficDatabase, from start: Date, to end: Date) throws {
        let upper = Int(end.timeIntervalSince1970.rounded(.up))
        let lower = min(Int(start.timeIntervalSince1970), upper - 1)
        try db.run("INSERT INTO holes VALUES(\(lower),\(upper)) ON CONFLICT(begin) DO UPDATE SET finish=max(finish,excluded.finish)")
    }

    public func append(_ batch: TrafficBatch, epoch expected: UUID, catalog: RoutingServices, now: Date = .now) throws {
        guard expected == epoch, preferences.enabled, let db, window == nil || window == batch.recording,
              batch.sequence > sequence else { return }
        window = batch.recording
        let gap = batch.incomplete || batch.sequence != sequence + 1
        if batch.dropped > 0 || batch.sequence != sequence + 1 { activeServices.removeAll() }
        if gap || !batch.deltas.isEmpty {
            if services == nil || services?.revision != catalog.revision { services = TrafficServices(catalog) }
            try transaction(db) { db in
                if gap {
                    try markGap(db, from: lastSample ?? now, to: now)
                }
                let insert = try db.prepare("INSERT INTO pending VALUES(?,300,?,?,?,?,?,?,?,?,?,?,?,?,?,?) \(Self.add)")
                var pending = PendingWrite(statement: insert)
                for item in batch.deltas where !item.connection.isInternal {
                    try record(item, now, &pending)
                }
                try pending.write()
            }
            dirty = true
        }
        sequence = batch.sequence
        if dirty, try now.timeIntervalSince(lastCommit) >= 60 || (db.number("SELECT COUNT(*) FROM pending")) >= 8192 {
            try flush(now: now)
        }
        try maintain(now)
        lastSample = now
    }

    // Coalesce consecutive updates to the same SQLite key within this transaction.
    // Keep only one row even for high-cardinality traffic. SQLite uses binary text keys.
    private struct PendingWrite {
        let statement: TrafficDatabase.Statement
        var keys = [String]()
        var bucket = 0, up = 0, down = 0, starts = 0, failures = 0, last = 0

        mutating func add(_ fields: [String], at time: Date, up: Int, down: Int, starts: Int, failures: Int) throws {
            let second = Int(time.timeIntervalSince1970)
            let slot = second / 300 * 300
            if bucket == slot, keys.elementsEqual(fields, by: { $0.utf8.elementsEqual($1.utf8) }) {
                let (sent, overUp) = self.up.addingReportingOverflow(up)
                let (received, overDown) = self.down.addingReportingOverflow(down)
                guard !overUp && !overDown else { throw TrafficStorageError.invalid }
                self.up = sent
                self.down = received
                self.starts += starts
                self.failures += failures
                last = max(last, second)
            } else {
                try write()
                self = PendingWrite(statement: statement, keys: fields, bucket: slot, up: up, down: down,
                                    starts: starts, failures: failures, last: second)
            }
        }

        func write() throws {
            guard !keys.isEmpty else { return }
            try statement.bind([String(bucket)] + keys + [up, down, starts, failures, last].map(String.init))
            _ = try statement.next()
        }
    }

    private func record(_ item: TrafficDelta, _ now: Date, _ pending: inout PendingWrite) throws {
        let row = item.connection
        let previous = activeServices[row.id]
        if row.ended != nil { activeServices[row.id] = nil }
        let failed = row.failure != nil && row.ended != nil
        guard item.isNew || failed || item.uploaded != 0 || item.downloaded != 0 else { return }
        let name = (row.host ?? row.sniffHost ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let target = name.contains(where: { "/?#@".contains($0) || $0.isWhitespace }) ? "" : name
        let literal = !target.isEmpty && (target.contains(":") || target.last?.isNumber == true) && ServerRegion.isIP(target)
        let host = literal ? "" : target
        let ip = literal ? target : row.ip ?? ""
        let service = previous ?? services?.match(host, ip) ?? ""
        if row.ended == nil && activeServices.count < 8192 { activeServices[row.id] = service }
        let outlet = row.exit.identity ?? ""
        let source = outlet.split(separator: ":").first.flatMap { UUID(uuidString: String($0)) }?.uuidString ?? ""
        let rule = row.ruleID.map { row.revision.uuidString + ":" + $0.uuidString } ?? row.origin.rawValue
        let keys = [row.trafficSourceKey ?? "", preferences.websites ? host : "",
                    preferences.websites ? ip : "", service, outlet, source,
                    rule, row.exit.result.rawValue, row.inbound]
        if item.isNew {
            try pending.add(keys, at: row.started, up: 0, down: 0, starts: 1, failures: 0)
        }
        if failed || item.uploaded != 0 || item.downloaded != 0 {
            try pending.add(keys, at: row.ended ?? now, up: item.uploaded, down: item.downloaded,
                            starts: 0, failures: failed ? 1 : 0)
        }
    }

    public func flush(now: Date = .now) throws {
        guard dirty, let db else { return }
        try transaction(db) { db in
            try db.run("INSERT INTO joint SELECT * FROM pending WHERE true \(Self.add)")
            try summarize(db, from: "pending")
            try db.run("""
                INSERT OR REPLACE INTO gaps SELECT * FROM holes;
                DELETE FROM pending; DELETE FROM holes;
                UPDATE settings SET interrupted=\(Int(now.timeIntervalSince1970)) WHERE interrupted<>0;
                """)
        }
        dirty = false
        lastCommit = now
    }

    private func summarize(_ db: TrafficDatabase, from table: String) throws {
        for field in TrafficDimension.allCases where field.fast {
            let key = field == .total ? "''" : field.rawValue
            try db.run("""
                INSERT INTO hourly SELECT bucket/3600*3600,'\(field.rawValue)',\(key),\(Self.sums)
                FROM \(table) WHERE true GROUP BY 1,3 \(Self.add)
                """)
        }
    }

    public func rebuild() throws {
        guard let db else { return }
        try transaction(db) { db in
            try db.run("DELETE FROM hourly")
            try summarize(db, from: "joint")
        }
    }

    private func maintain(_ now: Date) throws {
        let hour = Int(now.timeIntervalSince1970) / 3600
        guard let db else { return }
        if checkpointPending { try checkpoint() }
        guard hour != lastMaintenance else { return }
        try flush(now: now)
        let before = try db.number("SELECT total_changes()")
        try transaction(db) { db in try prune(db, now, days: preferences.days) }
        // Without a checkpoint, expired targets can remain in the main file indefinitely
        // after the user stops recording and there are no more writes.
        if try db.number("SELECT total_changes()") != before { try checkpoint() }
        lastMaintenance = hour
    }

    private func prune(_ db: TrafficDatabase, _ now: Date, days: Int) throws {
        let hour = Int(now.timeIntervalSince1970) / 3600 * 3600
        let cutoff = hour - days * 86400
        let coarse = hour - 7 * 86400
        try db.run("""
            DELETE FROM joint WHERE bucket<\(cutoff);
            DELETE FROM hourly WHERE bucket<\(cutoff);
            DELETE FROM gaps WHERE finish<=\(cutoff);
            """)
        if days > 7, try db.number("SELECT EXISTS(SELECT 1 FROM joint WHERE step=300 AND bucket<\(coarse))") != 0 {
            try db.run("""
                INSERT INTO joint SELECT bucket/3600*3600,3600,\(Self.dimensions),\(Self.sums)
                FROM joint WHERE step=300 AND bucket<\(coarse) GROUP BY 1,\(Self.dimensions) \(Self.add);
                DELETE FROM joint WHERE step=300 AND bucket<\(coarse);
                """)
        }
    }

    public func clear(_ scope: TrafficClear, now: Date = .now, calendar: Calendar = .current, confirmedDay: DateInterval? = nil) throws {
        epoch = UUID()
        services = nil
        guard let db else { return }
        try transaction(db) { db in
            switch scope {
            case .all:
                try db.run("DELETE FROM joint; DELETE FROM hourly; DELETE FROM pending; DELETE FROM gaps; DELETE FROM holes;")
            case .today:
                guard let day = confirmedDay ?? calendar.dateInterval(of: .day, for: now) else { throw TrafficStorageError.invalid }
                let start = Int(day.start.timeIntervalSince1970)
                let end = Int(day.end.timeIntervalSince1970)
                for table in ["joint","pending"] {
                    try db.run("DELETE FROM \(table) WHERE bucket>=\(start) AND bucket<\(end)")
                }
                for table in ["gaps","holes"] {
                    // A retried clear can concern a prior day. Preserve both adjacent portions.
                    try db.run("""
                        INSERT INTO \(table) SELECT \(end),max(finish) FROM \(table)
                        WHERE begin<\(end) AND finish>\(end) HAVING count(*)>0
                        ON CONFLICT(begin) DO UPDATE SET finish=max(finish,excluded.finish);
                        DELETE FROM \(table) WHERE begin>=\(start) AND begin<\(end);
                        UPDATE \(table) SET finish=\(start) WHERE begin<\(start) AND finish>\(start);
                        """)
                }
                try db.run("DELETE FROM hourly")
                try summarize(db, from: "joint")
            case .websites:
                for table in ["pending","joint"] {
                    try db.run("""
                        INSERT INTO \(table) SELECT bucket,step,app,'','',service,outlet,source,rule,result,inbound,\(Self.sums)
                        FROM \(table) WHERE host<>'' OR ip<>'' GROUP BY bucket,step,app,service,outlet,source,rule,result,inbound \(Self.add);
                        DELETE FROM \(table) WHERE host<>'' OR ip<>'';
                        """)
                }
            }
            try db.run("UPDATE settings SET interrupted=0")
        }
        try finish(now: now)
        try checkpoint()
    }

    private func checkpoint() throws {
        guard file != nil, let db else { return }
        checkpointPending = true
        guard try db.number("PRAGMA wal_checkpoint(TRUNCATE)") == 0 else { throw TrafficStorageError.unavailable }
        checkpointPending = false
    }

    private func resolution(from a: Int, to b: Int) throws -> Int {
        guard let db else { return 300 }
        return max(300, try db.number("SELECT max(step) FROM joint WHERE bucket>=\(a-3599) AND bucket<\(b)"))
    }

    /// The custom range picker uses the same stored precision as the report.
    public func historicalInterval(from start: Date, to end: Date) throws -> (range: DateInterval?, step: Int) {
        let a = Int(start.timeIntervalSince1970.rounded(.up))
        let b = Int(end.timeIntervalSince1970.rounded(.down))
        let step = try resolution(from: a, to: b)
        let lower = (a + step - 1) / step * step
        let upper = b / step * step
        guard lower < upper else { return (nil, step) }
        return (DateInterval(start: Date(timeIntervalSince1970: Double(lower)),
                             end: Date(timeIntervalSince1970: Double(upper))), step)
    }

    /// Exclude cut buckets at historical edges. Include the open bucket when requesting live data.
    public func report(from start: Date, to end: Date, by dimension: TrafficDimension = .total,
                       matching filters: [TrafficDimension: String] = [:], limit: Int = 100, now: Date = .now) throws -> TrafficReport {
        try report(from: start, to: end, by: dimension, selections: filters.mapValues { [$0] }, limit: limit, now: now)
    }

    public func report(from start: Date, to end: Date, by dimension: TrafficDimension,
                       selections filters: [TrafficDimension: Set<String>], includeProxy: Bool = false, search: String = "", orderBy: TrafficOrder = .total,
                       identifiedOnly: Bool = false, countOnly: Bool = false,
                       limit: Int = 100, now: Date = .now) throws -> TrafficReport {
        try Task.checkCancellation()
        let a = Int(start.timeIntervalSince1970.rounded(.up))
        let live = end >= now
        let b = Int(end.timeIntervalSince1970.rounded(live ? .up : .down))
        guard a < b, filters[.total] == nil, filters[.timeline] == nil, limit > 0 else { throw TrafficStorageError.invalid }
        guard let db else { return TrafficReport(rows: [], identifiedCount: 0, lanCount: 0, resolution: 300, gaps: [], partial: false) }
        db.observeCancellation(true)
        defer { db.observeCancellation(false) }
        let step = try resolution(from: a, to: b)
        let lower = (a + step - 1) / step * step
        let upper = (live ? b + step - 1 : b) / step * step
        let span = "bucket>=\(lower) AND bucket<\(upper)"
        var column = dimension == .timeline ? "bucket/\(step)*\(step)" : dimension.column
        let fields = filters.sorted { $0.key.rawValue < $1.key.rawValue }
        var arguments = [String]()
        let predicate = fields.map { field in
            let parameters = field.value.map { value in
                arguments.append(value)
                return "?\(arguments.count)"
            }
            if field.key == .site, field.value.count == 1, let site = field.value.first,
               RuleDomainScopes.bundled.coversSubdomains(site) {
                let key = parameters[0]
                if dimension == .subdomain { column = "nullif(host,\(key))" }
                // Stored names are lowercase. IDNs and nonstandard hosts still need URL normalization.
                return " AND (host=\(key) OR host GLOB '*.'||\(key) OR (host GLOB '*[^a-z0-9.-]*' AND traffic_site(host)=\(key)))"
            }
            return " AND \(field.key.column) IN (\(parameters.joined(separator: ",")))"
        }.joined()
        let includeProxy = includeProxy || orderBy == .proxy
        let proxy = includeProxy ? ",CASE WHEN result='\(Connection.Result.proxy.rawValue)' THEN up+down ELSE 0 END AS proxied" : ""
        let selection = "\(column) AS label,up,down,starts,failures,last\(proxy)"
        var source = "SELECT \(selection) FROM pending WHERE \(span)\(predicate) UNION ALL "
        // Pending rows have not been summarized. Read them once above, then split committed
        // data at whole hours so the live trailing bucket does not force a full joint scan.
        let firstHour = (lower + 3599) / 3600 * 3600
        let endHour = upper / 3600 * 3600
        if dimension == .timeline && !includeProxy {
            // Both tables are ordered by bucket. Aggregate in that order before merging
            // stores and aligning to the report resolution, so only buckets need sorting.
            source = ["pending", "joint"].map { table in
                """
                SELECT \(column) AS label,sum(up) AS up,sum(down) AS down,sum(starts) AS starts,
                       sum(failures) AS failures,max(last) AS last
                FROM \(table) WHERE \(span)\(predicate) GROUP BY bucket
                """
            }.joined(separator: " UNION ALL ")
        } else if !includeProxy && dimension.fast && filters.isEmpty && firstHour < endHour {
            source += """
                SELECT value,up,down,starts,failures,last FROM hourly
                WHERE bucket>=\(firstHour) AND bucket<\(endHour) AND kind='\(dimension.rawValue)'
                """
            if lower < firstHour {
                source += " UNION ALL SELECT \(selection) FROM joint WHERE bucket>=\(lower) AND bucket<\(firstHour)"
            }
            if endHour < upper {
                source += " UNION ALL SELECT \(selection) FROM joint WHERE bucket>=\(endHour) AND bucket<\(upper)"
            }
        } else {
            source += "SELECT \(selection) FROM joint WHERE \(span)\(predicate)"
        }
        var criteria = identifiedOnly ? " AND label<>''" : ""
        if !search.isEmpty {
            arguments.append(search)
            criteria += " AND instr(lower(label),lower(?\(arguments.count)))>0"
        }
        var rows = [TrafficSummary]()
        var identified = 0
        var lanCount = 0
        let clients = dimension == .app
        let lan = "label GLOB '\(Connection.Source.lanPrefix)*'"
        if countOnly {
            // Count unique nonempty labels across both stores without sorting a byte ranking.
            let lanTotal = clients ? "count(DISTINCT CASE WHEN \(lan) THEN label END)" : "0"
            let stmt = try db.prepare("SELECT count(DISTINCT nullif(label,'')),\(lanTotal) FROM (\(source)) WHERE 1\(criteria)")
            try stmt.bind(arguments)
            guard try stmt.next() else { throw TrafficStorageError.invalid }
            identified = stmt.int(0)
            lanCount = stmt.int(1)
        } else {
            let order = dimension == .timeline ? "label" : "\(orderBy.rawValue) DESC,label LIMIT \(limit)"
            let lanTotal = clients ? "sum(\(lan)) OVER ()" : "0"
            let stmt = try db.prepare("""
                SELECT label,\(Self.sums),count(nullif(label,'')) OVER (),\(lanTotal)\(includeProxy ? ",sum(proxied)" : "")
                FROM (\(source)) WHERE 1\(criteria) GROUP BY label ORDER BY \(order)
                """)
            try stmt.bind(arguments)
            while try stmt.next() {
                try Task.checkCancellation()
                identified = stmt.int(6)
                lanCount = stmt.int(7)
                rows.append(TrafficSummary(key: stmt.string(0), uploaded: stmt.int(1), downloaded: stmt.int(2),
                                           connections: stmt.int(3), failures: stmt.int(4),
                                           proxyBytes: includeProxy ? stmt.int(8) : nil, last: Date(timeIntervalSince1970: Double(stmt.int(5)))))
            }
        }
        let holes = try db.prepare("SELECT begin,finish FROM (SELECT * FROM gaps UNION ALL SELECT * FROM holes) WHERE finish>\(a) AND begin<\(b) ORDER BY begin")
        var gaps = [DateInterval]()
        while try holes.next() {
            gaps.append(DateInterval(start: Date(timeIntervalSince1970: Double(max(a,holes.int(0)))),
                                     end: Date(timeIntervalSince1970: Double(min(b,holes.int(1))))))
        }
        return TrafficReport(rows: rows, identifiedCount: identified, lanCount: lanCount, resolution: step, gaps: gaps, partial: lower != a || upper != b || !gaps.isEmpty)
    }
}

private struct TrafficServices {
    let revision: UUID?
    private var exact = [String: Set<String>]()
    private var suffix = [String: Set<String>]()
    private var networks = [(String,RoutingAddress)]()

    init(_ catalog: RoutingServices) {
        revision = catalog.revision
        for (id, entries) in catalog.entries where !catalog.retired.contains(id) {
            for item in entries {
                let key = item.value.lowercased()
                switch item.type {
                case .domain, .ip: exact[key, default: []].insert(id)
                case .domainSuffix:
                    exact[key, default: []].insert(id)
                    suffix[key, default: []].insert(id)
                case .subdomains: suffix[key, default: []].insert(id)
                case .cidr: networks.append((id, item))
                }
            }
        }
    }

    func match(_ host: String, _ ip: String) -> String {
        var ids = exact[host] ?? []
        var name = host[...]
        while let dot = name.firstIndex(of: ".") {
            name = name[name.index(after: dot)...]
            if let found = suffix[String(name)] { ids.formUnion(found) }
        }
        if !ip.isEmpty {
            if let found = exact[ip] { ids.formUnion(found) }
            for (id, entry) in networks where entry.matches(ip) { ids.insert(id) }
        }
        return ids.count > 1 ? ":ambiguous" : ids.first ?? ""
    }
}

#if DEBUG
extension TrafficHistory {
    /// Exercise the same aggregation path as the live window, in an isolated preview only.
    public func previewAnalytics(now: Date = .now) throws {
        guard file == nil else { throw TrafficStorageError.invalid }
        let clients: [(String?, Connection.Source)] = [
            (nil, .init(.lan, ip: "192.0.2.12")), ("com.apple.Safari", .init(.local)),
            (nil, .init(.lan, ip: "192.0.2.18")), ("com.apple.Notes", .init(.local)),
            ("com.apple.AppStore", .init(.local)), (nil, .init(.lan, ip: "192.0.2.21")),
            ("com.apple.Music", .init(.local)), ("com.apple.mail", .init(.local)), (nil, .init(.unknown))
        ]
        let services = ["github", "docker", "youtube", "claude", "openai", "gitlab", "spotify"]
        let hosts = ["site0.example.org", "site1.example.net", "site2.example.com", "site3.example.org",
                     "site4.example.com", "site5.example.net", "site6.example.org"]
        var entries = [String: [RoutingAddress]]()
        for (i, service) in services.enumerated() {
            entries[service] = [try RoutingAddress(hosts[i])]
        }
        let catalog = try RoutingServices(entries: entries)
        var settings = TrafficPreferences()
        settings.enabled = true
        settings.websites = true
        try configure(settings, now: now)
        let id = try begin(now: now)
        var events = [TrafficDelta]()
        for i in 0..<288 {
            let time = now.addingTimeInterval(-Double(i * 300))
            for (j, client) in clients.enumerated() {
                let proxy = (i + j) % 3 != 0
                let path = "Example 0\(1 + (i * 7 % 15) / 3)"
                var row = Connection(session: time, started: time, process: .init(bundleID: client.0),
                                     host: hosts[(i + j) % 7], ip: "192.0.2.\(1 + (i + j) % 7)", port: 443, transport: "TCP",
                                     inbound: client.1.kind == .lan ? "HTTP" : "TUN", capture: "", domainSource: nil,
                                     origin: .configuration, rule: "",
                                     exit: proxy ? .init(.proxy, path, identity: path) : .direct, revision: id, profile: "",
                                     source: client.1)
                row.ended = time
                let wave = 2.1 + sin(Double(i) / 6) + cos(Double(i) / 2.7)
                let size = Int(1_400_000 * wave * wave) / (1 + j)
                events.append(.init(connection: row, uploaded: size / (3 + i / 9 % 3), downloaded: size, isNew: true))
            }
        }
        try append(.init(recording: UUID(), sequence: 1, deltas: events, dropped: 0, incomplete: false),
                   epoch: id, catalog: catalog, now: now)
    }
}
#endif
