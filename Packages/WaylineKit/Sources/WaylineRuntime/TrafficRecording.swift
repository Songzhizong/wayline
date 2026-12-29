import Foundation
import WaylineCoreSPI
import WaylineDomain
import WaylineRuntimeAPI

/// Confined to one RuntimeSession and one opt-in interval.
struct TrafficRecording {
    let token: UUID
    private var first = true
    private var sequence: UInt64 = 0
    private var boundary: Date
    var forced = Set<UUID>()
    private(set) var cursor: UInt64 = 0
    private var previous = [UUID: Connection]()
    private var missing = Set<UUID>()

    init(token: UUID, since: Date) {
        self.token = token
        boundary = since
    }

    mutating func consume(active: [Connection], positions: [UUID: Int],
                          closed: ClosedTraffic?, started: Date) -> TrafficBatch {
        sequence += 1
        guard let closed, closed.cursor >= cursor, closed.cursor >= closed.rows.count else {
            // Retry from the same cursor. Never turn telemetry failure into a core failure.
            return TrafficBatch(recording: token, sequence: sequence, deltas: [], dropped: 0, incomplete: true)
        }
        let available = min(UInt64(closed.rows.count), closed.cursor - cursor)
        let dropped = closed.cursor - cursor - available
        cursor = closed.cursor
        var incomplete = dropped > 0
        var deltas = [TrafficDelta]()
        var ended = Set<UUID>()

        func record(_ sample: Connection, up: Int, down: Int, end: Date?) {
            let old = previous[sample.id]
            var row = old ?? sample
            let baseline = old == nil && row.started < boundary
            if baseline {
                incomplete = true
                // A flow first seen before a completed poll could be a stale
                // snapshot of an already consumed close. Never revive it.
                if !first { return }
            }
            let beforeUp = old?.uploaded ?? 0
            let beforeDown = old?.downloaded ?? 0
            if up < beforeUp || down < beforeDown { incomplete = true }
            row.uploaded = max(beforeUp, up)
            row.downloaded = max(beforeDown, down)
            row.ended = end
            previous[row.id] = end == nil ? row : nil
            guard !baseline, old == nil || row.uploaded > beforeUp || row.downloaded > beforeDown || end != nil else { return }
            deltas.append(TrafficDelta(connection: row, uploaded: row.uploaded - beforeUp,
                                       downloaded: row.downloaded - beforeDown, isNew: old == nil))
        }

        // Process a flow seen by both reads once, with the live attribution.
        let finals = closed.rows.suffix(Int(available))
        for (flow, end) in finals where ended.insert(flow.id).inserted {
            if forced.remove(flow.id) != nil { incomplete = true }
            let row = positions[flow.id].map { active[$0] } ?? previous[flow.id] ?? flow.resolve()
            guard !row.isInternal else { continue }
            record(row, up: max(row.uploaded, flow.uploaded), down: max(row.downloaded, flow.downloaded), end: end)
        }

        for row in active where !row.isInternal && !ended.contains(row.id) {
            record(row, up: row.uploaded, down: row.downloaded, end: nil)
        }

        // Leave removes the tracker just before enqueueing it. Allow one poll
        // for that handoff, without retaining lost flows indefinitely.
        let absent = Set(previous.keys.filter { positions[$0] == nil })
        for id in missing.intersection(absent) {
            previous[id] = nil
            incomplete = true
        }
        missing = absent.subtracting(missing)
        if !forced.isEmpty { forced.formIntersection(previous.keys) }
        first = false
        boundary = max(boundary, started)
        return TrafficBatch(recording: token, sequence: sequence, deltas: deltas, dropped: dropped, incomplete: incomplete)
    }
}
