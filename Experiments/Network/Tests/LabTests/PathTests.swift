import CryptoKit
import Foundation
import Testing

@testable import NetworkLab

@Test func targetsStrict() throws {
  let valid = try Target.parse(Data("T1 - 0\nT2 192.0.2.7 7443\n".utf8))
  #expect(valid.count == 1 && valid.first?.label == "T2")
  #expect(try Target.parse(Data("T1 1.1.1.1 80\nT2 - 0".utf8)).count == 1)
  for input in [
    "T1 - 0", "T1 - 0\nT1 - 0\nT2 - 0", "T1 10.1.2.3 80\nT2 - 0",
    "T1 1.1.1.1 80\nT2 1.1.1.1 123",
  ] {
    #expect(throws: Failure.self) { try Target.parse(Data(input.utf8)) }
  }
  for value in [
    "- 443", "name.invalid 80", "127.0.0.1 80", "192.0.2.1 0", "10.0.0.1 -1", "10.0.0.1 65536",
    "10.0.0.1 80 81", "10.0.0.0/8 80", "169.254.1.1 80", "224.0.0.1 80", "::1 80", "010.0.0.1 80",
    "203.0.113.4\0bad 80",
  ] {
    #expect(throws: Failure.self) { try Target.parse(Data("T1 - 0\nT2 \(value)".utf8)) }
  }
}
@Test func privateStorage() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(
    at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? FileManager.default.removeItem(at: dir) }
  let path = dir.appendingPathComponent("targets.conf")
  try Data("T1 - 0\nT2 192.0.2.7 7443\n".utf8).write(to: path)
  #expect(chmod(path.path, 0o600) == 0)
  #expect(try PrivateTargets.load(root: dir.path).count == 1)
  #expect(chmod(path.path, 0o644) == 0)
  #expect(throws: Failure.self) { try PrivateTargets.load(root: dir.path) }
  #expect(chmod(path.path, 0o600) == 0)
  let copy = dir.appendingPathComponent("copy")
  try FileManager.default.moveItem(at: path, to: copy)
  try FileManager.default.createSymbolicLink(at: path, withDestinationURL: copy)
  #expect(throws: Failure.self) { try PrivateTargets.load(root: dir.path) }
}
@Test func lifecycle() throws {
  let m = Mask(key: SymmetricKey(size: .bits256))
  let target = Target(label: "T2", ip: "192.0.2.7", port: 7443)
  let identity = target.identity(m)
  #expect(identity != Target(label: "T2", ip: target.ip, port: 7444).identity(m))
  var a = Snapshot(m)
  a.state = "stable"
  a.listeners = ["watch": "test", "epoch": "0"]
  let f = ["interface": "if-a", "identity": identity, "reject": "false", "blackhole": "false"]
  a.add("route.T2", "kernel", f)
  var b = a
  b.add("interfaces", "tunnel-a", [:])
  b.sections["route.T2"]?["kernel"]?["interface"] = "tunnel-a"
  var epoch = PathEpoch()
  epoch.note("periodic")
  #expect(epoch.value == 0)
  epoch.note("interface")
  epoch.note("interface")
  b.listeners["epoch"] = String(epoch.value)
  let row = try pathReview(a, b)["T2"]
  #expect(row?["evidence"] == "new-tunnel-candidate")
  #expect(row?["activeTest"] == "blocked-no-independent-guard")
  var c = b
  c.listeners["epoch"] = "4"
  #expect(try pathReview(b, c)["T2"]?["epoch"] == "revalidate")
  c.issues["events"] = "loss"
  #expect(try pathReview(a, c)["T2"]?["evidence"] == "uncertain")
  c.sections["route.T2"]?["kernel"]?["identity"] = "changed"
  #expect(try pathReview(a, c)["T2"]?["status"] == "unknown-or-changed-target")
  #expect(!String(decoding: try encoded(b), as: UTF8.self).contains(target.ip))
  epoch.note("route-error")
  #expect(epoch.uncertain)
}
@Test func receiverScope() throws {
  let m = Mask(key: SymmetricKey(size: .bits256))
  let target = Target(label: "T2", ip: "192.0.2.7", port: 7443)
  #expect(throws: Failure.self) { try fieldRoute(target, m) }
  let row = FieldReading(
    Mode: "socks", Epoch: 2, DurationMS: 4, DialCalls: 1, Direct: true,
    Source: "matches-route-address", Bound: "none", EndpointConfirmed: false)
  #expect(row.valid("socks", 2))
  #expect(!row.valid("socks", 1))
  #expect(!row.valid("go", 2))
}
