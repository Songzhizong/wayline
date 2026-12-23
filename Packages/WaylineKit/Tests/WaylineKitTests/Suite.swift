import Testing

@Test func persistence() async throws { try await favoritesSurviveReopen() }
@Test func latency() async throws { try await simulatedLatency() }
@Test func versioning() async throws { try await rejectsUnknownVersion() }

import WaylineMock
import WaylineDomain

@Test func routingModes() {
    let data = MockEngine.dashboard
    #expect(data.routes.map { $0.target(for: .rule) } == [nil, .developer, .primary])
    #expect(data.routes.allSatisfy { $0.target(for: .direct) == nil })
    #expect(data.routes.allSatisfy { $0.target(for: .global) == .primary })
    for profile in data.profiles.values {
        for policy in Policy.allCases {
            #expect(MockEngine.nodes.contains { $0.id == profile[policy] })
        }
    }
}

import WaylineApplication

@Test @MainActor func powerTransitions() async throws {
    let session = PowerSession(step: .zero) {}
    #expect(session.phase == .stopped)
    session.toggle()
    #expect(session.phase == .starting(1))
    session.toggle()
    await Task.yield()
    #expect(session.phase == .stopped)
    session.toggle()
    for _ in 0..<100 where session.phase != .running { try await Task.sleep(for: .milliseconds(2)) }
    #expect(session.phase == .running)
    session.toggle()
    #expect(session.phase == .stopped)
}

@Test @MainActor func failedStartup() async throws {
    struct Unavailable: Error {}
    let session = PowerSession(step: .zero) { throw Unavailable() }
    session.toggle()
    for _ in 0..<100 where session.phase != .failed { try await Task.sleep(for: .milliseconds(2)) }
    #expect(session.phase == .failed)
}

@Test func menuTrafficUnits() {
    #expect(TrafficRate.compact(0) == "0 B/s")
    #expect(TrafficRate.compact(0.000125) == "125 B/s")
    #expect(TrafficRate.compact(0.028) == "28.0 KB/s")
    #expect(TrafficRate.compact(12.8) == "12.8 MB/s")
    #expect(TrafficRate.compact(999.9) == "1.0 GB/s")
    #expect(TrafficRate.compact(.nan) == "—")
}
