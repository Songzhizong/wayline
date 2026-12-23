import Darwin
import WaylineApplication
import WaylineDomain

struct MacPortAvailabilityChecker: PortAvailabilityChecking {
    func checkTCP(port: Int, allowLan: Bool) -> PortAvailability {
        guard let number = UInt16(exactly: port), number > 0 else { return .denied }
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return .unknown }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = number.bigEndian
        address.sin_addr.s_addr = allowLan ? INADDR_ANY : INADDR_LOOPBACK.bigEndian
        // Match Go TCP listeners so TIME_WAIT after a protocol probe does not
        // prevent a restart. Never enable SO_REUSEPORT or accept any clients.
        var reuse: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return .unknown
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                if bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 { return .available }
                switch errno {
                case EADDRINUSE: return .occupied
                case EACCES, EPERM, EADDRNOTAVAIL: return .denied
                default: return .unknown
                }
            }
        }
    }
}
