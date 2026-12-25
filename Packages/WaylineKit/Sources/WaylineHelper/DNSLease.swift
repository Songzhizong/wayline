import Foundation
import SystemConfiguration
import WaylineProxyService

/// Closing the dynamic store session removes only our transient registration.
/// Nothing is written to a network service, /etc/resolv.conf or /etc/hosts.
final class DNSLease: @unchecked Sendable {
    private let gate = NSLock()
    private let owner: ListenerOwner
    private var active: (UUID, Int32, Int, SCDynamicStore, ContinuousClock.Instant)?
    private var drained: ContinuousClock.Instant?
    init(owner: ListenerOwner) { self.owner = owner }

    func update(id: UUID, pid: Int32, port: Int) -> Int {
        gate.withLock {
            guard active == nil || active?.0 == id else { return HelperFailure.busy.rawValue }
            if port == 0 { active = nil; return 0 }
            guard (1024...65535).contains(port), pid > 1, drained.map({ $0 < .now }) ?? true,
                  owner.ownsDNS(pid, port: port) else {
                active = nil
                return HelperFailure.identity.rawValue
            }
            let key = MacDNS.key as CFString
            if let (session, process, bound, store, deadline) = active {
                guard pid == process, bound == port, deadline > .now,
                      let current = SCDynamicStoreCopyValue(store, key) as? [String:Any],
                      current["ServerPort"] as? Int == port, current["ServerAddresses"] as? [String] == ["127.0.0.1"]
                else { active = nil; return HelperFailure.changed.rawValue }
                active = (session, pid, port, store, .now + .seconds(12))
                return 0
            }
            guard (try? MacDNS.current().conflict) == false else { return HelperFailure.conflict.rawValue }
            let dns: [String:Any] = ["ServerAddresses":["127.0.0.1"], "ServerPort":port,
                "SupplementalMatchDomains":[""], "SupplementalMatchOrders":[100],
                "SupplementalMatchDomainsNoSearch":1, "ServerTimeout":4]
            guard let store = SCDynamicStoreCreate(nil, "Wayline DNS" as CFString,nil,nil),
                  SCDynamicStoreAddTemporaryValue(store,key,dns as CFDictionary) else {
                return HelperFailure.publication.rawValue
            }
            active = (id,pid,port,store,.now + .seconds(12))
            return 0
        }
    }

    func tick() {
        gate.withLock {
            guard let (_,pid,port,_,deadline) = active else { return }
            if deadline <= .now || !owner.ownsDNS(pid, port: port) { active = nil }
        }
    }
    var idle: Bool { gate.withLock { active == nil } }
    func drain() -> Bool {
        gate.withLock {
            if active != nil { return false }
            drained = .now + .seconds(60)
            return true
        }
    }
}
