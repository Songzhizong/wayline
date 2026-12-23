import Foundation
import SystemConfiguration

// Only the synchronous helper transaction waits here. A notification wakes a
// fresh read, never substitutes for matching the effective proxy dictionary.
enum ProxyPublication {
    static func wait(until matches: () -> Bool) -> Bool {
        if matches() { return true }
        let changed = DispatchSemaphore(value: 0)
        let deadline = DispatchTime.now() + .milliseconds(900)
        let store = observe(changed)
        defer { if let store { SCDynamicStoreSetDispatchQueue(store, nil) } }
        // Cover publication between the first read and observer registration.
        while !matches() {
            let now = DispatchTime.now()
            guard now < deadline else { return false }
            // Keep bounded fallback reads if the observer is unavailable or a notification is lost.
            _ = changed.wait(timeout: min(deadline, now + .milliseconds(75)))
        }
        return true
    }

    private static func observe(_ changed: DispatchSemaphore) -> SCDynamicStore? {
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(changed).toOpaque(),
            retain: { pointer in _ = Unmanaged<DispatchSemaphore>.fromOpaque(pointer).retain(); return pointer },
            release: { pointer in Unmanaged<DispatchSemaphore>.fromOpaque(pointer).release() }, copyDescription: nil)
        guard let store = SCDynamicStoreCreate(nil, "Wayline.proxy.publication" as CFString, { _, _, info in
            if let info { Unmanaged<DispatchSemaphore>.fromOpaque(info).takeUnretainedValue().signal() }
        }, &context),
        SCDynamicStoreSetNotificationKeys(store, [SCDynamicStoreKeyCreateProxies(nil)] as CFArray, nil),
        SCDynamicStoreSetDispatchQueue(store, .global(qos: .userInitiated)) else { return nil }
        return store
    }
}
