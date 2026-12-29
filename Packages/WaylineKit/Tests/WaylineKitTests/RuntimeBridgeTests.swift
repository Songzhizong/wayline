import Foundation
import Testing
import WaylineApplication
import WaylineRuntimeAPI
import WaylineDomain
import WaylineMock
import WaylineRuntime
import WaylineCoreSPI
import Synchronization

@Test func runtimeServiceWorksWithInMemoryBridge() async throws {
    let service: any RuntimeService = RuntimeSession(bridge: MockBridge())
    let input = try RuntimeConfiguration(configuration: combine(mode: .direct), documents: [:],
                                         library: .init(), settings: .init(), target: .localOnly)
    await #expect(throws: RuntimeFailure.unavailable) { try await service.sample() }
    let first = try await service.apply(input, profile: "test", labels: [:], restart: false)
    let sample = try await service.sample()
    #expect(sample.status.revision == first.revision)
    #expect(sample.status.mode == .direct && sample.status.profile == "test")
    #expect(sample.rows.isEmpty && sample.events.isEmpty)
    let node = try #require(MockEngine.nodes.first)
    let latency = try await service.latencyMilliseconds(for: node)
    #expect(latency == MockEngine.sampleDelays[node.id])
    let next = try await service.apply(input, profile: "next", labels: [:], restart: false)
    #expect(next.session == first.session)
    let restarted = try await service.apply(input, profile: "next", labels: [:], restart: true)
    #expect(restarted.session != next.session)
    await service.stop()
    #expect(await service.status == nil)
    await #expect(throws: RuntimeFailure.unavailable) { try await service.close([]) }
}

@Test func localRuntimeRejectsUnboundTUNGrant() async throws {
    let session = RuntimeSession(bridge: MockBridge())
    let input = try RuntimeConfiguration(configuration: combine(mode: .direct), documents: [:],
                                         library: .init(), settings: .init(), target: .tun(TUNGrant(id: UUID(), scope: .dailyTUN)))
    await #expect(throws: RuntimeFailure.scope) { try await session.apply(input) }
    #expect(await session.status == nil)
}

@Test func tunGrantRequiresExactScopeAndCannotBeReplayed() async throws {
    let id = UUID()
    let grant = TUNGrant(id: id, scope: .dailyTUN)
    let bridge = ProbeBridge(grant)
    let runtime = RuntimeSession(bridge: bridge)
    let plan = try combine(mode: .direct)
    func input(_ target: CompilationTarget) -> RuntimeConfiguration {
        RuntimeConfiguration(configuration: plan, documents: [:], library: .init(), settings: .init(), target: target)
    }
    var otherTargets = [CompilationTarget.localOnly, .capture(.tun), .tun(.init(id: UUID(), scope: .dailyTUN))]
    #if DEBUG
    otherTargets += [.tun(.init(id: id, scope: .dualTarget)), .tun(.init(id: id, scope: .checkDefault)),
                     .tun(.init(id: id, scope: .defaultIPv4))]
    #endif
    for target in otherTargets {
        await #expect(throws: RuntimeFailure.scope) { try await runtime.apply(input(target)) }
    }
    #expect(await bridge.stops == 0)
    // A local-only result cannot establish the grant, even on the correct request.
    await #expect(throws: RuntimeFailure.failed) { try await runtime.apply(input(.tun(grant))) }
    #expect(await bridge.stops == 1)
    #expect(await runtime.status == nil)
    await #expect(throws: RuntimeFailure.scope) { try await runtime.apply(input(.tun(grant))) }
}

