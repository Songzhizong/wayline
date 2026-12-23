import Foundation
import SystemConfiguration

typealias Dict = [String: Any]
func proxy(_ d: Dict, _ m: Mask) -> Fields {
  var f = Fields()
  for k in [
    "HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable",
    "ExcludeSimpleHostnames",
  ] {
    if let v = d[k] as? NSNumber { f[k] = String(v.boolValue) }
  }
  for k in [
    "HTTPProxy", "HTTPSProxy", "SOCKSProxy", "HTTPPort", "HTTPSPort", "SOCKSPort",
    "ProxyAutoConfigURLString", "ProxyAutoConfigJavaScript",
  ] {
    if let v = d[k] { f[k] = m.id("setting", String(describing: v)) }
  }
  if let list = d["ExceptionsList"] as? [String] {
    f["exceptions"] = list.map { m.id("exception", $0) }.joined(separator: ",")
  }
  return f
}
func dns(_ d: Dict, _ m: Mask) -> Fields {
  var f = Fields()
  for k in ["SearchDomains", "SupplementalMatchDomains", "ServerAddresses"] {
    if let a = d[k] as? [String] {
      f[k] = a.map { k == "ServerAddresses" ? m.ip($0) : m.domain($0) }.joined(separator: ",")
    }
  }
  if let v = d["DomainName"] as? String { f["domain"] = m.domain(v) }
  if let v = d["InterfaceName"] as? String { f["interface"] = m.interface(v) }
  for k in ["SearchOrder", "ServerPort", "SupplementalMatchDomainsNoSearch"] {
    if let v = d[k] as? NSNumber { f[k] = v.stringValue }
  }
  if let orders = d["SupplementalMatchOrders"] as? [NSNumber] {
    f["orders"] = orders.map(\.stringValue).joined(separator: ",")
  }
  return f
}
func services(_ s: inout Snapshot, _ m: Mask) {
  s.times["preferences"] = Date()
  if let p = SCPreferencesCreate(nil, "NetworkLab" as CFString, nil),
    let set = SCNetworkSetCopyCurrent(p),
    let list = SCNetworkSetCopyServices(set) as? [SCNetworkService]
  {
    let order = SCNetworkSetGetServiceOrder(set) as? [String] ?? []
    for service in list {
      guard let id = SCNetworkServiceGetServiceID(service) as String? else {
        s.issues["services"] = "missingID"
        continue
      }
      let key = m.id("service", id)
      var f = [
        "enabled": String(SCNetworkServiceGetEnabled(service)),
        "order": order.firstIndex(of: id).map(String.init) ?? "unknown",
      ]
      if let name = SCNetworkServiceGetName(service) as String? { f["name"] = m.id("name", name) }
      if let i = SCNetworkServiceGetInterface(service) {
        if let b = SCNetworkInterfaceGetBSDName(i) as String? { f["interface"] = m.interface(b) }
        let t = SCNetworkInterfaceGetInterfaceType(i)
        f["type"] =
          t == kSCNetworkInterfaceTypeIEEE80211
          ? "wifi" : t == kSCNetworkInterfaceTypeEthernet ? "ethernet" : "other"
      }
      s.add("services", key, f)
      for (type, group) in [
        (kSCNetworkProtocolTypeProxies, "proxy.saved"), (kSCNetworkProtocolTypeDNS, "dns.saved"),
      ] {
        guard let proto = SCNetworkServiceCopyProtocol(service, type) else { continue }
        let d = SCNetworkProtocolGetConfiguration(proto) as? Dict
        var v = group.hasPrefix("dns") ? dns(d ?? [:], m) : proxy(d ?? [:], m)
        v["enabled"] = String(SCNetworkProtocolGetEnabled(proto))
        v["configured"] = String(d != nil)
        s.add(group, key, v)
      }
    }
  } else {
    for g in ["services", "dns.saved", "proxy.saved"] { s.issues[g] = "unavailable" }
  }
  s.times["dynamic"] = Date()
  guard let store = SCDynamicStoreCreate(nil, "NetworkLab" as CFString, nil, nil) else {
    for g in ["state", "dns.dynamic", "proxy.dynamic", "proxy.system"] {
      s.issues[g] = "unavailable"
    }
    return
  }
  if let d = SCDynamicStoreCopyProxies(store) as? Dict {
    s.add("proxy.system", "global", proxy(d, m))
    if let scoped = d["__SCOPED__"] as? [String: Dict] {
      for (name, value) in scoped { s.add("proxy.system", m.interface(name), proxy(value, m)) }
    }
  } else {
    s.issues["proxy.system"] = "unavailable"
  }
  guard
    let values = SCDynamicStoreCopyMultiple(store, nil, Array(patterns.prefix(2)) as CFArray)
      as? Dict
  else {
    for g in ["state", "dns.dynamic", "proxy.dynamic"] { s.issues[g] = "unavailable" }
    return
  }
  for (k, v) in values {
    let parts = k.components(separatedBy: "/")
    guard let d = v as? Dict, let kind = parts.last, parts.count >= 4 else { continue }
    let key = parts.count == 5 ? m.id("service", parts[3]) : "global"
    if kind == "DNS" {
      s.add("dns.dynamic", key, dns(d, m))
    } else if kind == "Proxies" {
      s.add("proxy.dynamic", key, proxy(d, m))
    } else {
      var f = Fields()
      for field in ["InterfaceName", "PrimaryInterface"] {
        if let name = d[field] as? String { f[field] = m.interface(name) }
      }
      if let id = d["PrimaryService"] as? String { f["primary"] = m.id("service", id) }
      if let router = d["Router"] as? String { f["router"] = m.ip(router) }
      if let ips = d["Addresses"] as? [String] {
        f["addresses"] = ips.map(m.ip).sorted().joined(separator: ",")
      }
      s.add("state", key + "." + kind, f)
    }
  }
}
let patterns = [
  "State:/Network/Global/(DNS|Proxies|IPv4|IPv6)$",
  "State:/Network/Service/[^/]+/(DNS|Proxies|IPv4|IPv6)$",
  "State:/Network/Interface/[^/]+/(Link|IPv4|IPv6)$", "Setup:/Network/.*",
]
