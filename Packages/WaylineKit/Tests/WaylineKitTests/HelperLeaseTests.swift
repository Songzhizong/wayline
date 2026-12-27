import Foundation
import Testing
@testable import WaylineSystemProxy

private final class LeasePreferences: ProxyBackend {
    var selected = ["one"]
    var data = [String: ProxySnapshot]()
    var writes = 0
    func lock() {}
    func unlock() {}
    var published = [String: Any]()
    func preflight() -> [String: Any] { published }
    func targets(_ plan: ProxyPlan) -> [String] { selected }
    func read(_ service: String) -> ProxySnapshot? {
        data[service] ?? ProxySnapshot(present: false, enabled: false, configuration: nil)
    }
    func write(_ snapshot: ProxySnapshot, service: String) {
        writes += 1
        data[service] = snapshot
    }
    func commit() {}
    func effective(_ plan: ProxyPlan) -> Bool { true }
    func restored(_ plan: ProxyPlan, services: [String]) -> Bool { true }
}

@Test(arguments: ["timeout", "restart", "core", "network", "external", "terminate", "drain"])
func helperLease(_ event: String) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let backend = LeasePreferences()
    let transaction = ProxyTransaction(backend: backend, directory: directory)
    var now = ContinuousClock.Instant.now
    var ready = false
    let lease = HelperLease(transaction: transaction, now: { now }, owns: { _ in ready })
    let id = UUID()
    let plan = ProxyPlan(http: 1234, https: nil, socks: nil, services: nil, exceptions: [], simple: false)
    #expect(lease.start(id, plan: plan) == HelperFailure.identity.rawValue)
    #expect(backend.writes == 0)
    ready = true
    #expect(lease.start(id, plan: plan, pid: 41) == 0)
    #expect(!lease.permitsTUN(pid: 42))
    #expect(lease.permitsTUN(pid: 41))
    #expect(lease.stop(UUID()) == HelperFailure.busy.rawValue)
    #expect(lease.verify(UUID()) == HelperFailure.expired.rawValue)
    #expect(lease.health(drain: true) == HelperFailure.busy.rawValue)
    #expect(lease.health(drain: false) == HelperFailure.busy.rawValue)
    now += .seconds(11)
    lease.tick()
    #expect(lease.verify(id) == 0)
    #expect(backend.writes == 1)
    switch event {
    case "timeout":
        now += .seconds(12)
        lease.tick()
    case "core":
        ready = false
        lease.tick()
    case "restart":
        let next = ProxyTransaction(backend: backend, directory: directory)
        HelperLease(transaction: next, owns: { _ in false }).tick()
    case "external":
        backend.data["one"]?.configuration?["HTTPPort"] = 9000
        lease.tick(network: true)
        #expect(lease.verify(id) == HelperFailure.changed.rawValue)
        #expect(backend.data["one"]?.configuration?["HTTPPort"] as? Int == 9000)
    case "network":
        backend.selected = ["two"]
        lease.tick(network: true)
        #expect(backend.data["two"]?.enabled == true)
        #expect(lease.verify(id) == 0)
        #expect(lease.stop(id) == 0)
    case "terminate":
        #expect(lease.terminate() == 0)
    default:
        #expect(lease.stop(id) == 0)
        #expect(lease.health(drain: true) == 0)
        #expect(lease.start(UUID(), plan: plan) == HelperFailure.busy.rawValue)
    }
    #expect(!transaction.pending)
    if event != "external" { #expect(backend.data["one"]?.present == false) }
}

