import Darwin
import Foundation
import SQLite3
import Testing
import WaylineDomain
import WaylinePersistence
import WaylineRuntimeAPI

// Run alone via Scripts/test-traffic-replay.py. Process write accounting includes all concurrent tests.
@Test(.enabled(if: ProcessInfo.processInfo.environment["WAYLINE_TRAFFIC_REPLAY"] != nil))
func trafficDiskReplay() async throws {
    let input = try #require(ProcessInfo.processInfo.environment["WAYLINE_TRAFFIC_REPLAY"])
    let values = try Data(contentsOf: URL(fileURLWithPath: input))
    try #require(values.count == 200_000)
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let names = ["github.com","youtube.com","openai.com","example.org"]
    let catalog = try RoutingServices(entries: Dictionary(uniqueKeysWithValues: names.enumerated().map {
        ("svc\($0.offset)", [try RoutingAddress("+." + $0.element)])
    }))
    let revision = UUID()
    func written() throws -> UInt64 {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V2, UnsafeMutableRawPointer($0).assumingMemoryBound(to: rusage_info_t?.self))
        }
        try #require(result == 0)
        return info.ri_diskio_byteswritten
    }
    func replay(_ seconds: Int, _ details: Bool, _ count: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var prefs = TrafficPreferences()
        prefs.enabled = true
        prefs.websites = details
        let history = TrafficHistory(root: root)
        try await history.configure(prefs, now: date)
        let epoch = try await history.begin(now: date)
        let start = try written()
        var peak: Int64 = 0
        let steps = 86400 / seconds
        for index in 0..<steps {
            let time = date.addingTimeInterval(Double(index * seconds))
            var deltas = [TrafficDelta]()
            for i in (index * count / steps)..<((index + 1) * count / steps) {
                let p = Int(values[2*i]) * 256 + Int(values[2*i+1])
                var row = Connection(session: date, started: time, process: .init(bundleID: "app\(p%13)"),
                                     host: "h\(p%1024).\(names[p%4])", ip: nil, port: 443, transport: "TCP", inbound: "HTTP",
                                     capture: "", domainSource: nil, origin: .configuration, rule: "", exit: .direct,
                                     revision: revision, profile: "")
                row.ended = time
                deltas.append(TrafficDelta(connection: row, uploaded: 4096, downloaded: 4096, isNew: true))
            }
            let batch = TrafficBatch(recording: revision, sequence: UInt64(index+1), deltas: deltas, dropped: 0, incomplete: false)
            let end = time.addingTimeInterval(Double(seconds))
            try await history.append(batch, epoch: epoch, catalog: catalog, now: end)
            if seconds == 30 { try await history.flush(now: end) }
            peak = max(peak, try await history.usage().bytes)
        }
        let end = date.addingTimeInterval(86400)
        try await history.finish(now: end)
        let total = try await history.report(from: date, to: end)
        #expect((total.rows.first?.uploaded ?? 0) == count * 4096)
        #expect((total.rows.first?.downloaded ?? 0) == count * 4096)
        #expect((total.rows.first?.connections ?? 0) == count)
        let file = root.appending(path: "NetworkHistory/traffic.sqlite")
        var db: OpaquePointer?
        try #require(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK)
        let bytes = try written() - start
        var check: OpaquePointer?
        try #require(sqlite3_prepare_v2(db, "SELECT count(*),(SELECT * FROM pragma_quick_check) FROM joint", -1, &check, nil) == SQLITE_OK)
        defer { sqlite3_finalize(check) }
        try #require(sqlite3_step(check) == SQLITE_ROW)
        #expect(sqlite3_column_int(check, 0) == (count == 0 ? 0 : details ? 98638 : 14956))
        #expect(String(cString: sqlite3_column_text(check, 1)) == "ok")
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
        print("REPLAY", details ? "details" : "basic", seconds, count, count == 0 ? 0 : steps,
              sqlite3_column_int(check, 0), bytes, peak, size?.intValue ?? 0)
    }
    for _ in 0..<3 {
        for seconds in [30,60] {
            for details in [false,true] {
                try await replay(seconds, details, 0)
                try await replay(seconds, details, 100_000)
            }
        }
    }
}
