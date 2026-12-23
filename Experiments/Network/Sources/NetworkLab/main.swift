import CRoutes
import Foundation

umask(0o077)
func display(_ x: some Encodable) throws { print(String(decoding: try encoded(x), as: UTF8.self)) }
let args = Array(CommandLine.arguments.dropFirst())
let usage =
  "network-lab snapshot --label NAME | diff A B | watch [SECONDS] | mark NAME | routes | dns | proxies | capabilities | verify | targets init/check | path-mark NAME | path-watch [SECONDS] | path-review A B | loop-route"
do {
  guard let cmd = args.first, cmd != "--help" else {
    print(usage)
    exit(0)
  }
  if cmd == "targets" {
    guard args.count == 2, ["init", "check"].contains(args[1]) else { throw Failure.invalid }
    let list = try PrivateTargets.load(create: args[1] == "init")
    for name in ["T1", "T2"] {
      print(
        name, list.contains(where: { $0.label == name }) ? "configured" : "empty", "active=disabled"
      )
    }
    exit(0)
  }
  let store = try Store()
  switch cmd {
  case "diff" where args.count == 3:
    let a = try store.read(args[1])
    let b = try store.read(args[2])
    try display(b.changes(from: a))
    if !a.issues.isEmpty || !b.issues.isEmpty { print("partial", a.issues, b.issues) }
  case "path-review" where args.count == 3:
    try display(pathReview(store.read(args[1]), store.read(args[2])))
  case "path-session" where args == ["path-session", "T1", "--approved-connect-only"]:
    try t1Session(store)
  case "path-session":
    print("blocked: no approved session")
    exit(2)
  case "loop-route":
    var sample = Snapshot(store.mask)
    targetRoutes([Target(label: "T0", ip: "127.0.0.1", port: 1)], store.mask, &sample)
    guard sample.sections["route.T0"]?["kernel"]?["interface"] == store.mask.interface("lo0") else {
      throw Failure.unavailable
    }
    print(
      "T0 loopback route verified, mihomo prefix",
      sample.sections["route.T0"]?["kernel"]?["mihomoPrefixVsKernel"] ?? "unavailable")
  case "path-mark" where args.count == 2:
    let list = try PrivateTargets.load()
    guard !list.isEmpty else { throw Failure.invalid }
    var sample = capture(store.mask, path: samplePath())
    targetRoutes(list, store.mask, &sample)
    sample.end = Date()
    sample.state = "mark"
    try store.save(sample, args[1])
    try display(sample.issues)
  case "watch", "path-watch":
    guard args.count <= 2, let t = Int(args.count == 2 ? args[1] : "600"), (5...3600).contains(t)
    else { throw Failure.invalid }
    let list = cmd == "watch" ? [] : try PrivateTargets.load()
    guard cmd == "watch" || !list.isEmpty else { throw Failure.invalid }
    try Watch.shared.run(store, seconds: t, targets: list)
  case "snapshot", "mark", "dns", "routes", "proxies", "verify", "capabilities":
    var s = capture(store.mask, path: samplePath())
    switch cmd {
    case "snapshot", "mark":
      guard cmd == "snapshot" ? (args.count == 3 && args[1] == "--label") : args.count == 2 else {
        throw Failure.invalid
      }
      if cmd == "mark" { s.state = "mark" }
      try store.save(s, args.last!)
      try display(s.sections.mapValues(\.count))
    case "verify": try display(verify(s, store.mask))
    case "capabilities":
      try display(Watch.shared.subscribe())
      try display(s.sections.mapValues(\.count))
    default:
      let prefixes = cmd == "dns" ? ["dns."] : cmd == "routes" ? ["routes", "lookup"] : ["proxy."]
      try display(s.sections.filter { pair in prefixes.contains(where: pair.key.hasPrefix) })
    }
    try display(s.issues)
  default: throw Failure.invalid
  }
} catch  where args.first == "targets" {
  print("invalid private targets: check format, owner and permissions (0700/0600)")
  exit(1)
} catch Failure.mismatch {
  print("incompatible schema or session")
  exit(1)
} catch {
  print("check lab root, arguments, permissions and unused label")
  print(usage)
  exit(1)
}