private actor ProbeBridge: CoreBridge {
    nonisolated let tunGrant: TUNGrant?
    init(_ grant: TUNGrant? = nil) { tunGrant = grant }
    enum VendorError: Error { case unexpected }
    static let descriptor = CoreDescriptor(name: "Probe", version: "test")
    static func preview(_ rule: PersonalRule, target: String) -> String? { nil }

    let mock = MockBridge()
    let id = UUID()
    let resolutions = Mutex(0)
    var samples = 0
    var delayed = false
    let (waiting, entered) = AsyncStream<Void>.makeStream()
    let (gate, release) = AsyncStream<Void>.makeStream()
    func suspendLatency() { delayed = true }
    var rejectRestart = false
    func failNextRestart() { rejectRestart = true }

    func prepare(_ input: RuntimeConfiguration, profile: String, labels: [String:String],
                 reusing old: MockBridge.State?) async throws -> Preparation<MockBridge.Candidate, MockBridge.State> {
        if profile == "invalid" { throw VendorError.unexpected }
        if profile == "unchanged", let old { return .verified(old) }
        return try await mock.prepare(input, profile: profile, labels: labels, reusing: old)
    }

    func install(_ candidate: MockBridge.Candidate, replacing old: MockBridge.State?,
                 restart: Bool) async throws -> MockBridge.State {
        if restart && rejectRestart {
            rejectRestart = false
            throw VendorError.unexpected
        }
        return try await mock.install(candidate, replacing: old, restart: restart)
    }

    func restore(_ previous: MockBridge.State, after failed: MockBridge.Candidate,
                 isCurrent: @Sendable () async -> Bool) async throws -> MockBridge.State {
        try await mock.restore(previous, after: failed, isCurrent: isCurrent)
    }
    private(set) var stops = 0
    func stop() async { stops += 1 }
    func close(_ id: UUID, in state: MockBridge.State) async throws { throw VendorError.unexpected }
    func latencyMilliseconds(for node: ProxyNode, in state: MockBridge.State) async throws -> Int? {
        if delayed {
            entered.finish()
            for await _ in gate {}
        }
        throw VendorError.unexpected
    }

    func prepareComparison(_ target: ServiceTarget, input: RuntimeConfiguration?, in state: MockBridge.State) async throws -> ServiceProbe {
        { [entered, gate] _ in
            entered.finish()
            for await _ in gate {}
            return ServiceComparison(ServiceResult(.normal, milliseconds: 120, code: 200), hops: [])
        }
    }

    func checkService(_ target: ServiceTarget, in state: MockBridge.State) async throws -> ServiceResult { throw VendorError.unexpected }

    private var holdTraffic = false
    func suspendTraffic() { holdTraffic = true }
    private var recording: UUID?
    private var closures: ClosedTraffic?
    func resetTraffic(_ token: UUID?, in state: MockBridge.State) async throws {
        recording = token
        closures = ClosedTraffic(cursor: 0, rows: [])
    }
    func deliver(_ batch: ClosedTraffic?) { closures = batch }
    func closedTraffic(_ token: UUID, after cursor: UInt64, in state: MockBridge.State) async throws -> ClosedTraffic {
        guard token == recording, let closures else { throw VendorError.unexpected }
        if holdTraffic {
            entered.finish()
            for await _ in gate {}
        }
        return closures
    }

    private var observations: [CoreObservation]?
    func publish(_ rows: [CoreObservation]) { observations = rows }

    func snapshot(_ state: MockBridge.State, eventsAfter eventID: UInt64) async throws -> CoreSnapshot {
        if let observations { return CoreSnapshot(rows: observations, events: [], upload: 0, download: 0) }
        samples += 1
        let row = CoreObservation(id: id, uploaded: samples, downloaded: samples * 2) { [self] in
            resolutions.withLock { $0 += 1 }
            return Connection(id: id, session: state.status.sessionStarted, started: .now,
                process: .init(), host: nil, ip: nil, port: 80, transport: "TCP", inbound: "HTTP",
                capture: "", domainSource: nil, origin: .personal, rule: "", exit: .direct,
                revision: state.status.revision, profile: state.status.profile)
        }
        return CoreSnapshot(rows: [row], events: [], upload: 0, download: 0)
    }

    func resolutionCount() -> Int { resolutions.withLock { $0 } }
}

@Test func runtimeOwnsConnectionHistoryAcrossReloadAndRestart() async throws {
    let bridge = ProbeBridge()
    let session = RuntimeSession(bridge: bridge)
    let input = try RuntimeConfiguration(configuration: combine(mode: .direct), documents: [:],
                                         library: .init(), settings: .init(), target: .localOnly)
    #expect(session.core.descriptor == ProbeBridge.descriptor)
    let first = try await session.apply(input, profile: "a")
    _ = try await session.sample()
    _ = try await session.apply(input, profile: "b")
    let second = try await session.sample()
    #expect(second.rows.first?.revision == first.revision)
    #expect(second.rows.first?.uploaded == 2 && second.rows.first?.downloaded == 4)
    #expect(await bridge.resolutionCount() == 1)
    let restarted = try await session.apply(input, profile: "c", restart: true)
    let third = try await session.sample()
    #expect(third.rows.first?.revision == restarted.revision)
    #expect(await bridge.resolutionCount() == 2)
    await session.stop()
}

