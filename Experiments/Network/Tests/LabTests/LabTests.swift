import CryptoKit
import Foundation
import Testing

@testable import NetworkLab

private func mask() -> Mask { Mask(key: SymmetricKey(size: .bits256)) }
@Test func redaction() throws {
  let m = mask()
  let raw = "dept.example.invalid"
  let data: Dict = [
    "HTTPProxy": raw, "SOCKSPort": 45678, "HTTPEnable": 1, "ExceptionsList": [raw],
    "ProxyAutoConfigURLString": "https://" + raw + "/secret", "ProxyAutoConfigJavaScript": "secret",
    "Password": "secret",
  ]
  var s = Snapshot(m)
  s.add("proxy.saved", "sample", proxy(data, m))
  s.add(
    "dns.dynamic", "sample", dns(["ServerAddresses": ["192.0.2.3"], "SearchDomains": [raw]], m))
  let text = String(decoding: try encoded(s), as: UTF8.self)
  for value in [raw, "secret", "192.0.2.3", "https://", "Password"] {
    #expect(!text.contains(value))
  }
  #expect(proxy(data, m)["HTTPEnable"] == "true")
  #expect(m.id("a", raw) != m.id("b", raw))
  #expect(m.domain(raw) == m.domain("DEPT.EXAMPLE.INVALID."))
  #expect(m.domain(raw) != mask().domain(raw))
  #expect(m.ip("2001:db8::1") == m.ip("2001:0db8::1"))
  #expect(m.ip("fe80::1%en1") != m.ip("fe80::1%en2"))
}
@Test func resolverScopes() {
  let m = mask()
  var s = Snapshot(m)
  resolvers(
    """
    DNS configuration
    resolver #1
      domain : dept.example.invalid
      nameserver[0] : 192.0.2.3
      flags : Supplemental, Request A records
      order : 42
    DNS configuration (for scoped queries)
    resolver #1
      nameserver[0] : 2001:db8::1
      flags : Scoped
    """, &s, m)
  let d = s.sections["dns.resolvers"]
  #expect(d?.count == 2)
  #expect(d?["defaultView-1"]?["order"] == "42")
  #expect(d?["scoped-1"]?["servers"] == m.ip("2001:db8::1") + ",")
  #expect(d?["defaultView-1"]?["domain"] == m.domain("dept.example.invalid"))
}
@Test func unknownFormat() {
  let m = mask()
  var s = Snapshot(m)
  resolvers("opaque", &s, m)
  #expect(s.issues["dns.resolvers"] != nil)
}
@Test func differences() throws {
  let m = mask()
  var a = Snapshot(m)
  var b = Snapshot(m)
  a.add("services", "A", ["order": "1"])
  b.add("services", "A", ["order": "2"])
  a.add("services", "B", [:])
  b.add("services", "C", [:])
  #expect(try b.changes(from: a).count == 3)
  b.issues["services"] = "unavailable"
  let d = try b.changes(from: a)
  #expect(d.count == 1 && d[0].hasPrefix("?"))
  #expect(throws: Failure.self) { try b.changes(from: Snapshot(mask())) }
  #expect(try JSONDecoder().decode(Snapshot.self, from: encoded(a)).changes(from: a).isEmpty)
}
@Test func windows() {
  var w = Window()
  w.signal(0)
  w.signal(0.1)
  #expect(w.due == 0.35)
  #expect(w.finish(0.35, changed: true) == "sampling")
  #expect(w.finish(1.4, changed: false) == "sampling")
  #expect(w.finish(3.4, changed: false) == "stable")
  w.signal(10)
  w.signal(19.9)
  #expect(w.finish(20, changed: true) == "unsettled")
}
@Test func labels() {
  for s in ["../bad", "/tmp/a", "a.json", "a\n", "", String(repeating: "x", count: 65)] {
    #expect(!Store.valid(s))
  }
  #expect(Store.valid("A0_baseline-1"))
}
