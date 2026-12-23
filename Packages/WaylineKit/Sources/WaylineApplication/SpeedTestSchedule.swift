import Foundation
import WaylineDomain

/// Polled by the running session. A busy or changing session defers a batch.
/// Multiple notifications for one network transition trigger one measurement.
public struct SpeedTestSchedule {
    private var launched = false
    private var last: Date?
    private var changed: Date?

    public init() {}

    public mutating func networkChanged(at now: Date = .now) { changed = now }

    public mutating func take(_ test: KernelSettings.SpeedTest, at now: Date = .now) -> Bool {
        let initial = !launched && test.onLaunch
        launched = true
        if !test.onNetworkChange { changed = nil }
        if !test.automatic { last = nil }
        let periodic = test.automatic && now.timeIntervalSince(last ?? now) >= Double(max(1, test.intervalMinutes)) * 60
        if test.automatic && last == nil { last = now }
        let network = changed.map { now.timeIntervalSince($0) >= 3 } ?? false
        guard initial || network || periodic else { return false }
        changed = nil
        last = test.automatic ? now : nil
        return true
    }
}