@Test func runtimeTracksReorderedAndReplacedConnectionsByID() async throws {
    let bridge = ProbeBridge()
    let session = RuntimeSession(bridge: bridge)
    let input = try RuntimeConfiguration(configuration: combine(mode: .direct), documents: [:],
                                         library: .init(), settings: .init(), target: .localOnly)
    let state = try await session.apply(input)
    let a = UUID(), b = UUID(), c = UUID()
    func flow(_ id: UUID, _ offset: Int, _ bytes: Int) -> CoreObservation {
        CoreObservation(id: id, uploaded: bytes, downloaded: bytes * 2) {
            Connection(id: id, session: state.sessionStarted, started: state.since.addingTimeInterval(Double(offset)),
                       process: .init(), host: nil, ip: nil, port: 80, transport: "TCP", inbound: "HTTP",
                       capture: "", domainSource: nil, origin: .personal, rule: "", exit: .direct,
                       revision: state.revision, profile: "")
        }
    }
    await bridge.publish([flow(a, 1, 100), flow(b, 3, 200)])
    let first = try await session.sample()
    #expect(first.rows.map(\.id) == [b, a])
    await bridge.publish([flow(b, 3, 10), flow(a, 1, 500), flow(a, 1, 100_000)])
    let second = try await session.sample()
    #expect(first.rows.map(\.uploaded) == [200, 100])
    #expect(second.rows.map(\.id) == [b, a])
    #expect(second.rows.map(\.uploaded) == [10, 100_000])
    #expect(second.rows.map(\.downloaded) == [20, 200_000])
    #expect(second.rows[0].up == 0 && second.rows[0].down == 0)
    #expect(second.rows[1].up > 0 && second.rows[1].down >= 2 * second.rows[1].up)

    await bridge.publish([flow(c, 2, 100), flow(b, 3, 20)])
    let replaced = try await session.sample()
    #expect(replaced.rows.map(\.id) == [b, c])
    #expect(replaced.rows.last?.down == 0)
    try await session.close([a])
    await #expect(throws: RuntimeFailure.communication) { try await session.close([c]) }
    await bridge.publish([flow(c, 2, 101)])
    #expect(try await session.sample().rows.map(\.id) == [c])
    await bridge.publish([])
    #expect(try await session.sample().rows.isEmpty)
    await bridge.publish([flow(c, 4, 200)])
    let reopened = try await session.sample()
    #expect(reopened.rows.first?.started == state.since.addingTimeInterval(4))
    #expect(reopened.rows.first?.up == 0)
    await session.stop()
}

@Test func vendorErrorsStayBehindRuntimeAPI() async throws {
    let bridge = ProbeBridge()
    let session = RuntimeSession(bridge: bridge)
    let input = try RuntimeConfiguration(configuration: combine(mode: .direct), documents: [:],
                                         library: .init(), settings: .init(), target: .localOnly)
    let status = try await session.apply(input)
    _ = try await session.sample()
    await #expect(throws: RuntimeFailure.communication) { try await session.apply(input, profile: "invalid") }
    await #expect(throws: RuntimeFailure.communication) { try await session.close([bridge.id]) }
    await #expect(throws: RuntimeFailure.communication) {
        try await session.latencyMilliseconds(for: MockEngine.nodes[0])
    }
    #expect(await session.status?.revision == status.revision)
    await session.stop()
}

@Test func failedRestartRestoresPreviousSession() async throws {
    let bridge = ProbeBridge()
    let session = RuntimeSession(bridge: bridge)
    let input = try compilationInput(compilationDocument("rules: ['GEOIP,CN,REJECT','MATCH,DIRECT']"))
    let old = try await session.apply(input, profile: "previous")
    await bridge.failNextRestart()
    await #expect(throws: RuntimeFailure.restored) {
        try await session.apply(input, profile: "replacement", restart: true)
    }
    let restored = try #require(await session.status)
    #expect(restored.profile == old.profile)
    #expect(restored.session != old.session)
    await session.stop()
}

