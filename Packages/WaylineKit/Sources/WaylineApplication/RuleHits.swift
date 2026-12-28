import Foundation
import WaylineDomain

public struct RuleHits: Sendable, Equatable {
    public let count: UInt64
    public let latest: Date?
    public let matchedMembers: Int
    public let totalMembers: Int

    public init(count: UInt64, latest: Date?) {
        self.count = count
        self.latest = count == 0 ? nil : latest
        matchedMembers = count > 0 ? 1 : 0
        totalMembers = 1
    }

    /// A missing member must not turn a partial sum into a group total.
    public init?(group: PersonalRule, readings: [UUID: RuleHits]) {
        guard group.enabled else { return nil }
        var seen = Set<UUID>()
        var sum: UInt64 = 0
        var matched = 0
        var last: Date?
        var missingTime = false
        for member in group.members where member.participatesInRouting && seen.insert(member.id).inserted {
            guard let reading = readings[member.id] else { return nil }
            guard reading.count > 0 else { continue }
            let (next, overflow) = sum.addingReportingOverflow(reading.count)
            guard !overflow else { return nil }
            sum = next
            matched += 1
            if let time = reading.latest { last = max(last ?? time, time) }
            else { missingTime = true }
        }
        guard !seen.isEmpty else { return nil }
        count = sum
        latest = missingTime ? nil : last
        matchedMembers = matched
        totalMembers = seen.count
    }
}
