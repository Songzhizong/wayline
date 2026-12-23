import Foundation
import ServiceManagement

func describe(_ status: SMAppService.Status) -> String {
    switch status {
    case .notRegistered: "notRegistered"
    case .enabled: "enabled"
    case .requiresApproval: "requiresApproval"
    case .notFound: "notFound"
    @unknown default: "unknown"
    }
}

func probe() {
    let connection = NSXPCConnection(machServiceName: machName, options: .privileged)
    connection.remoteObjectInterface = NSXPCInterface(with: Probe.self)
    connection.setCodeSigningRequirement(requirement(daemonID))
    connection.resume()
    let remote = connection.remoteObjectProxyWithErrorHandler { error in
        print("XPC error \((error as NSError).domain) \((error as NSError).code)")
        exit(69)
    } as! Probe
    let done = DispatchSemaphore(value: 0)
    let nonce = Int.random(in: 1...Int(Int32.max))
    remote.status { build, proto, instance in
        guard build == labBuild, proto == 1, UUID(uuidString: instance) != nil else { exit(76) }
        print("build=\(build) protocol=\(proto) instance=\(instance)")
        remote.identity { pid, uid, euid in
            guard pid > 1, pid == connection.processIdentifier, uid == 0, euid == 0,
                  connection.effectiveUserIdentifier == 0 else { exit(77) }
            print("pid=\(pid) uid=\(uid) euid=\(euid)")
            remote.ping(nonce) { echo in
                guard echo == nonce else { exit(76) }
                done.signal()
            }
        }
    }
    guard done.wait(timeout: .now() + 20) == .success else { exit(75) }
    connection.invalidate()
    print("ping OK client-revision=2")
}

@main enum Manager {
    static func main() {
        guard getuid() == ownerUID, geteuid() == ownerUID, ownerUID != 0,
              Bundle.main.bundleIdentifier == clientID else { exit(77) }
        let service = SMAppService.daemon(plistName: daemonID + ".plist")
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            switch args {
            case [], ["status"]:
                print(describe(service.status))
            case ["probe"]:
                guard service.status == .enabled else { exit(69) }
                probe()
            // Separate opt-in for a first experiment when BTM has no record.
            // Never infer that an arbitrary .notFound means .notRegistered.
            case ["first-attempt", "--confirm-missing-record", "local.wayline.helperlab.c.daemon"]:
                guard service.status == .notFound else { exit(65) }
                try service.register()
                print(describe(service.status))
            case ["register", "--confirm", "local.wayline.helperlab.c.daemon"]:
                guard service.status == .notRegistered else { exit(65) }
                try service.register()
                print(describe(service.status))
            case ["unregister", "--confirm", "local.wayline.helperlab.c.daemon"]:
                guard [.enabled, .requiresApproval].contains(service.status) else { exit(65) }
                service.unregister { error in
                    if let error {
                        print("unregister error \((error as NSError).domain) \((error as NSError).code)")
                        exit(1)
                    }
                    let final = SMAppService.daemon(plistName: daemonID + ".plist").status
                    print(describe(final))
                    exit(final == .notRegistered ? 0 : 1)
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 30) { exit(75) }
                dispatchMain()
            default:
                print("Read-only default: status. Mutation requires exact action and confirmation.")
                exit(64)
            }
        } catch {
            print("SM error \((error as NSError).domain) \((error as NSError).code) status=\(describe(service.status))")
            exit(1)
        }
    }
}
