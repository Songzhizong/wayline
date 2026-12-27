import Darwin
import Foundation

/// Only offer a replacement when the saved and published proxy endpoints agree.
/// Port ownership is checked separately by HelperLease before every start.
struct LocalProxyConflict: Error, Equatable {
    let service: String
    let ports: [String: Int]
    let reason: HelperFailure

    init?(service: String, saved: ProxySnapshot, published: [String: Any], plan: ProxyPlan) {
        guard saved.enabled, let values = saved.configuration,
              let ports = Self.endpoints(values), !ports.isEmpty,
              Self.endpoints(published) == ports else { return nil }
        let targets = ["HTTP": plan.http, "HTTPS": plan.https, "SOCKS": plan.socks].compactMapValues { $0 }
        guard ports.keys.allSatisfy({ targets[$0] != nil }) else { return nil }
        self.service = service
        self.ports = ports
        if ports.allSatisfy({ targets[$0.key] == $0.value }) {
            reason = .matchingProxy
        } else {
            // Never restore a mixture of our own and another application's endpoints.
            let others = Set(ports.values)
            guard others.isDisjoint(with: targets.values) else { return nil }
            let states = others.map(Self.unused)
            if states.allSatisfy({ $0 == true }) { reason = .unusedProxy }
            else if states.allSatisfy({ $0 == false }) { reason = .otherProxy }
            else { return nil }
        }
    }

    private static func endpoints(_ values: [String: Any]) -> [String: Int]? {
        var result = [String: Int]()
        for name in ProxySnapshot.proxyKeys {
            guard let value = values[name + "Enable"] else { continue }
            guard let flag = value as? NSNumber else { return nil }
            if flag == 0 { continue }
            guard flag == 1, ["HTTP", "HTTPS", "SOCKS"].contains(name),
                  values[name + "Proxy"] as? String == "127.0.0.1",
                  let port = values[name + "Port"] as? Int, (1...65535).contains(port)
            else { return nil }
            result[name] = port
        }
        return result
    }

    // Exclusive bind only, without listening, connecting or SO_REUSEADDR.
    // A busy port is never treated as abandoned, even during TIME_WAIT.
    private static func unused(_ port: Int) -> Bool? {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                if bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 { return true }
                return errno == EADDRINUSE ? false : nil
            }
        }
    }

    func disabled(_ snapshot: ProxySnapshot) -> ProxySnapshot {
        var result = snapshot
        for name in ports.keys { result.configuration?[name + "Enable"] = 0 }
        return result
    }
}
