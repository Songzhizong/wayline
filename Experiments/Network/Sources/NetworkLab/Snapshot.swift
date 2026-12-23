import CryptoKit
import Foundation

enum Failure: Error { case invalid, storage, mismatch, unavailable }
struct Mask {
  let key: SymmetricKey
  func id(_ type: String, _ value: String) -> String {
    let bytes = HMAC<SHA256>.authenticationCode(for: Data((type + "\0" + value).utf8), using: key)
    return type + "-" + bytes.prefix(12).map { String(format: "%02x", $0) }.joined()
  }
  func ip(_ raw: String) -> String {
    let parts = raw.split(separator: "%", maxSplits: 1)
    let addr = String(parts.first ?? "")
    var v4 = in_addr()
    var v6 = in6_addr()
    let token: String
    if inet_pton(AF_INET, addr, &v4) == 1 {
      token = id("v4", Data(bytes: &v4, count: 4).base64EncodedString())
    } else if inet_pton(AF_INET6, addr, &v6) == 1 {
      token = id("v6", Data(bytes: &v6, count: 16).base64EncodedString())
    } else {
      return id("unknown", raw)
    }
    return parts.count == 2 ? token + "%" + interface(String(parts[1])) : token
  }
  func interface(_ name: String) -> String {
    id(name.hasPrefix("utun") ? "tunnel" : "if", name)
  }
  func index(_ i: Int32) -> String {
    var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
    if i > 0, let ptr = if_indextoname(UInt32(i), &buf) { return interface(String(cString: ptr)) }
    return id("missingIF", String(i))
  }
  func domain(_ s: String) -> String {
    let d = s.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    return d.isEmpty ? "root" : d == "local" ? "local" : id("domain", d)
  }
}

typealias Fields = [String: String]
struct Snapshot: Codable {
  var schema = 1
  let session: String
  var start = Date()
  var end = Date()
  var times = [String: Date]()
  var sections = [String: [String: Fields]]()
  var issues = Fields()
  var eventTimes = [String: [Date]]()
  var state = "single"
  var events = [String: Int](), listeners = Fields()
  init(_ mask: Mask) { session = mask.id("session", "v1") }
  mutating func add(_ group: String, _ key: String, _ values: Fields) {
    var k = key
    var n = 1
    while sections[group]?[k] != nil {
      n += 1
      k = key + "#\(n)"
    }
    sections[group, default: [:]][k] = values
  }
  func changes(from old: Snapshot) throws -> [String] {
    guard session == old.session, schema == old.schema else { throw Failure.mismatch }
    var lines = [String]()
    for group in Set(sections.keys).union(old.sections.keys).union(issues.keys).union(
      old.issues.keys
    ).sorted() {
      if issues[group] != nil || old.issues[group] != nil {
        if issues[group] != old.issues[group] {
          lines.append(
            "? \(group) \(old.issues[group] ?? "available") -> \(issues[group] ?? "available")")
        }
        continue
      }
      let a = old.sections[group] ?? [:]
      let b = sections[group] ?? [:]
      for k in Set(a.keys).union(b.keys).sorted() where a[k] != b[k] {
        if a[k] == nil {
          lines.append("+ \(group) \(k)")
        } else if b[k] == nil {
          lines.append("- \(group) \(k)")
        } else {
          for field in Set(a[k]!.keys).union(b[k]!.keys).sorted() where a[k]![field] != b[k]![field]
          {
            lines.append(
              "~ \(group) \(k) \(field) \(a[k]![field] ?? "absent") -> \(b[k]![field] ?? "absent")")
          }
        }
      }
    }
    return lines
  }
}

struct Store {
  let mask: Mask
  static func valid(_ name: String) -> Bool {
    name.range(of: "^[a-zA-Z0-9_-]{1,64}\\z", options: .regularExpression) != nil
  }
  init() throws {
    guard FileManager.default.fileExists(atPath: "Sources/NetworkLab/Snapshot.swift"),
      geteuid() != 0
    else { throw Failure.invalid }
    if mkdir(".lab", 0o700) != 0 && errno != EEXIST { throw Failure.storage }
    var st = stat()
    guard lstat(".lab", &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o170077 == 0o040000 else {
      throw Failure.storage
    }
    let path = ".lab/key"
    if !FileManager.default.fileExists(atPath: path) {
      let key = SymmetricKey(size: .bits256)
      try key.withUnsafeBytes {
        try Data($0).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
      }
    }
    guard lstat(path, &st) == 0, st.st_mode & 0o170077 == 0o100000, st.st_uid == geteuid(),
      st.st_size == 32
    else { throw Failure.storage }
    mask = Mask(key: SymmetricKey(data: try Data(contentsOf: URL(fileURLWithPath: path))))
  }
  func save(_ s: Snapshot, _ name: String) throws {
    guard Self.valid(name) else { throw Failure.invalid }
    try encoded(s).write(
      to: URL(fileURLWithPath: ".lab/\(name).json"), options: .withoutOverwriting)
  }
  func read(_ name: String) throws -> Snapshot {
    guard Self.valid(name) else { throw Failure.invalid }
    let s = try JSONDecoder().decode(
      Snapshot.self, from: Data(contentsOf: URL(fileURLWithPath: ".lab/\(name).json")))
    guard s.session == mask.id("session", "v1") else { throw Failure.mismatch }
    return s
  }
}
func encoded(_ value: some Encodable) throws -> Data {
  let e = JSONEncoder()
  e.outputFormatting = [.prettyPrinted, .sortedKeys]
  return try e.encode(value)
}
