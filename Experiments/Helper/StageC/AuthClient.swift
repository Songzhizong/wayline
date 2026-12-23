import Foundation

// Only the three read-only selectors on the lab's fixed privileged endpoint.
@main enum AuthClient {
    static func main() {
        guard getuid() != 0, getuid() == geteuid(), CommandLine.arguments.count == 3 else { exit(64) }
        let mode = CommandLine.arguments[1], method = CommandLine.arguments[2]
        guard ["allow", "deny", "badServerID", "badServerLeaf"].contains(mode) else { exit(64) }
        print("pid=\(getpid()) uid=\(getuid()) mode=\(mode) method=\(method)")
        let c = NSXPCConnection(machServiceName: machName, options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: Probe.self)
        c.setCodeSigningRequirement(requirement(mode == "badServerID" ? clientID : daemonID,
                                               mode == "badServerLeaf" ? String(repeating: "0", count: 40) : leaf))
        c.resume()
        let remote = c.remoteObjectProxyWithErrorHandler { @Sendable err in
            let e = err as NSError
            print("XPC error \(e.domain) \(e.code)")
            guard e.domain == NSCocoaErrorDomain else { exit(69) }
            if mode == "deny", [4097,4099,4102].contains(e.code) { exit(0) }
            if mode.hasPrefix("badServer"), e.code == 4102 { exit(0) }
            exit(69)
        } as! Probe
        switch method {
        case "status":
            remote.status { build, proto, id in
                print("REPLY build=\(build) protocol=\(proto) instance=\(id)")
                exit(mode == "allow" && build == labBuild && proto == 1 && id.hasPrefix("C0DE0003-DA03-") ? 0 : 77)
            }
        case "identity":
            remote.identity { pid, uid, euid in
                print("REPLY pid=\(pid) uid=\(uid) euid=\(euid)")
                exit(mode == "allow" && uid == 0 && euid == 0 && pid == c.processIdentifier && c.effectiveUserIdentifier == 0 ? 0 : 77)
            }
        case "ping":
            let token = Int.random(in: 1...Int(Int32.max))
            remote.ping(token) { value in
                print("REPLY ping match=\(value == token)")
                exit(mode == "allow" && value == token ? 0 : 77)
            }
        default: exit(64)
        }
        withExtendedLifetime(c) {
            Thread.sleep(forTimeInterval: 4)
            print("TIMEOUT")
            exit(75)
        }
    }
}
