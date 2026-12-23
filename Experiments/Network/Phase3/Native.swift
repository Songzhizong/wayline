import Darwin
import Foundation
import Network

// Use only the numeric loopback address. Successful accept verifies arrival.
func verifyNW() -> Bool {
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  guard fd >= 0 else { return false }
  defer { close(fd) }
  var addr = sockaddr_in()
  addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  addr.sin_family = UInt8(AF_INET)
  addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
  var size = socklen_t(addr.sin_len)
  let ready = withUnsafeMutablePointer(to: &addr) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
      bind(fd, p, size) == 0 && listen(fd, 1) == 0 && getsockname(fd, p, &size) == 0
    }
  }
  guard ready, let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: addr.sin_port)) else {
    return false
  }
  let done = DispatchSemaphore(value: 0)
  let client = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
  client.stateUpdateHandler = { state in
    if case .ready = state { done.signal() }
  }
  client.start(queue: .global())
  defer { client.cancel() }
  guard done.wait(timeout: .now() + 3) == .success else { return false }
  var peer = sockaddr_in()
  let accepted = withUnsafeMutablePointer(to: &peer) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &size) }
  }
  guard accepted >= 0 else { return false }
  defer { close(accepted) }
  return peer.sin_addr.s_addr == INADDR_LOOPBACK.bigEndian
}
alarm(6)
guard getenv("LAB_LOCAL") != nil, verifyNW() else { exit(1) }
print("NW loopback accepted")
