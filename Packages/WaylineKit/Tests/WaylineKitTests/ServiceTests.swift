import Foundation
import Testing
import WaylineDomain
@testable import WaylineBridgeMihomo
import WaylineRuntime
import WaylineRuntimeAPI
import WaylineMock

@Test func serviceTargetsValidateAndPersist() throws {
    #expect(ServiceTarget.presets.allSatisfy { $0.valid })
    for address in ["", "ftp://example.org", "http://", "https://example.org:99999/", "https://user@example.org", "http://a/#b"] {
        #expect(!ServiceTarget("test", address).valid)
    }
    var settings = AppSettings()
    settings.services = [.init("local", "http://127.0.0.1:8888/")]
    settings.checkOnRouteChange = true
    settings.serviceInterval = 300
    let saved = try JSONEncoder().encode(settings)
    #expect(try JSONDecoder().decode(AppSettings.self, from: saved) == settings)
}

@Test func serviceResponses() {
    #expect(ServiceResult.classify(code: 204, expected: nil) == .normal)
    #expect(ServiceResult.classify(code: 200, expected: nil) == .normal)
    #expect(ServiceResult.classify(code: 401, expected: nil) == .login)
    #expect(ServiceResult.classify(code: 403, expected: nil) == .forbidden)
    #expect(ServiceResult.classify(code: 403, expected: 403) == .normal)
    #expect(ServiceResult.classify(code: 500, expected: nil) == .unexpected)
}

@Test func serviceResponseSpeedIsIndependentOfAccess() {
    for (ms, speed) in [(999, ServiceResult.ResponseSpeed.normal), (1000, .slow), (2999, .slow), (3000, .verySlow)] {
        let success = ServiceResult(ServiceResult.classify(code: 200, expected: nil), milliseconds: ms, code: 200)
        let blocked = ServiceResult(ServiceResult.classify(code: 403, expected: nil), milliseconds: ms, code: 403)
        #expect(success.state == .normal)
        #expect(blocked.state == .forbidden)
        #expect(success.responseSpeed == speed)
        #expect(blocked.responseSpeed == speed)
    }
    #expect(ServiceResult(.login, milliseconds: 25, code: 401).responseSpeed == .normal)
    #expect(ServiceResult(.unexpected, milliseconds: 3180, code: 503).responseSpeed == .verySlow)
    #expect(ServiceResult(.timeout, milliseconds: 5000).responseSpeed == nil)
    #expect(ServiceResult(.connection, milliseconds: 10).responseSpeed == nil)
    #expect(ServiceResult(.normal, milliseconds: 20, code: 403).accessTitle == "符合预期")
}

@Test func serviceRequiresLiveRevision() async throws {
    let session = RuntimeSession(bridge: MockBridge())
    let input = try RuntimeConfiguration(configuration: combine(mode: .direct), documents: [:],
                                         library: .init(), settings: .init(), target: .localOnly)
    let first = try await session.apply(input)
    let target = ServiceTarget.defaults[0]
    #expect(try await session.checkService(target, revision: first.revision).exit == "模拟")
    _ = try await session.apply(input, restart: true)
    await #expect(throws: RuntimeFailure.unavailable) { try await session.checkService(target, revision: first.revision) }
    await session.stop()
    await #expect(throws: RuntimeFailure.unavailable) { try await session.checkService(target, revision: first.revision) }
}

@Test func serviceResultCapturesReportedExitRegion() {
    let chain = Connection.Exit(.proxy, "示例链路 A", region: .country("US"))
    let result = ServiceResult(.normal, outlet: chain)
    #expect(result.exit == chain.name)
    #expect(result.exitRegion == .country("US"))
    #expect(ServiceResult(.timeout, outlet: .init(.proxy, "🇯🇵 东京")).exitRegion == .country("JP"))
    #expect(ServiceResult(.normal, outlet: .direct).exit == "直连")
    #expect(ServiceResult(.normal, outlet: .direct).exitRegion == nil)
    #expect(ServiceResult(.connection, outlet: .reject).exitRegion == nil)
    #expect(ServiceResult(.failed).exit == nil)
    #expect(ServiceResult(.failed).exitRegion == nil)
}

@Test func serviceDiagnosticsRetainEachAttempt() throws {
    let payload = """
    {"Code":204,"Milliseconds":500,"Exit":"","Rule":"","Payload":"","Failure":"",
     "Samples":[{"hop":0,"retry":false,"failed":true,"steps":[{"phase":"tcp","ms":23},{"phase":"tunnel","ms":277}]},
                {"hop":0,"retry":true,"failed":false,"steps":[{"phase":"headers","ms":200}]}]}
    """
    let report = try JSONDecoder().decode(MihomoController.Report.self, from: Data(payload.utf8))
    let samples = try #require(report.samples)
    #expect(samples.count == 2)
    #expect(samples.first?.failedPhase == .tunnel)
    #expect(samples.last?.retry == true)
    #expect(samples.last?.failedPhase == nil)
    #expect(samples.last?.steps == [.init(.headers, 200)])
}
