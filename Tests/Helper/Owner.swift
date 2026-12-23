import Foundation
import WaylineSystemProxy

@main enum OwnerTest {
    static func main() throws {
        guard getuid() != 0, CommandLine.arguments.count == 4 else { exit(64) }
        let owner = try ListenerOwner(uid: getuid())
        let ports = CommandLine.arguments.dropFirst().compactMap(Int.init)
        guard ports.count == 3 else { exit(64) }
        let plan = ProxyPlan(http: ports[0], https: ports[1], socks: ports[2],
                             services: nil, exceptions: [], simple: true)
        exit(owner.owns(plan) ? 0 : 1)
    }
}
