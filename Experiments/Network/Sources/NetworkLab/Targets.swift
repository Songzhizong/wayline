import CRoutes
import Foundation

struct Target: Sendable {
  let label: String
  let ip: String
  let port: UInt16
  func identity(_ mask: Mask) -> String { mask.id("target", label + "/" + ip + "/" + String(port)) }

  static func parse(_ data: Data) throws -> [Target] {
    guard data.count <= 4096, let text = String(data: data, encoding: .utf8), !text.contains("\0")
    else { throw Failure.invalid }
    var seen = Set<String>()
    var result = [Target]()
    for row in text.split(whereSeparator: { $0.isNewline }) {
      let tokens = row.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
      guard let label = tokens.first, !label.hasPrefix("#") else { continue }
      guard tokens.count == 3, ["T1", "T2"].contains(label), seen.insert(label).inserted else {
        throw Failure.invalid
      }
      if tokens[1] == "-" && tokens[2] == "0" { continue }
      var addr = in_addr()
      let ip = tokens[1]
      guard inet_pton(AF_INET, ip, &addr) == 1, let port = UInt16(tokens[2]), port > 0,
        String(port) == tokens[2]
      else { throw Failure.invalid }
      let octets = ip.split(separator: ".").compactMap { UInt8($0) }
      guard octets.count == 4, octets.map(String.init).joined(separator: ".") == ip else {
        throw Failure.invalid
      }
      let a = octets[0]
      let b = octets[1]
      let c = octets[2]
      guard a > 0, a < 224, a != 127, !(a == 169 && b == 254),
        !result.contains(where: { $0.ip == ip })
      else { throw Failure.invalid }
      if label == "T1" {
        let reserved =
          a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
          || (a == 100 && (64...127).contains(b)) || (a == 198 && (18...19).contains(b))
          || (a == 192 && b == 0 && (c == 0 || c == 2)) || (a == 198 && b == 51 && c == 100)
          || (a == 203 && b == 0 && c == 113) || (a == 192 && b == 88 && c == 99)
        guard !reserved else { throw Failure.invalid }
      }
      result.append(Target(label: label, ip: ip, port: port))
    }
    guard seen.count == 2 else { throw Failure.invalid }
    return result.sorted { $0.label < $1.label }
  }
}

enum PrivateTargets {
  static func load(create: Bool = false, root: String = ".private") throws -> [Target] {
    if create && mkdir(root, 0o700) != 0 && errno != EEXIST { throw Failure.storage }
    let dir = open(root, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard dir >= 0 else { throw Failure.storage }
    defer { close(dir) }
    var st = stat()
    guard fstat(dir, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o777 == 0o700 else {
      throw Failure.storage
    }
    if create {
      let template = try Data(contentsOf: URL(fileURLWithPath: "Phase3/targets.example"))
      guard try Target.parse(template).isEmpty else { throw Failure.invalid }
      let fd = openat(
        dir, "targets.conf", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      if fd >= 0 {
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try h.write(contentsOf: template)
        try h.close()
      } else if errno != EEXIST {
        throw Failure.storage
      }
    }
    let fd = openat(dir, "targets.conf", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw Failure.storage }
    defer { close(fd) }
    guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o170777 == 0o100600,
      st.st_nlink == 1, st.st_size > 0, st.st_size <= 4096
    else { throw Failure.storage }
    var bytes = [UInt8](repeating: 0, count: 4097)
    let count = read(fd, &bytes, bytes.count)
    guard count == st.st_size else { throw Failure.storage }
    return try Target.parse(Data(bytes.prefix(count)))
  }
}

// Only the numeric value and kernel index cross the anonymous pipe. The helper
// reads mihomo’s interface-prefix cache and never opens a destination socket.
func prefixComparison(_ ip: String, _ index: Int32) -> String {
  let task = Process()
  let input = Pipe()
  let output = Pipe()
  task.executableURL = URL(fileURLWithPath: "GoProbe/run-local")
  task.arguments = ["paths", "compare"]
  task.standardInput = input
  task.standardOutput = output
  task.standardError = FileHandle.nullDevice
  do {
    try task.run()
    try input.fileHandleForWriting.write(contentsOf: Data("\(ip) \(index)\n".utf8))
    try input.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    let value = String(decoding: data, as: UTF8.self)
    if task.terminationStatus == 0 && ["match", "different", "unknown"].contains(value) {
      return value
    }
  } catch {}
  return "unavailable"
}
func targetRoutes(_ list: [Target], _ m: Mask, _ s: inout Snapshot) {
  s.times["targets"] = Date()
  for t in list {
    var r = Route()
    let group = "route." + t.label
    let code = lookupNumeric(4, t.ip, &r)
    guard code == 0, r.family == 4, r.index > 0 else {
      s.issues[group] = "lookup-unavailable"
      continue
    }
    let (prefix, fields) = routeFields(&r, m)
    var f = fields
    f["prefix"] = prefix
    f["mihomoPrefixVsKernel"] = prefixComparison(t.ip, r.index)
    f["index"] = m.id("index", String(r.index))
    f["identity"] = t.identity(m)
    f["activeTest"] = t.label == "T2" ? "blocked-no-independent-guard" : "not-authorized"
    s.add(group, "kernel", f)
  }
}

struct PathEpoch {
  private(set) var value = 0
  private(set) var uncertain = false
  mutating func note(_ source: String) {
    if source == "route-error" { uncertain = true }
    if [
      "route", "interface", "route-error", "IPv4", "IPv6", "Link", "path", "sleep", "wake",
      "configuration", "preferences",
    ].contains(source) {
      value += 1
    }
  }
}

func pathReview(_ base: Snapshot, _ current: Snapshot) throws -> [String: Fields] {
  guard base.session == current.session, base.schema == current.schema else {
    throw Failure.mismatch
  }
  var rows = [String: Fields]()
  for label in ["T1", "T2"] {
    let group = "route." + label
    guard let a = base.sections[group]?["kernel"], let b = current.sections[group]?["kernel"],
      base.issues[group] == nil, current.issues[group] == nil,
      let identity = a["identity"], identity == b["identity"]
    else {
      rows[label] = ["status": "unknown-or-changed-target"]
      continue
    }
    let iface = b["interface"] ?? ""
    let added =
      base.sections["interfaces"]?[iface] == nil && current.sections["interfaces"]?[iface] != nil
    let valid = b["reject"] == "false" && b["blackhole"] == "false" && !iface.hasPrefix("missingIF")
    let stable =
      current.state == "stable" && base.state == "stable" && current.issues.isEmpty
      && base.issues.isEmpty
    let sameWatch =
      base.listeners["watch"] != nil && base.listeners["watch"] == current.listeners["watch"]
    rows[label] = [
      "route": a == b ? "unchanged" : "changed",
      "interface": a["interface"] == b["interface"] ? "same-name" : "different-name",
      "evidence": !stable || !valid
        ? "uncertain"
        : added && iface.hasPrefix("tunnel-") ? "new-tunnel-candidate" : "no-new-tunnel-evidence",
      "epoch": sameWatch
        ? (base.listeners["epoch"] == current.listeners["epoch"] ? "same" : "revalidate")
        : "independent",
      "activeTest": label == "T2" ? "blocked-no-independent-guard" : "not-authorized",
    ]
  }
  return rows
}
