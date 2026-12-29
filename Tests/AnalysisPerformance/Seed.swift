import Foundation
import WaylineDomain
import WaylinePersistence
import WaylineRuntimeAPI

@main struct Seed {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        guard !FileManager.default.fileExists(atPath: root.path) else { exit(64) }
        let history = TrafficHistory(root: root)
        var settings = TrafficPreferences()
        settings.enabled = true
        settings.websites = CommandLine.arguments.last != "basic"
        let epochHour = floor(Date.now.timeIntervalSince1970 / 3600) * 3600
        let now = Date(timeIntervalSince1970: epochHour)
        let aging = CommandLine.arguments.last == "aging"
        let start = now.addingTimeInterval(aging ? -30 * 86400 : -3600)
        try await history.configure(settings, now: start)
        let epoch = try await history.begin(now: start)
        let id = UUID()
        let proxy = Connection.Exit(.proxy, "Example 01", identity: "Example 01")
        let catalog = try RoutingServices(entries: ["example": [try RoutingAddress("+.example.org")]])
        let count = aging ? 4 : 3000
        for batch in 0..<count {
            let age = aging ? [720, 708, 168, 156][batch] : 1
            let date = now.addingTimeInterval(-Double(age * 3600))
            let events = (0..<(aging ? 1 : 1000)).map { index -> TrafficDelta in
                let key = (batch % 100) * 1000 + index
                var row = Connection(session: start, started: date, process: .init(bundleID: "org.example.app"),
                    host: "s\(key).example.org", ip: "192.0.2.12", port: 443, transport: "TCP", inbound: "HTTP",
                    capture: "", domainSource: nil, origin: .configuration, rule: "",
                    exit: index.isMultiple(of: 2) ? proxy : .direct, revision: id, profile: "")
                row.ended = date
                return TrafficDelta(connection: row, uploaded: 1000, downloaded: 3000, isNew: true)
            }
            try await history.append(.init(recording: id, sequence: UInt64(batch + 1), deltas: events,
                dropped: 0, incomplete: false), epoch: epoch, catalog: catalog, now: date)
        }
        try await history.finish(now: now)
        let report = try await history.report(from: start, to: now, now: now)
        precondition(report.rows.first?.connections == (aging ? 4 : 3_000_000))
        print("Seed", report.rows.first?.connections ?? 0, Int(epochHour))
    }
}