@Test(arguments: ["same", "switch", "edit", "disable", "pac", "stop", "expired", "disabled", "newConflict", "owner"])
func disconnectedProxyLease(_ result: String) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let backend = LeasePreferences()
    let transaction = ProxyTransaction(backend: backend, directory: directory)
    var now = ContinuousClock.Instant.now
    var owned = true
    let lease = HelperLease(transaction: transaction, now: { now }, owns: { _ in owned })
    let id = UUID()
    let plan = ProxyPlan(http: 1234, https: nil, socks: nil, services: nil, exceptions: [], simple: false,
                         reapply: result != "disabled")
    #expect(lease.start(id, plan: plan) == 0)
    backend.selected = []
    lease.tick(network: true)
    if result == "disabled" {
        #expect(!transaction.pending)
        backend.selected = ["one"]
        lease.tick(network: true)
        #expect(backend.data["one"]?.present == false)
        return
    }
    for _ in 0..<4 {
        now += .seconds(8)
        #expect(lease.verify(id) == HelperFailure.waitingForNetwork.rawValue)
    }
    #expect(backend.writes == 1 && transaction.pending)
    switch result {
    case "edit", "disable", "pac":
        let field = result == "edit" ? "HTTPPort" : result == "disable" ? "HTTPEnable" : "ProxyAutoConfigEnable"
        let value = result == "edit" ? 9000 : result == "disable" ? 0 : 1
        backend.data["one"]?.configuration?[field] = value
        lease.tick(network: true)
        backend.selected = ["one"]
        lease.tick(network: true)
        #expect(lease.verify(id) == HelperFailure.changed.rawValue)
        #expect(backend.data["one"]?.configuration?[field] as? Int == value)
    case "stop", "expired", "owner":
        if result == "stop" { #expect(lease.stop(id) == 0) }
        if result == "expired" { now += .seconds(12) }
        if result == "owner" { owned = false }
        lease.tick()
        backend.selected = ["one"]
        lease.tick(network: true)
        #expect(backend.data["one"]?.present == false)
    case "newConflict":
        backend.data["two"] = ProxySnapshot(present: true, enabled: true, configuration: ["ProxyAutoConfigEnable": 1])
        backend.selected = ["two"]
        lease.tick(network: true)
        #expect(lease.verify(id) == HelperFailure.conflict.rawValue)
        #expect(backend.data["two"]?.configuration?["ProxyAutoConfigEnable"] as? Int == 1)
    default:
        let target = result == "same" ? "one" : "two"
        backend.selected = [target]
        lease.tick(network: true)
        #expect(lease.verify(id) == 0)
        #expect(backend.data[target]?.enabled == true)
        #expect(backend.writes == (result == "same" ? 1 : 3))
        #expect(lease.stop(id) == 0)
    }
    #expect(!transaction.pending)
}

@Test func absentAndIncompleteInstallationsIgnoreHistoricalApproval() throws {
    let missing = ServiceRegistration.resolve(absent: true, installation: nil, status: .requiresApproval)
    #expect(missing == .absent)
    #expect(try missing.registrationAction(activate: false) == .install)
    #expect(throws: HelperFailure.installation) { try missing.target() }
    let partial = ServiceRegistration.resolve(absent: false, installation: nil, status: .enabled)
    #expect(partial == .incomplete)
    #expect(throws: HelperFailure.incomplete) { try partial.registrationAction(activate: true) }
}

@Test func disabledServiceCannotBeReinstalledOrStarted() throws {
    let id = UUID()
    let state = ServiceRegistration.resolve(absent: false, installation: id, status: .requiresApproval)
    #expect(state == .pending(id))
    #expect(throws: HelperFailure.approval) { try state.target() }
    for activate in [true, false] {
        #expect(throws: HelperFailure.approval) { try state.registrationAction(activate: activate) }
    }
}

