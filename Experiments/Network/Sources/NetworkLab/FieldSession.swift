import CRoutes
import Foundation

// No field worker in the default distribution. Reading the private file,
// checking routes, and starting a session never initiate a TCP request.
struct FieldReading: Codable {
  let Mode: String, Epoch: Int, DurationMS: Int64, DialCalls: Int, Direct: Bool, Source: String,
    Bound: String, EndpointConfirmed: Bool
  func valid(_ mode: String, _ epoch: Int) -> Bool {
    Mode == mode && Epoch == epoch && DialCalls == 1 && Direct == (mode != "go")
      && !EndpointConfirmed
      && ["unknown", "ambiguous", "matches-route-address", "different-address"].contains(Source)
      && ["none", "loopback", "other", "unavailable"].contains(Bound)
  }
}
func fieldRoute(_ target: Target, _ mask: Mask) throws -> (Int32, Fields) {
  guard target.label == "T1" else { throw Failure.invalid }
  var r = Route()
  guard lookupNumeric(4, target.ip, &r) == 0, r.family == 4, r.index > 0,
    r.flags & (RTF_BLACKHOLE | RTF_REJECT) == 0,
    r.flags & RTF_UP != 0
  else { throw Failure.unavailable }
  let (prefix, fields) = routeFields(&r, mask)
  var row = fields
  row["matched"] = prefix
  row["index"] = mask.id("index", String(r.index))
  return (r.index, row)
}

func t1Session(_ store: Store) throws {
  guard let target = try PrivateTargets.load().first(where: { $0.label == "T1" }) else {
    throw Failure.invalid
  }
  let worker = URL(fileURLWithPath: ".build/phase3/approved-t1")
  guard FileManager.default.isExecutableFile(atPath: worker.path) else { throw Failure.unavailable }
  let home = URL(fileURLWithPath: ".build/phase3").appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(
    at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? FileManager.default.removeItem(at: home) }
  let child = Process()
  let input = Pipe()
  let output = Pipe()
  child.currentDirectoryURL = home
  child.executableURL = worker
  child.arguments = ["approved-T1"]
  child.environment = [
    "LAB_T1": "1", "HOME": home.path, "TMPDIR": home.path, "GODEBUG": "netdns=go",
    "PATH": "/usr/bin:/bin",
  ]
  child.standardInput = input
  child.standardOutput = output
  child.standardError = FileHandle.nullDevice
  try child.run()
  defer {
    try? input.fileHandleForWriting.close()
    if child.isRunning { child.terminate() }
    child.waitUntilExit()
  }
  func send(_ line: String) throws {
    try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
  }
  try send("\(target.ip):\(target.port)")
  var epoch = 0
  let session = String(UUID().uuidString.prefix(8))
  print(
    "T1 only. One connect per command: go, adapter, socks, http. epoch after transition. quit to stop."
  )
  var attempt = 0
  while attempt < 12, let mode = readLine() {
    if mode == "quit" { break }
    if mode == "epoch" {
      epoch += 1
      continue
    }
    guard ["go", "adapter", "socks", "http"].contains(mode),
      try PrivateTargets.load().contains(where: {
        $0.identity(store.mask) == target.identity(store.mask)
      })
    else { throw Failure.invalid }
    let before = try fieldRoute(target, store.mask)
    Thread.sleep(forTimeInterval: 0.3)
    guard try fieldRoute(target, store.mask).1 == before.1 else { throw Failure.unavailable }
    attempt += 1
    var snap = Snapshot(store.mask)
    snap.add("T1", "before", before.1)
    try send("\(mode) \(before.0) \(epoch)")
    var data = Data()
    let fd = output.fileHandleForReading.fileDescriptor
    let limit = ProcessInfo.processInfo.systemUptime + 6
    while data.count < 2048 {
      var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ms = Int32(max(0, (limit - ProcessInfo.processInfo.systemUptime) * 1000))
      var byte: UInt8 = 0
      guard ms > 0, poll(&p, 1, ms) > 0, read(fd, &byte, 1) == 1 else { throw Failure.unavailable }
      if byte == 10 { break }
      data.append(byte)
    }
    let row = try JSONDecoder().decode(FieldReading.self, from: data)
    guard row.valid(mode, epoch) else { throw Failure.invalid }
    let after = try? fieldRoute(target, store.mask)
    snap.add("T1", "after", after?.1 ?? [:])
    let unchanged = after?.1 == before.1
    snap.add(
      "T1", "socket",
      [
        "target": target.identity(store.mask), "mode": mode, "epoch": String(epoch),
        "source": row.Source, "bound": row.Bound, "durationMS": String(row.DurationMS),
        "routeUnchanged": String(unchanged), "remoteEvidence": "unknown",
      ])
    snap.end = Date()
    let label = "T1-" + session + "-\(attempt)"
    try store.save(snap, label)
    print(label, row.Source, row.Bound, "routeUnchanged", unchanged)
    if !unchanged || row.Source == "different-address" { break }
  }
}
