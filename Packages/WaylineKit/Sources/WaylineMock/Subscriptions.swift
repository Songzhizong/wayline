import Foundation
import WaylineDomain

extension MockEngine {
    public static func subscriptions(now: Date = Date()) -> [Subscription] {
        func ago(_ hours: Double) -> Date { now.addingTimeInterval(-3600 * hours) }
        return [
            Subscription(name: "示例订阅 A", host: "a.example.org", artwork: .wave,
                         usage: .init(64, of: 200), expiry: "2027-03-31", history: [
                .init(ago(0.5), automatic: true, result: .downloaded(483)),
                .init(ago(12.5), automatic: true, result: .unchanged, previousSize: 481),
                .init(ago(24.5), automatic: false, result: .downloaded(481)),
                .init(ago(48), automatic: true, result: .timeout)
            ]),
            Subscription(name: "示例订阅 B", host: "b.example.org", artwork: .mountain,
                         usage: .init(68, of: 100), expiry: "2027-02-15", hours: 6, history: [
                .init(ago(1), automatic: true, result: .timeout),
                .init(ago(7), automatic: true, result: .downloaded(312))
            ]),
            Subscription(name: "示例订阅 C", host: "c.example.org", artwork: .leaf,
                         usage: .init(120, of: 500), automatic: false, history: [
                .init(ago(28), automatic: false, result: .downloaded(176))
            ])
        ]
    }

    public static func fetchSubscription(_ item: Subscription) async -> Subscription.Update.Result {
        try? await Task.sleep(for: .milliseconds(900))
        if item.host == "timeout.example.com" { return .timeout }
        if let size = item.sizeKB { return item.failed ? .downloaded(size) : .unchanged }
        return .downloaded(483)
    }
}
