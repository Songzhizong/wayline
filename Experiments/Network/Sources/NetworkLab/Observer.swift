import AppKit
import CRoutes
import Foundation
import Network
import SystemConfiguration

func capture(_ m: Mask, path: NWPath?) -> Snapshot {
  var s = Snapshot(m)
  #if arch(arm64)
    let arch = "arm64"
  #else
    let arch = "x86_64"
  #endif
  s.add(
    "host", "platform", ["arch": arch, "os": ProcessInfo.processInfo.operatingSystemVersionString])
  s.times["path"] = Date()
  if let path {
    s.add("path", "current", pathFields(path, m))
  } else {
    s.issues["path"] = "pending"
  }
  services(&s, m)
  interfaces(&s, m)
  routing(&s, m)
  s.times["dns.files"] = Date()
  resolverFiles(&s, m)
  s.times["dns.resolvers"] = Date()
  if let t = Diagnostic.dns.run() {
    resolvers(t, &s, m)
  } else {
    s.issues["dns.resolvers"] = "unavailable"
  }
  s.end = Date()
  return s
}

struct Window {
  var start: Double?, due = Double.infinity, last = 0.0
  var confirmations = 0
  mutating func signal(_ t: Double) {
    if start == nil { start = t }
    last = t
    confirmations = 0
    due = min(t + 0.25, (start ?? t) + 10)
  }
  mutating func finish(_ t: Double, changed: Bool) -> String {
    if t - (start ?? t) >= 10 {
      start = nil
      due = .infinity
      return "unsettled"
    }
    if changed {
      confirmations = 0
      last = t
    } else {
      confirmations += 1
    }
    if confirmations >= 2 && t - last >= 3 {
      start = nil
      due = .infinity
      return "stable"
    }
    due = min(max(t + 0.05, last + (confirmations == 0 ? 1 : 3)), (start ?? t) + 10)
    return "sampling"
  }
}

@MainActor final class Watch {
  static let shared = Watch()
  let path = NWPathMonitor()
  var dynamic: SCDynamicStore?
  var preferences: SCPreferences?
  var routeSource: DispatchSourceRead?
  var power = [NSObjectProtocol]()
  var epoch = PathEpoch()
  var window = Window(), pending = [String: Int](), events = [String: Int]()
  var eventTimes = [String: [Date]]()
  var previous: Snapshot?, counter = 0, busy = false, ready = false
  var now: Double { ProcessInfo.processInfo.systemUptime }
  func signal(_ source: String) {
    if (eventTimes[source]?.count ?? 0) < 256 { eventTimes[source, default: []].append(Date()) }
    epoch.note(source)
    window.signal(now)
    pending[source, default: 0] += 1
    events[source, default: 0] += 1
  }
  func subscribe() -> Fields {
    var status = Fields()
    dynamic = SCDynamicStoreCreate(
      nil, "NetworkLab" as CFString,
      { _, keys, _ in
        MainActor.assumeIsolated {
          for key in (keys as? [String]) ?? [] {
            let kind = key.components(separatedBy: "/").last ?? ""
            Watch.shared.signal(
              ["DNS", "Proxies", "IPv4", "IPv6", "Link"].contains(kind) ? kind : "configuration")
          }
        }
      }, nil)
    if let dynamic {
      status["dynamic"] = String(
        SCDynamicStoreSetNotificationKeys(dynamic, nil, patterns as CFArray)
          && SCDynamicStoreSetDispatchQueue(dynamic, .main))
    } else {
      status["dynamic"] = "false"
    }
    preferences = SCPreferencesCreate(nil, "NetworkLab" as CFString, nil)
    if let preferences {
      status["preferences"] = String(
        SCPreferencesSetCallback(
          preferences,
          { _, _, _ in
            MainActor.assumeIsolated { Watch.shared.signal("preferences") }
          }, nil) && SCPreferencesSetDispatchQueue(preferences, .main))
    } else {
      status["preferences"] = "false"
    }
    let fd = routeMonitor()
    status["route"] = String(fd >= 0)
    if fd >= 0 {
      let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
      source.setEventHandler {
        for _ in 0..<256 {
          let event = routeEvent(fd)
          if event == -1 { break }
          if event == -2 {
            self.signal("route-error")
            break
          }
          if event > 0 { self.signal(event == 1 ? "route" : "interface") }
        }
      }
      source.setCancelHandler { close(fd) }
      source.resume()
      routeSource = source
    }
    path.pathUpdateHandler = { _ in
      Task { @MainActor in
        Watch.shared.ready = true
        Watch.shared.signal("path")
      }
    }
    path.start(queue: .global())
    let nc = NSWorkspace.shared.notificationCenter
    for (name, label) in [
      (NSWorkspace.willSleepNotification, "sleep"), (NSWorkspace.didWakeNotification, "wake"),
    ] {
      power.append(
        nc.addObserver(forName: name, object: nil, queue: .main) { _ in
          Task { @MainActor in Watch.shared.signal(label) }
        })
    }
    status["power"] = "registered"
    return status
  }
  func run(_ store: Store, seconds: Int, targets: [Target] = []) throws {
    let start = now
    let prefix = "watch-" + UUID().uuidString.prefix(8)
    let status = subscribe()
    print(prefix, status)
    signal("initial")
    var next = now + 30
    while now - start < Double(seconds) || busy {
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
      if now >= next {
        signal("periodic")
        next = now + 30
      }
      guard !busy, now >= window.due, now - start < Double(seconds) else { continue }
      busy = true
      let inputs = pending
      let times = eventTimes
      let pathValue = ready ? path.currentPath : nil
      eventTimes.removeAll()
      pending.removeAll()
      DispatchQueue.global().async {
        var sample = capture(store.mask, path: pathValue)
        if !targets.isEmpty {
          targetRoutes(targets, store.mask, &sample)
          sample.end = Date()
        }
        let collected = sample
        DispatchQueue.main.async {
          var s = collected
          if self.epoch.uncertain { s.issues["events"] = "route-loss" }
          let delta = (try? self.previous.map { try s.changes(from: $0) }) ?? []
          let changes = delta.filter { !$0.contains(" volatile ") }
          let state = self.window.finish(
            self.now, changed: self.previous == nil || !changes.isEmpty || !self.pending.isEmpty)
          s.state = state
          self.counter += 1
          let name = prefix + "-\(self.counter)"
          s.events = inputs
          s.eventTimes = times
          s.listeners = status
          s.listeners["watch"] = String(prefix)
          s.listeners["epoch"] = String(self.epoch.value)
          do { try store.save(s, name) } catch {
            print("save failed")
            exit(2)
          }
          print(name, state, inputs, "changes", changes.count, "issues", s.issues)
          self.previous = s
          self.busy = false
        }
      }
    }
    print("events", events, "last", window.start != nil ? "pending" : previous?.state ?? "pending")
  }
}
