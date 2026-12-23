import Foundation
import Testing
import WaylineApplication
import WaylineDomain

@MainActor struct LogTests {
    @Test func retentionAndLevels() {
        let log = LogJournal(capacity: 2)
        var p = AdvancedSettings()
        p.kernelLevel = .silent
        log.append("调试", .system, level: .debug, preferences: p)
        log.append("内核", .system, source: .core, level: .fatal, preferences: p)
        #expect(log.events.isEmpty)
        for _ in 0..<9 { log.append("启动", .system, preferences: p) }
        let snapshot = log.events
        #expect(snapshot.map(\.id) == [8, 9])
        log.clear()
        #expect(log.events.isEmpty)
        #expect(snapshot.count == 2)
    }

    @Test func filteringAndPrivacy() {
        let log = LogJournal()
        let op = UUID(), now = Date()
        let detail = MockLogDetail(app: "Safari", target: "example.org", entry: "TUN", exit: "DIRECT")
        for age in [400, 60, 30] {
            log.append("模拟超时", .connection, source: .core, level: .error, operation: op,
                       detail: detail, date: now.addingTimeInterval(-Double(age)), preferences: .init())
        }
        log.append("模拟超时", .connection, source: .core, level: .error, operation: UUID(), detail: detail, preferences: .init())
        var filter = LogFilter()
        #expect(filter.rows(log.events).count == 2)
        filter.query = "safARI"
        filter.operation = op
        filter.exceptions = true
        filter.period = .five
        let row = filter.rows(log.events, now: now).first
        #expect(row?.all.count == 2)
        #expect(row?.first.line(redacted: true).contains("example.org") == false)
        #expect(row?.first.line(redacted: false).contains("example.org") == true)
        filter.collapse = false
        #expect(filter.rows(log.events, now: now).count == 2)
        filter.hideConnections = true
        #expect(filter.rows(log.events).isEmpty)
    }

    @Test func hiddenEventsBreakRunsAndCustomBoundsAreInclusive() {
        let log = LogJournal()
        let date = Date()
        log.append("模拟连接", .connection, source: .core, date: date, preferences: .init())
        log.append("切换配置", .configuration, date: date, preferences: .init())
        log.append("模拟连接", .connection, source: .core, date: date, preferences: .init())
        var filter = LogFilter()
        filter.source = .core
        filter.category = .connection
        filter.level = .info
        filter.period = .custom
        filter.start = date
        filter.end = date
        #expect(filter.rows(log.events).count == 2)
        filter.end = date.addingTimeInterval(-1)
        #expect(filter.rows(log.events).isEmpty)
    }
}
