import Foundation
import SystemConfiguration

/// An event requests a fresh read. It never authorizes a write.
public final class MacProxyObserver {
    private let store: SCDynamicStore?
    private let preferences: SCPreferences?
    private let events: Events

    struct ChangeWindow {
        private var limit: DispatchTime?

        mutating func signal(at now: DispatchTime) -> DispatchTime {
            let deadline = limit ?? now + .seconds(5)
            limit = deadline
            return min(deadline, now + .milliseconds(750))
        }
    }

    // Both CF callbacks and the timer run on this private serial queue.
    private final class Events {
        let queue = DispatchQueue(label: "Wayline.proxy.changes")
        let timer: DispatchSourceTimer
        var window = ChangeWindow()

        init(_ changed: @escaping @Sendable () -> Void) {
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                self?.window = ChangeWindow()
                changed()
            }
            timer.resume()
        }

        func signal() {
            timer.schedule(deadline: window.signal(at: .now()))
        }
    }

    public init(_ changed: @escaping @Sendable () -> Void) {
        let events = Events(changed)
        self.events = events
        // CF owns the callback context through the last queued delivery.
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(events).toOpaque(),
            retain: { info in _ = Unmanaged<Events>.fromOpaque(info).retain(); return info },
            release: { info in Unmanaged<Events>.fromOpaque(info).release() }, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "Wayline" as CFString, { _, _, info in
            if let info { Unmanaged<Events>.fromOpaque(info).takeUnretainedValue().signal() }
        }, &context)
        if let store {
            let patterns = [
                "State:/Network/Global/(IPv4|IPv6|Proxies)$",
                "State:/Network/Service/[^/]+/(IPv4|IPv6|Proxies|DNS)$",
                "State:/Network/Interface/[^/]+/(Link|IPv4|IPv6|AirPort)$",
                "Setup:/Network/.*"
            ]
            if SCDynamicStoreSetNotificationKeys(store, nil, patterns as CFArray) {
                SCDynamicStoreSetDispatchQueue(store, events.queue)
            }
        }
        preferences = SCPreferencesCreate(nil, "Wayline" as CFString, nil)
        var prefsContext = SCPreferencesContext(version: 0, info: context.info, retain: context.retain,
                                                release: context.release, copyDescription: nil)
        if let preferences, SCPreferencesSetCallback(preferences, { _, _, info in
            if let info { Unmanaged<Events>.fromOpaque(info).takeUnretainedValue().signal() }
        }, &prefsContext) {
            SCPreferencesSetDispatchQueue(preferences, events.queue)
        }
    }

    deinit {
        if let store { SCDynamicStoreSetDispatchQueue(store, nil) }
        if let preferences { SCPreferencesSetDispatchQueue(preferences, nil) }
        events.timer.cancel()
    }
}
