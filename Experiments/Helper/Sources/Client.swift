import Foundation

final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: String?
    private let ready = DispatchSemaphore(value: 0)
    func finish(_ value: String) {
        lock.withLock {
            if result == nil { result = value; ready.signal() }
        }
    }
    func wait(seconds: Int = 3) -> String {
        if ready.wait(timeout: .now() + .seconds(seconds)) == .timedOut { return "timeout" }
        return lock.withLock { result! }
    }
}

func call(_ connection: NSXPCConnection, seconds: Int = 3, _ send: (Probe, ResultBox) -> Void) -> String {
    let box = ResultBox()
    let proxy = connection.remoteObjectProxyWithErrorHandler { err in
        let error = err as NSError
        box.finish("error \(error.domain) \(error.code)")
    } as! Probe
    send(proxy, box)
    return box.wait(seconds: seconds)
}

@main enum Client {
    static func main() {
        guard getuid() != 0, geteuid() == getuid() else { exit(77) }
        let mode = CommandLine.arguments.dropFirst().first ?? "ok"
        let c = NSXPCConnection(serviceName: helperID)
        let invalid = ResultBox()
        c.invalidationHandler = { invalid.finish("invalidated") }
        c.interruptionHandler = { invalid.finish("interrupted") }
        c.remoteObjectInterface = NSXPCInterface(with: Probe.self)
        c.setCodeSigningRequirement(requirement(mode == "wrongID" ? appID : helperID,
            mode == "wrongLeaf" ? String(repeating: "0", count: 40) : leaf))
        c.resume()
        let status = call(c) { p, box in
            p.status { version, proto, instance in box.finish("\(version) \(proto) \(instance)") }
        }
        print("client=\(getpid()) build=\(buildVersion) status=\(status)")
        if mode == "reject" {
            guard status == "error NSCocoaErrorDomain 4097", invalid.wait() == "interrupted" else { exit(2) }
            c.invalidate()
            print("PASS interrupted before status reply")
            return
        }
        if mode == "wrongID" || mode == "wrongLeaf" {
            c.invalidate()
            guard status == "error NSCocoaErrorDomain 4102" else { exit(2) }
            print("PASS signature requirement failure")
            return
        }
        let fields = status.split(separator: " ")
        guard fields.count == 3, UUID(uuidString: String(fields[2])) != nil else { exit(3) }
        let expectedProtocol = mode == "mismatch" ? 2 : 1
        guard Int(fields[1]) == expectedProtocol else {
            c.invalidate()
            guard mode == "mismatch", fields[1] == "1" else { exit(3) }
            print("PASS incompatible protocol rejected before ping")
            return
        }
        guard mode != "mismatch", fields[0] == buildVersion else { exit(3) }
        if mode == "timeout" {
            let result = call(c) { p,b in p.ping(1) { b.finish(String($0)) } }
            c.invalidate()
            guard result == "timeout" else { exit(8) }
            print("PASS ping timed out")
            return
        }
        if mode == "restart" {
            let event = invalid.wait()
            print("restart event=\(event)")
            guard event == "interrupted" else { exit(9) }
            c.invalidate()
            let replacement = NSXPCConnection(serviceName: helperID)
            replacement.remoteObjectInterface = NSXPCInterface(with: Probe.self)
            replacement.setCodeSigningRequirement(requirement(helperID))
            replacement.resume()
            let start = ContinuousClock.now
            let newStatus = call(replacement, seconds: 20) { p,b in
                p.status { version, proto, instance in b.finish("\(version) \(proto) \(instance)") }
            }
            replacement.invalidate()
            print("restart wait=\(start.duration(to: .now)) reply=\(newStatus)")
            guard newStatus.hasPrefix("\(buildVersion) 1 "), newStatus != status else { exit(9) }
            print("PASS new instance after interruption: \(newStatus)")
            return
        }
        let identity = call(c) { p, box in
            p.identity { pid, uid, euid in
                box.finish(pid != getpid() && pid > 0 && uid == getuid() && euid == uid ? "pid=\(pid) uid=\(uid) euid=\(euid)" : "bad")
            }
        }
        print(identity)
        guard identity.hasPrefix("pid=") else { exit(4) }
        for i in 0..<1000 {
            guard call(c, { p,b in p.ping(i) { b.finish(String($0)) } }) == String(i) else { exit(5) }
        }
        let pending = (0..<32).map { _ in ResultBox() }
        for box in pending {
            let proxy = c.remoteObjectProxyWithErrorHandler { _ in box.finish("error") } as! Probe
            proxy.ping(42) { box.finish(String($0)) }
        }
        guard pending.allSatisfy({ $0.wait() == "42" }) else { exit(6) }
        c.invalidate()
        guard invalid.wait() == "invalidated" else { exit(7) }
        print("PASS 1000 sequential + 32 outstanding duplicate pings + invalidate")
    }
}