@Test func installedServiceOnlyPublishesOnExplicitActivation() throws {
    let id = UUID()
    let eligible = ServiceRegistration.resolve(absent: false, installation: id, status: .enabled)
    #expect(eligible == .eligible(id))
    let unknown = ServiceRegistration.resolve(absent: false, installation: id, status: .notFound)
    #expect(unknown == .unconfirmed(id))
    try eligible.requirePermission()
    #expect(throws: HelperFailure.permissionUnknown) { try unknown.requirePermission() }
    #expect(throws: HelperFailure.approval) { try ServiceRegistration.pending(id).requirePermission() }
    for state in [eligible, unknown, ServiceRegistration.resolve(absent: false, installation: id, status: .notRegistered)] {
        #expect(try state.registrationAction(activate: false) == nil)
        #expect(try state.registrationAction(activate: true) == .activate(id))
        #expect(try state.target() == id)
    }
}

@Test func helperChannelIdentity() {
    #if DEBUG
    #expect(HelperIdentity.clientID == "local.wayline.app.dev")
    #expect(HelperIdentity.coreID == "local.wayline.core.dev")
    #expect(HelperIdentity.mach == "local.wayline.helper.dev.proxy")
    #expect(HelperIdentity.executable == "/Library/WaylineDev/WaylineDevSvc")
    #expect(HelperIdentity.tunDirectory == "/private/var/run/local.wayline.tun.dev")
    #expect(HelperIdentity.plist == "/Library/LaunchDaemons/local.wayline.helper.dev.plist")
    #expect(!HelperFailure.installation.localizedDescription.contains("应用程序"))
    #else
    #expect(HelperIdentity.app == "/Applications/Wayline.app")
    #expect(HelperIdentity.clientID == "local.wayline.app")
    #expect(HelperIdentity.coreID == "local.wayline.core")
    #expect(HelperIdentity.mach == "local.wayline.helper.proxy")
    #expect(HelperIdentity.executable == "/Library/Wayline/WaylineHelper")
    #expect(HelperIdentity.tunDirectory == "/private/var/run/local.wayline.tun.release")
    #expect(HelperIdentity.plist == "/Library/LaunchDaemons/local.wayline.helper.plist")
    #endif
}

private func replacementFixture(_ body: (LeasePreferences, HelperLease, ProxyPlan, URL) throws -> Void) rethrows {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let backend = LeasePreferences()
    for name in ["HTTP", "HTTPS", "SOCKS"] {
        backend.published[name + "Enable"] = 1
        backend.published[name + "Proxy"] = "127.0.0.1"
        backend.published[name + "Port"] = 7890
    }
    backend.published["ExceptionsList"] = ["example.org"]
    backend.data["one"] = ProxySnapshot(present: true, enabled: true, configuration: backend.published)
    let plan = ProxyPlan(http: 7890, https: 7890, socks: 7890, services: nil, exceptions: [], simple: true)
    let lease = HelperLease(transaction: ProxyTransaction(backend: backend, directory: directory), owns: { _ in true })
    try body(backend, lease, plan, directory)
}

@Test(arguments: ["stop", "crash", "external", "switch"])
func confirmedLoopbackRecovery(_ event: String) throws {
    try replacementFixture { backend, lease, plan, directory in
        let first = UUID(), session = UUID()
        #expect(lease.start(first, plan: plan) == HelperFailure.matchingProxy.rawValue)
        #expect(backend.writes == 0)
        var confirmed = plan
        confirmed.confirmation = first
        let wire = try JSONDecoder().decode(ProxyPlan.self, from: JSONEncoder().encode(confirmed))
        #expect(lease.start(session, plan: wire) == 0)
        #expect(lease.verify(session) == 0)
        #expect(backend.data["one"]?.configuration?["HTTPEnable"] as? Int == 1)
        switch event {
        case "crash":
            try ProxyTransaction(backend: backend, directory: directory).recover()
        case "external":
            backend.data["one"]?.configuration?["HTTPPort"] = 9876
            #expect(lease.stop(session) == HelperFailure.changed.rawValue)
            #expect(backend.data["one"]?.configuration?["HTTPPort"] as? Int == 9876)
            #expect(backend.data["one"]?.configuration?["HTTPEnable"] as? Int == 1)
        case "switch":
            backend.selected = ["two"]
            backend.data["two"] = backend.data["one"]
            #expect(lease.verify(session) == HelperFailure.conflict.rawValue)
            #expect(backend.data["two"]?.configuration?["HTTPEnable"] as? Int == 1)
        default:
            #expect(lease.stop(session) == 0)
        }
        let saved = backend.data["one"]?.configuration
        for name in ["HTTP", "HTTPS", "SOCKS"] where event != "external" || name != "HTTP" {
            #expect(saved?[name + "Enable"] as? Int == 0)
        }
        #expect(saved?["ExceptionsList"] as? [String] == ["example.org"])
        let current = event == "crash" ? HelperLease(
            transaction: ProxyTransaction(backend: backend, directory: directory), owns: { _ in true }
        ) : lease
        #expect(current.start(UUID(), plan: confirmed) == HelperFailure.changed.rawValue)
    }
}

