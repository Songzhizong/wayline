import Foundation
import Testing
@testable import WaylineSystemProxy

private final class LeasePreferences: ProxyBackend {
    var selected = ["one"]
    var data = [String: ProxySnapshot]()
    var writes = 0
    func lock() {}
    func unlock() {}
    func preflight() {}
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
