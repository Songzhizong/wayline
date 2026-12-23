import Foundation

// A single synthetic network service. Missing keys represent absent settings.
struct Snapshot: Equatable {
    let service: String
    let epoch: Int
    var fields: [String:String]
}
struct Journal: Codable {
    let owner: UInt32
    let session: UUID
    let generation: Int
    let service: String
    let before: [String:String]
    let applied: [String:String]
    var deadline: Int?
    mutating func reconnect(uid: UInt32, id: UUID, revision: Int, now: Int, authenticated: Bool) -> Bool {
        guard authenticated, let deadline, now < deadline, owner == uid,
              id == session, revision == generation else { return false }
        self.deadline = nil
        return true
    }
    enum Event { case quit, tick, wake, coreLost, reboot, orphaned }
    func restore(_ event: Event, now: Int, current: inout Snapshot, canWrite: Bool = true) -> String {
        guard canWrite else { return "pending" }
        guard current.service == service, current.epoch == generation else { return "stale" }
        if event == .tick || event == .wake {
            guard let deadline, now >= deadline else { return "hold" }
        }
        var conflicts = false
        for (key, value) in applied {
            if current.fields[key] == value { current.fields[key] = before[key] }
            else if current.fields[key] != before[key] { conflicts = true }
        }
        return conflicts ? "conflict" : "done"
    }
}
@main enum Simulation {
    static func main() throws {
        let base = Journal(owner: 501, session: UUID(), generation: 7, service: "mock",
                           before: ["proxy":"A"], applied: ["proxy":"B","dns":"C"])
        let active = Snapshot(service: "mock", epoch: 7, fields: base.applied)
        let restored = Snapshot(service: "mock", epoch: 7, fields: base.before)
        var s = active
        for event in [Journal.Event.quit, .coreLost, .reboot, .orphaned] {
            s = active
            let replay = try JSONDecoder().decode(Journal.self, from: JSONEncoder().encode(base))
            precondition(replay.restore(event, now: 0, current: &s) == "done" && s == restored)
            precondition(replay.restore(event, now: 1, current: &s) == "done" && s == restored)
        }
        for delay in [0,3,10,30] {
            var j = base
            j.deadline = 100 + delay
            s = active
            precondition(j.restore(.wake, now: 99 + delay, current: &s) == "hold" && s == active)
            precondition(j.restore(.tick, now: 100 + delay, current: &s) == "done" && s == restored)
        }
        var j = base
        j.deadline = 110
        for (uid,id,gen,time,auth) in [(502,base.session,7,102,true),(501,UUID(),7,102,true),
            (501,base.session,6,102,true),(501,base.session,7,110,true),(501,base.session,7,101,false)] {
            precondition(!j.reconnect(uid: UInt32(uid), id: id, revision: gen, now: time, authenticated: auth))
        }
        precondition(j.reconnect(uid: 501, id: base.session, revision: 7, now: 105, authenticated: true))
        s = active
        precondition(j.restore(.tick, now: 140, current: &s) == "hold" && s == active)
        precondition(j.restore(.quit, now: 141, current: &s, canWrite: false) == "pending" && s == active)
        s.fields["proxy"] = "VPN"
        s.fields["extra"] = "other"
        precondition(j.restore(.quit, now: 142, current: &s) == "conflict")
        precondition(s.fields == ["proxy":"VPN","extra":"other"])
        for stale in [Snapshot(service: "other", epoch: 7, fields: active.fields),
                      Snapshot(service: "mock", epoch: 8, fields: active.fields)] {
            s = stale
            precondition(j.restore(.orphaned, now: 0, current: &s) == "stale" && s == stale)
        }
        print("PASS recovery replay, idempotence, deadlines, reconnect, revocation, conflicts, stale ownership")
    }
}