@Test(arguments: ["owner", "request", "service", "pac", "host", "port", "scope", "disabled", "protocol", "discovery", "published"])
func replacementMustStillMatch(_ change: String) {
    replacementFixture { backend, lease, plan, _ in
        let first = UUID()
        #expect(lease.start(first, plan: plan, pid: 42) == HelperFailure.matchingProxy.rawValue)
        var confirmed = plan
        switch change {
        case "request": confirmed = ProxyPlan(http: 7890, https: 7890, socks: 7890, services: nil, exceptions: [], simple: false)
        case "service": backend.data["two"] = backend.data["one"]; backend.selected = ["two"]
        case "scope": backend.selected.append("two")
        case "pac": backend.data["one"]?.configuration?["ProxyAutoConfigEnable"] = 1
        case "discovery": backend.published["ProxyAutoDiscoveryEnable"] = 1
        case "host": backend.data["one"]?.configuration?["HTTPProxy"] = "proxy.example.org"
        case "port": backend.data["one"]?.configuration?["HTTPPort"] = 9876
        case "disabled": backend.data["one"]?.enabled = false
        case "protocol": backend.data["one"]?.configuration?["FTPEnable"] = 1
        case "published": backend.published.removeAll()
        default: break
        }
        confirmed.confirmation = first
        let result = lease.start(UUID(), plan: confirmed, pid: change == "owner" ? 43 : 42)
        #expect([HelperFailure.changed.rawValue, HelperFailure.conflict.rawValue].contains(result))
        #expect(backend.writes == 0)
    }
}

@Test(arguments: ["unused", "occupied", "becameUnused"])
func differentLocalProxyPort(_ state: String) throws {
    try replacementFixture { backend, lease, plan, _ in
        var fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        defer { if fd >= 0 { close(fd) } }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        try #require(result)
        let port = Int(address.sin_port.bigEndian)
        for name in ["HTTP", "HTTPS", "SOCKS"] { backend.published[name + "Port"] = port }
        backend.data["one"]?.configuration = backend.published
        if state == "unused" { close(fd); fd = -1 }
        let first = UUID(), session = UUID()
        let reason: HelperFailure = state == "unused" ? .unusedProxy : .otherProxy
        #expect(lease.start(first, plan: plan) == reason.rawValue)
        #expect(backend.writes == 0)
        var confirmed = plan
        confirmed.confirmation = first
        if state == "becameUnused" {
            close(fd)
            fd = -1
            #expect(lease.start(session, plan: confirmed) == HelperFailure.changed.rawValue)
            #expect(backend.writes == 0)
            return
        }
        #expect(lease.start(session, plan: confirmed) == 0)
        #expect(backend.data["one"]?.configuration?["HTTPPort"] as? Int == 7890)
        #expect(lease.stop(session) == 0)
        #expect(backend.data["one"]?.configuration?["HTTPPort"] as? Int == port)
        #expect(backend.data["one"]?.configuration?["HTTPEnable"] as? Int == (state == "unused" ? 0 : 1))
    }
}
