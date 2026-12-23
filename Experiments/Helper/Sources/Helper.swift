import Foundation

final class Endpoint: NSObject, NSXPCListenerDelegate, Probe {
    let instance = UUID().uuidString
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        guard geteuid() != 0, c.effectiveUserIdentifier == geteuid() else { return false }
        #if CONTROL
        c.setCodeSigningRequirement(requirement("local.wayline.helperlab.testclient"))
        #else
        c.setCodeSigningRequirement(requirement(appID))
        #endif
        c.exportedInterface = NSXPCInterface(with: Probe.self)
        c.exportedObject = self
        c.resume()
        return true
    }
    func ping(_ token: Int, reply: @escaping (Int) -> Void) {
        #if SLOW
        Thread.sleep(forTimeInterval: 4)
        #endif
        reply(token)
    }
    func identity(reply: @escaping (Int32, UInt32, UInt32) -> Void) {
        reply(getpid(), getuid(), geteuid())
    }
    func status(reply: @escaping (String, Int, String) -> Void) {
        reply(buildVersion, 1, instance)
        #if RESTART
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { exit(0) }
        #endif
    }
}
@main enum Helper {
    static func main() {
        guard getuid() != 0, geteuid() == getuid() else { exit(77) }
        let endpoint = Endpoint()
        let listener = NSXPCListener.service()
        listener.delegate = endpoint
        withExtendedLifetime(endpoint) { listener.resume() }
    }
}
