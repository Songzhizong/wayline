import Foundation

final class Service: NSObject, NSXPCListenerDelegate, Probe {
    // Revision 3 marker for the existing UUID-only client.
    private let instance = "C0DE0003-DA03-" + UUID().uuidString.dropFirst(14)

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        guard c.effectiveUserIdentifier == ownerUID else { return false }
        c.setCodeSigningRequirement(requirement(clientID))
        c.exportedInterface = NSXPCInterface(with: Probe.self)
        c.exportedObject = self
        c.resume()
        return true
    }

    func ping(_ token: Int, reply: @escaping (Int) -> Void) { reply(token) }
    func status(reply: @escaping (String, Int, String) -> Void) { reply(labBuild, 1, instance) }
    func identity(reply: @escaping (Int32, UInt32, UInt32) -> Void) {
        reply(getpid(), getuid(), geteuid())
    }
}

@main enum Daemon {
    static func main() {
        guard getuid() == 0, geteuid() == 0 else { exit(77) }
        let service = Service()
        let listener = NSXPCListener(machServiceName: machName)
        listener.setConnectionCodeSigningRequirement(requirement(clientID))
        listener.delegate = service
        listener.resume()
        // Only short, stateless queries in this lab. Bound the process lifetime.
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { exit(0) }
        withExtendedLifetime((listener, service)) { dispatchMain() }
    }
}
