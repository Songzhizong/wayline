import Foundation

// Only fixed commands. Neither stderr nor raw stdout reaches the console or a file.
enum Diagnostic {
  case dns, proxy
  case table(Int)
  case route(Int)
  func run() -> String? {
    let p = Process()
    let pipe = Pipe()
    let path: String
    let args: [String]
    switch self {
    case .dns:
      path = "/usr/sbin/scutil"
      args = ["--dns"]
    case .proxy:
      path = "/usr/sbin/scutil"
      args = ["--proxy"]
    case .table(let v):
      path = "/usr/sbin/netstat"
      args = ["-rn", "-f", v == 4 ? "inet" : "inet6"]
    case .route(let v):
      path = "/sbin/route"
      args = ["-n", "get", v == 4 ? "-inet" : "-inet6", v == 4 ? "192.0.2.1" : "2001:db8::1"]
    }
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    let timeout = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    timeout.cancel()
    return p.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil
  }
}
func resolvers(_ text: String, _ s: inout Snapshot, _ m: Mask) {
  var group = "defaultView"
  var key = ""
  var f = Fields()
  var count = 0
  func flush(_ snap: inout Snapshot) {
    if !key.isEmpty {
      snap.add("dns.resolvers", key, f)
      count += 1
    }
    key = ""
    f = [:]
  }
  for raw in text.components(separatedBy: "\n") {
    let line = raw.trimmingCharacters(in: .whitespaces)
    if line.hasPrefix("DNS configuration") {
      flush(&s)
      group =
        line.contains("scoped") ? "scoped" : line.contains("service") ? "service" : "defaultView"
    } else if line.hasPrefix("resolver #"), let n = Int(line.dropFirst(10)) {
      flush(&s)
      key = group + "-\(n)"
    } else if !key.isEmpty, let i = line.firstIndex(of: ":") {
      let name = line[..<i].trimmingCharacters(in: .whitespaces)
      let v = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
      if name == "domain" {
        f["domain"] = m.domain(v)
      } else if name.hasPrefix("search domain[") {
        f["search", default: ""] += m.domain(v) + ","
      } else if name.hasPrefix("nameserver[") {
        f["servers", default: ""] += m.ip(v) + ","
      } else if name == "if_index", let a = v.split(separator: " ").first, let n = Int32(a) {
        f["interface"] = m.index(n)
      } else if ["order", "port", "timeout"].contains(name), let n = Int(v) {
        f[name] = String(n)
      } else if name == "flags" {
        f["flags"] = ["Supplemental", "Scoped", "Request A records", "Request AAAA records"].filter
        { v.contains($0) }.joined(separator: ",")
      } else if name == "options" {
        f["options"] = v == "mdns" ? "mdns" : m.id("options", v)
      } else if name == "reach" {
        f["reach"] = m.id("reach", v)
      }
    }
  }
  flush(&s)
  if count == 0 && !text.contains("No DNS configuration") {
    s.issues["dns.resolvers"] = "unrecognized"
  }
}
func resolverFiles(_ s: inout Snapshot, _ m: Mask) {
  let dir = open("/etc/resolver", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
  if dir < 0 {
    if errno != ENOENT { s.issues["dns.files"] = "unavailable" }
    return
  }
  defer { close(dir) }
  guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/etc/resolver") else {
    s.issues["dns.files"] = "unavailable"
    return
  }
  for name in names where !name.hasPrefix(".") {
    var st = stat()
    guard fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & 0o170000 == 0o100000,
      st.st_size <= 65536
    else {
      s.issues["dns.files"] = "skipped"
      continue
    }
    let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else {
      s.issues["dns.files"] = "unreadable"
      continue
    }
    defer { close(fd) }
    var buf = [UInt8](repeating: 0, count: 65537)
    let n = read(fd, &buf, 65537)
    guard n == st.st_size else {
      s.issues["dns.files"] = "partial"
      continue
    }
    var f = Fields()
    for line in String(decoding: buf.prefix(n), as: UTF8.self).split(separator: "\n") {
      let a = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
      guard a.count >= 2 else { continue }
      switch a[0] {
      case "nameserver": f["servers", default: ""] += m.ip(a[1]) + ","
      case "domain": f["domain"] = m.domain(a[1])
      case "search": f["search"] = a.dropFirst().map(m.domain).joined(separator: ",")
      case "search_order", "port": if let value = Int(a[1]) { f[a[0]] = String(value) }
      default: break
      }
    }
    s.add("dns.files", m.domain(name), f)
  }
}

func verify(_ s: Snapshot, _ m: Mask) -> Fields {
  var out = Fields()
  for v in [4, 6] {
    let group = "routes\(v)"
    if let text = Diagnostic.table(v).run(), text.contains("Destination"), s.issues[group] == nil {
      let defaults = text.split(separator: "\n").filter {
        $0.split(whereSeparator: { $0.isWhitespace }).first == "default"
      }.count
      out[group] =
        defaults == (s.sections[group] ?? [:]).keys.filter { $0.hasPrefix("default/") }.count
        ? "default-count-agrees" : "default-count-differs"
    } else {
      out[group] = "unavailable"
    }
    let q = "lookup\(v)"
    if let text = Diagnostic.route(v).run(),
      let line = text.components(separatedBy: "\n").first(where: { $0.contains("interface:") }),
      let value = s.sections[q]?["documentation"]?["interface"]
    {
      let name = line.components(separatedBy: ":").last!.trimmingCharacters(in: .whitespaces)
      out[q] = value == m.interface(name) ? "interface-agrees" : "interface-differs"
    } else {
      out[q] = "unavailable"
    }
  }
  if let raw = Diagnostic.proxy.run(), let current = s.sections["proxy.system"]?["global"] {
    var flags = Fields()
    for line in raw.components(separatedBy: "\n")
    where line.hasPrefix("  ") && !line.hasPrefix("   ") {
      let a = line.split(separator: " ").map(String.init)
      if a.count == 3
        && [
          "HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable",
          "ProxyAutoDiscoveryEnable",
        ].contains(a[0])
      {
        flags[a[0]] = String(a[2] == "1")
      }
    }
    let native = current.filter { $0.key.hasSuffix("Enable") }
    out["proxy"] =
      flags == native ? (flags.isEmpty ? "both-no-flags" : "flags-agree") : "flags-differ"
  } else {
    out["proxy"] = "unavailable"
  }
  let servers = Set(
    (s.sections["dns.resolvers"] ?? [:]).values.flatMap {
      ($0["servers"] ?? "").split(separator: ",")
    })
  let dynamic = Set(
    (s.sections["dns.dynamic"] ?? [:]).values.flatMap {
      ($0["ServerAddresses"] ?? "").split(separator: ",")
    })
  out["dns"] =
    servers.isEmpty || dynamic.isEmpty
    ? "insufficient" : servers == dynamic ? "server-sets-agree" : "different-views"
  if let first = s.sections["dns.resolvers"]?["defaultView-1"]?["servers"],
    let global = s.sections["dns.dynamic"]?["global"]?["ServerAddresses"]
  {
    out["dns.global-vs-first"] =
      first.split(separator: ",") == global.split(separator: ",")
      ? "ordered-servers-agree" : "different-views"
  } else {
    out["dns.global-vs-first"] = "insufficient"
  }
  return out
}
