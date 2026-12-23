import Testing
import WaylineApplication
import WaylineDomain
import WaylineMock

@Test @MainActor func subscriptionSelection() {
    let items = MockEngine.subscriptions()
    let store = SubscriptionStore(items: items) { _ in .timeout }
    store.select(items[1].id)
    store.remove(items[1].id)
    #expect(store.selected?.name == items[2].name)
    store.remove(items[2].id)
    #expect(store.selected?.name == items[0].name)
    store.remove(items[0].id)
    #expect(store.selected == nil)
    store.add(Subscription(name: "New", host: "new.example.com"))
    #expect(store.selected?.name == "New")
}

@Test @MainActor func scheduledUpdates() async throws {
    let items = MockEngine.subscriptions()
    let store = SubscriptionStore(items: items) { _ in .timeout }
    store.refreshDue(at: .now)
    #expect(store.busy.isEmpty)
    store.refreshDue(at: .now.addingTimeInterval(12 * 3600))
    #expect(store.busy.count == 2)
    store.refresh(items[0].id)
    store.remove(items[1].id)
    for _ in 0..<100 where !store.busy.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
    #expect(store.busy.isEmpty)
    #expect(store.items.count == 2)
    #expect(store.selected?.failed == true)
    #expect(store.selected?.sizeKB == 483)
    #expect(store.selected?.history.count == items[0].history.count + 1)
    #expect(store.selected?.history.first?.automatic == true)
}
