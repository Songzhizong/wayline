import Foundation

extension Subscription {
    public enum Reminder: Equatable, Sendable {
        case usage(Int)
        case expiry(Date, days: Int)
    }

    /// Thresholds are opt-in. Receipts survive relaunch and follow the quota cycle / expiry date.
    public struct Reminders: Codable, Equatable, Sendable {
        public let usagePercent: Int?
        public let daysBeforeExpiry: Int?
        private var usageSent = false
        private var expirySent: Date?

        public init(usagePercent: Int?, daysBeforeExpiry: Int?) {
            self.usagePercent = usagePercent
            self.daysBeforeExpiry = daysBeforeExpiry
        }

        package mutating func resetIfNeeded(usage: Usage?, addressChanged: Bool) {
            if addressChanged { expirySent = nil; usageSent = false }
            if let usage, let usagePercent, usage.remaining != nil,
               usage.used / usage.total < Double(usagePercent) / 100 { usageSent = false }
        }

        package mutating func acknowledge(_ reminder: Reminder) {
            switch reminder {
            case .usage: usageSent = true
            case .expiry(let date, _): expirySent = date
            }
        }

        package mutating func keepReceipts(from previous: Self?) {
            if usagePercent == previous?.usagePercent { usageSent = previous?.usageSent ?? false }
            if daysBeforeExpiry == previous?.daysBeforeExpiry { expirySent = previous?.expirySent }
        }

        fileprivate func due(_ item: Subscription, now: Date, calendar: Calendar) -> [Reminder] {
            var result = [Reminder]()
            if !usageSent, let percent = usagePercent, item.usageReached(percent) { result.append(.usage(percent)) }
            if let days = daysBeforeExpiry, let date = item.expiresAt, date != expirySent,
               let left = item.daysLeft(at: now, calendar: calendar), left <= days {
                result.append(.expiry(date, days: days))
            }
            return result
        }
    }

    public func daysLeft(at now: Date, calendar: Calendar = .current) -> Int? {
        guard let expiresAt else { return nil }
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                       to: calendar.startOfDay(for: expiresAt)).day
    }

    public func usageReached(_ percent: Int) -> Bool {
        guard let usage, usage.remaining != nil else { return false }
        return usage.used / usage.total >= Double(percent) / 100
    }

    public func dueReminders(at now: Date, calendar: Calendar = .current) -> [Reminder] {
        guard !isLocal else { return [] }
        return reminders?.due(self, now: now, calendar: calendar) ?? []
    }
}