@Test func supersededPreparationKeepsVerifiedRuntime() async throws {
    let service = RuntimeSession(bridge: ProbeBridge())
    let input = try compilationInput(compilationDocument("rules: ['MATCH,DIRECT']"))
    let original = try await service.apply(input, profile: "original")
    await #expect(throws: CancellationError.self) {
        try await service.apply(input, profile: "obsolete", restart: true, isCurrent: { false })
    }
    #expect(await service.status?.revision == original.revision)
    let latest = try await service.apply(input, profile: "latest")
    #expect(latest.session == original.session && latest.profile == "latest")
    await service.stop()
}

@Test func stopRetiresLiveListenerBeforePreparationDrains() async throws {
    let bridge = ProbeBridge()
    let session = RuntimeSession(bridge: bridge)
    let input = try compilationInput(compilationDocument("rules: ['MATCH,DIRECT']"))
    _ = try await session.apply(input)
    let (entered, signal) = AsyncStream<Void>.makeStream()
    let (release, gate) = AsyncStream<Void>.makeStream()
    let preparing = Task {
        try await session.apply(input, profile: "pending", isCurrent: {
            signal.finish()
            // Model non-interruptible work by waiting outside the cancelled task.
            await Task { for await _ in release {} }.value
            return true
        })
    }
    for await _ in entered {}
    let stop = Task { await session.stop() }
    let deadline = ContinuousClock.now + .seconds(3)
    while await bridge.stops == 0 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await bridge.stops == 1)
    #expect(await session.status == nil)
    gate.finish()
    await stop.value
    await #expect(throws: CancellationError.self) { try await preparing.value }
    #expect(await session.status == nil)
    #expect(await bridge.stops == 1)
}

@Test func lateMeasurementFailureDoesNotOverwriteNewSelection() async throws {
    let bridge = ProbeBridge()
    let session = RuntimeSession(bridge: bridge)
    let input = try compilationInput(compilationDocument("rules: ['MATCH,DIRECT']"))
    _ = try await session.apply(input, profile: "A")
    await bridge.suspendLatency()
    let stale = Task { try await session.latencyMilliseconds(for: MockEngine.nodes[0]) }
    for await _ in bridge.waiting {}
    _ = try await session.apply(input, profile: "B")
    bridge.release.finish()
    await #expect(throws: CancellationError.self) { try await stale.value }
    await session.stop()
}

@Test(arguments: [1, 2, 3])
func replacementFailureCannotRestoreAfterAuthorizationChanges(validChecks: Int) async throws {
    let bridge = ProbeBridge()
    let session = RuntimeSession(bridge: bridge)
    let input = try compilationInput(compilationDocument("rules: ['MATCH,DIRECT']"))
    _ = try await session.apply(input)
    let checks = Mutex(0)
    await bridge.failNextRestart()
    await #expect(throws: RuntimeFailure.failed) {
        try await session.apply(input, restart: true, isCurrent: {
            checks.withLock { count in
                count += 1
                return count <= validChecks
            }
        })
    }
    #expect(await session.status == nil)
    await session.stop()
}

@Test func selectionProbeRetainsOnlyTheVerifiedGraph() async throws {
    for change in ["unchanged", "changed", "restart", "stop"] {
        let bridge = ProbeBridge()
        let session = RuntimeSession(bridge: bridge)
        let input = try RuntimeConfiguration(configuration: combine(mode: .direct), documents: [:],
                                             library: .init(), settings: .init(), target: .localOnly)
        let state = try await session.apply(input)
        let target = ServiceTarget("Test", "https://example.org/")
        let probe = try await session.prepareComparison(target, input: nil, revision: state.revision)
        let running = Task { try await probe(.current) }
        for await _ in bridge.waiting {}
        if change == "stop" { await session.stop() }
        else { _ = try await session.apply(input, profile: change, restart: change == "restart") }
        bridge.release.finish()
        if change == "unchanged" {
            let answer = try await running.value
            #expect(answer.result?.code == 200)
        } else {
            await #expect(throws: CancellationError.self) { try await running.value }
            await #expect(throws: RuntimeFailure.unavailable) { try await probe(.current) }
        }
    }
}

