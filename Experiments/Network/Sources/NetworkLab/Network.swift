import CRoutes
import Foundation
import Network

func numeric(_ a: UnsafeMutablePointer<sockaddr>?) -> String? {
  guard let a, [AF_INET, AF_INET6].contains(Int32(a.pointee.sa_family)) else { return nil }
  var out = [CChar](repeating: 0, count: Int(NI_MAXHOST))
  guard
    getnameinfo(a, socklen_t(a.pointee.sa_len), &out, socklen_t(out.count), nil, 0, NI_NUMERICHOST)
      == 0
  else { return nil }
  return out.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
}
func interfaces(_ s: inout Snapshot, _ m: Mask) {
  s.times["interfaces"] = Date()
  var first: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&first) == 0 else {
    s.issues["interfaces"] = "unavailable"
    s.issues["addresses"] = "unavailable"
    return
  }
  defer { freeifaddrs(first) }
  var p = first
  var seen = Set<String>()
  while let a = p?.pointee {
    p = a.ifa_next
    let name = String(cString: a.ifa_name)
    let key = m.interface(name)
    if seen.insert(key).inserted {
      s.add(
        "interfaces", key,
        [
          "index": m.id("index", String(if_nametoindex(a.ifa_name))), "flags": String(a.ifa_flags),
          "up": String(a.ifa_flags & UInt32(IFF_UP) != 0),
          "running": String(a.ifa_flags & UInt32(IFF_RUNNING) != 0),
        ])
    }
    if let ip = numeric(a.ifa_addr) {
      var f = ["interface": key]
      if let mask = numeric(a.ifa_netmask) { f["mask"] = m.ip(mask) }
      if a.ifa_flags & UInt32(IFF_POINTOPOINT) != 0, let peer = numeric(a.ifa_dstaddr) {
        f["peer"] = m.ip(peer)
      }
      s.add("addresses", key + "/" + m.ip(ip), f)
    }
  }
}
private final class Buffer { var rows = [Route]() }
func routeFields(_ r: inout Route, _ m: Mask) -> (String, Fields) {
  let target = withUnsafeBytes(of: &r.target) {
    String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
  }
  let gw = withUnsafeBytes(of: &r.gateway) {
    String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
  }
  let scoped = r.flags & RTF_IFSCOPE != 0
  var key = (r.prefix == 0 ? "default" : m.ip(target)) + "/\(r.prefix)"
  var f = [
    "interface": m.index(r.index), "flags": String(r.flags), "scoped": String(scoped),
    "reject": String(r.flags & RTF_REJECT != 0), "blackhole": String(r.flags & RTF_BLACKHOLE != 0),
    "host": String(r.flags & RTF_HOST != 0), "viaGateway": String(r.flags & RTF_GATEWAY != 0),
    "gateway": gw.isEmpty ? "link-or-unknown" : m.ip(gw),
  ]
  if scoped { key += "@" + m.index(r.index) }
  if r.scope != 0 { key += "%" + m.index(r.scope) }
  if r.gatewayScope != 0 { f["gatewayScope"] = m.index(r.gatewayScope) }
  return (key, f)
}
func routing(_ s: inout Snapshot, _ m: Mask) {
  for v: Int32 in [4, 6] {
    let group = "routes\(v)"
    let query = "lookup\(v)"
    s.times[group] = Date()
    let b = Buffer()
    let e = routes(
      v,
      { row, ctx in
        if let row, let ctx {
          Unmanaged<Buffer>.fromOpaque(ctx).takeUnretainedValue().rows.append(row.pointee)
        }
      }, Unmanaged.passUnretained(b).toOpaque())
    if e != 0 { s.issues[group] = "errno-\(e)" }
    var omitted = 0
    for var row in b.rows {
      if row.flags & (RTF_LLINFO | RTF_WASCLONED) != 0 {
        omitted += 1
        continue
      }
      let (key, f) = routeFields(&row, m)
      s.add(group, key, f)
    }
    s.add("volatile", group, ["omitted": String(omitted)])
    s.times[query] = Date()
    var r = Route()
    let err = lookup(v, &r)
    if err == 0 {
      let (key, f) = routeFields(&r, m)
      s.add(query, "documentation", f.merging(["matched": key]) { a, _ in a })
    } else {
      s.issues[query] = "errno-\(err)"
    }
  }
}
func pathFields(_ path: NWPath, _ m: Mask) -> Fields {
  [
    "satisfied": String(path.status == .satisfied), "v4": String(path.supportsIPv4),
    "v6": String(path.supportsIPv6),
    "dns": String(path.supportsDNS),
    "available": path.availableInterfaces.map { m.interface($0.name) }.joined(separator: ","),
    "wifi": String(path.usesInterfaceType(.wifi)),
    "wired": String(path.usesInterfaceType(.wiredEthernet)),
  ]
}
func samplePath() -> NWPath? {
  let monitor = NWPathMonitor()
  let ready = DispatchSemaphore(value: 0)
  monitor.pathUpdateHandler = { _ in ready.signal() }
  monitor.start(queue: DispatchQueue.global())
  defer { monitor.cancel() }
  return ready.wait(timeout: .now() + 1) == .success ? monitor.currentPath : nil
}
