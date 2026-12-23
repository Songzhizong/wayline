import Darwin
import Foundation

// No hostname lookup. One-shot echo on a kernel-assigned loopback port.
func exchange(_ kind: Int32) -> Bool {
  let server = socket(AF_INET, kind, 0)
  guard server >= 0 else { return false }
  defer { close(server) }
  var a = sockaddr_in()
  a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  a.sin_family = UInt8(AF_INET)
  a.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
  var size = socklen_t(a.sin_len)
  return withUnsafeMutablePointer(to: &a) { p in
    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
      guard bind(server, sa, size) == 0, getsockname(server, sa, &size) == 0 else { return false }
      if kind == SOCK_STREAM && listen(server, 1) != 0 { return false }
      let client = socket(AF_INET, kind, 0)
      guard client >= 0 else { return false }
      defer { close(client) }
      guard connect(client, sa, size) == 0 else { return false }
      let peer = kind == SOCK_STREAM ? accept(server, nil, nil) : server
      guard peer >= 0 else { return false }
      defer { if peer != server { close(peer) } }
      var value: UInt8 = 73
      var buffer: UInt8 = 0
      guard send(client, &value, 1, 0) == 1,
        recv(peer, &buffer, 1, 0) == 1, buffer == value
      else { return false }
      if kind == SOCK_DGRAM {
        guard getsockname(client, sa, &size) == 0, connect(peer, sa, size) == 0 else {
          return false
        }
      }
      return send(peer, &buffer, 1, 0) == 1 && recv(client, &value, 1, 0) == 1 && value == 73
    }
  }
}

guard getenv("LAB_LOCAL") != nil else { exit(2) }
alarm(6)
var hints = addrinfo()
hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
hints.ai_family = AF_INET
var result: UnsafeMutablePointer<addrinfo>?
let numeric = getaddrinfo("127.0.0.1", "0", &hints, &result) == 0 && result != nil
if let result { freeaddrinfo(result) }
let tcp = exchange(SOCK_STREAM)
let udp = exchange(SOCK_DGRAM)
print(#"{"Case":"A1","Result":"numeric-only","Events":[],"Pass":\#(numeric)}"#)
print(#"{"Case":"D01","Result":"tcp-echo","Events":[],"Pass":\#(tcp)}"#)
print(#"{"Case":"D06-native","Result":"udp-echo","Events":[],"Pass":\#(udp)}"#)
