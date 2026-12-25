import Foundation
import Testing
import WaylineApplication
@testable import WaylineBridgeMihomo
import WaylineRuntimeAPI
import WaylineDomain
import WaylineRuntime

@MainActor @Suite struct LocalRuntimeTests {
    @Test func ownershipPersistsUntilShutdownAndCaptureCannotStart() async throws {
        let power = PowerSession { Issue.record("preview path") }
        var starts = 0, stops = 0
        power.connectLocal {
            starts += 1
        } stop: {
            try? await Task.sleep(for: .milliseconds(30))
            stops += 1
        }
        let store = SettingsStore()
        store.attach(power)
        store.startCapture(.tun)
        #expect(power.phase == .stopped)
        store.startLocal()
        store.startLocal()
        while power.phase == .starting(1) { await Task.yield() }
        #expect(power.phase == .localOnly && starts == 1 && store.activeCapture == nil)
        store.stopPower()
        store.stopPower()
        #expect(power.stopping && power.started != nil)
        await power.waitUntilStopped()
        #expect(stops == 1 && power.phase == .stopped)
    }

    @Test func connectionTimestampsPreserveDateAndZone() throws {
        let start = try #require(MihomoBridge.connectionStart("2025-01-01T08:00:00.123456789+08:00"))
        let whole = try #require(MihomoBridge.connectionStart("2025-01-01T00:00:00Z"))
        #expect(whole.timeIntervalSince1970 == 1_735_689_600)
        #expect(abs(start.timeIntervalSince(whole) - 0.123456789) < 0.001)
        #expect(MihomoBridge.connectionStart("08:00:00.123") == nil)
    }

    @Test func realFeedRequiresConfirmationBeforeArchiving() {
        let store = ConnectionStore()
        let item = Connection(session: .now, started: .now,
            process: .init(app: nil, bundleID: nil, bundle: nil, name: nil, path: nil, pid: nil),
            host: nil, ip: "127.0.0.1", port: 80, transport: "TCP", inbound: "HTTP",
            capture: "", domainSource: nil, origin: .unknown, rule: "", exit: .unknown,
            revision: UUID(), profile: "")
        store.publish([item])
        var sent = Set<UUID>()
        store.requestClose = { sent = $0 }
        store.close([item.id, UUID()])
        #expect(sent == [item.id] && store.active.count == 1 && store.recent.isEmpty)
        store.publish([])
        #expect(store.recent.first?.id == item.id)
    }

    @Test func localScopeRejectsSystemAndLANBeforeExec() async throws {
        let engine = RuntimeSession(bridge: MihomoBridge(executable: URL(fileURLWithPath: "/no-such-core"), expectedSHA256: Data()))
        var settings = AppSettings()
        settings.proxy.allowLan = true
        for target in [CompilationTarget.localOnly, .capture(.system), .capture(.tun)] {
            let input = try compilationInput(mode: .direct, settings: settings, target: target)
            await #expect(throws: RuntimeFailure.scope) { try await engine.apply(input) }
            settings.proxy.allowLan = false
        }
        let status = await engine.status
        #expect(status == nil)
    }
}

@Test func bridgeFiltersUnknownEventCodes() {
    let warning = MihomoBridge.event(.init(id: 16, code: "warning", message: "example.org:443 timeout"))
    #expect(warning?.kind == .warning && warning?.message == "example.org:443 timeout")
    let known = MihomoBridge.event(.init(id: 17, code: "listeners_ready"))
    #expect(known?.kind == .listenersReady && known?.id == 17)
    #expect(MihomoBridge.event(.init(id: 18, code: "unknown")) == nil)
}