@Test func recordingCombinesLiveAndFinalCountersWithoutReplayingClosures() async throws {
    let bridge = ProbeBridge()
    let session = RuntimeSession(bridge: bridge)
    let input = try RuntimeConfiguration(configuration: combine(mode: .direct), documents: [:],
                                         library: .init(), settings: .init(), target: .localOnly)
    let state = try await session.apply(input)
    await bridge.publish([])
    #expect(try await session.sample().traffic == nil)
    try await session.setTrafficRecording(true)
    let start = Date()
    func flow(_ id: UUID, _ bytes: Int, _ date: Date, _ name: String? = nil) -> CoreObservation {
        CoreObservation(id: id, uploaded: bytes, downloaded: bytes * 2) {
            Connection(id: id, session: state.sessionStarted, started: date, process: .init(name: name),
                       host: nil, ip: nil, port: 80, transport: "TCP", inbound: "HTTP", capture: "",
                       domainSource: nil, origin: .personal, rule: "", exit: .direct,
                       revision: state.revision, profile: "")
        }
    }
    let id = UUID()
    await bridge.publish([flow(id, 80, start, "Example")])
    let first = try #require(try await session.sample().traffic)
    #expect(first.deltas.first?.uploaded == 80 && first.deltas.first?.isNew == true)
    await bridge.publish([flow(id, 60, start)])
    let stale = try #require(try await session.sample().traffic)
    #expect(stale.deltas.isEmpty && stale.incomplete)
    let short = flow(UUID(), 7, .now)
    await bridge.publish([])
    await bridge.deliver(nil)
    #expect(try await session.sample().traffic?.incomplete == true)
    await bridge.deliver(ClosedTraffic(cursor: 2, rows: [(flow(id, 100, start), .now), (short, .now)]))
    let final = try #require(try await session.sample().traffic)
    #expect(final.deltas.map(\.uploaded) == [20, 7])
    #expect(final.deltas.map(\.downloaded) == [40, 14])
    #expect(final.deltas.map(\.isNew) == [false, true])
    #expect(final.deltas.first?.connection.process.name == "Example")
    #expect(final.deltas.last?.connection.process.name == nil)
    #expect(try await session.sample().traffic?.deltas.isEmpty == true)
    await bridge.publish([flow(id, 80, start)])
    #expect(try await session.sample().traffic?.deltas.isEmpty == true)
    await bridge.publish([flow(id, 100, start)])
    let last = flow(UUID(), 12, .now)
    await bridge.deliver(ClosedTraffic(cursor: 6, rows: [(last, .now)]))
    let gap = try #require(try await session.sample().traffic)
    #expect(gap.incomplete && gap.dropped == 3 && gap.deltas.map(\.uploaded) == [12])
    try await session.setTrafficRecording(true)
    let reset = try #require(try await session.sample().traffic)
    #expect(reset.recording != first.recording && reset.incomplete && reset.deltas.isEmpty)
    await bridge.publish([flow(id, 105, start)])
    await bridge.deliver(ClosedTraffic(cursor: 1, rows: [(flow(id, 110, start), .now)]))
    let overlap = try #require(try await session.sample().traffic)
    #expect(overlap.deltas.map(\.uploaded) == [10] && overlap.deltas.first?.isNew == false)
    try await session.setTrafficRecording(false)
    #expect(try await session.sample().traffic == nil)
    try await session.setTrafficRecording(true)
    _ = try await session.apply(input, restart: true)
    #expect(try await session.sample().traffic == nil)
    await session.stop()
}

@Test func disablingRecordingInvalidatesAnInFlightRead() async throws {
    let bridge = ProbeBridge()
    let session = RuntimeSession(bridge: bridge)
    let input = try RuntimeConfiguration(configuration: combine(mode: .direct), documents: [:],
                                         library: .init(), settings: .init(), target: .localOnly)
    _ = try await session.apply(input)
    try await session.setTrafficRecording(true)
    await bridge.suspendTraffic()
    let pending = Task { try await session.sample() }
    for await _ in bridge.waiting {}
    try await session.setTrafficRecording(false)
    bridge.release.finish()
    let sample = try await pending.value
    #expect(sample.traffic == nil && sample.rows.count == 1)
    #expect(try await session.sample().traffic == nil)
    await session.stop()
}
