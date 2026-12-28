import Foundation
import Testing
import WaylineApplication
@testable import WaylineBridgeMihomo
import WaylineDomain

@Suite struct RuleHitsTests {
    @Test func nativeReadings() throws {
        func read(_ json: String) throws -> RuleHits? {
            try JSONDecoder().decode(MihomoController.Rule.Extra.self, from: Data(json.utf8)).reading
        }
        #expect(try read("{}") == nil)
        #expect(try read(#"{"hitCount":0,"hitAt":"1970-01-01T08:00:00+08:00"}"#) == RuleHits(count: 0, latest: nil))
        #expect(try read(#"{"hitCount":2,"hitAt":"invalid"}"#) == RuleHits(count: 2, latest: nil))
        #expect(try read(#"{"hitCount":1,"hitAt":"2025-01-01T08:00:00+08:00"}"#)?.latest == Date(timeIntervalSince1970: 1735689600))
        let native = try read(#"{"hitCount":3,"hitAt":"2025-01-01T00:00:00.123456789Z"}"#)
        #expect(native?.count == 3)
        #expect(native?.latest?.timeIntervalSince1970 ?? 0 > 1735689600)
    }

    @Test func groupTotals() throws {
        var group = PersonalRule()
        let a = PersonalRule(), b = PersonalRule(), c = PersonalRule()
        var off = PersonalRule()
        off.enabled = false
        group.members = [a, b, c, off]
        let now = Date()
        var readings = [a.id: RuleHits(count: 182, latest: now), b.id: RuleHits(count: 104, latest: now.addingTimeInterval(-30))]
        #expect(RuleHits(group: group, readings: readings) == nil)
        readings[c.id] = RuleHits(count: 0, latest: now.addingTimeInterval(30))
        let total = try #require(RuleHits(group: group, readings: readings))
        #expect(total.count == 286 && total.latest == now)
        #expect(total.matchedMembers == 2 && total.totalMembers == 3)
        readings[a.id] = RuleHits(count: 182, latest: nil)
        #expect(RuleHits(group: group, readings: readings)?.latest == nil)
        group.enabled = false
        #expect(RuleHits(group: group, readings: readings) == nil)
    }
}
