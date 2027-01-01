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
    for code in 100...599 {
        let result = ServiceResult(ServiceResult.classify(code: code, expected: nil), milliseconds: 128, code: code)
        #expect(result.passed)
        #expect(result.state == ((200...299).contains(code) ? .normal : .reachable))
        #expect(result.httpStatus?.hasPrefix("\(code) · ") == true)
    }
    for code in [0, 99, 600, 999] {
        let result = ServiceResult(ServiceResult.classify(code: code, expected: nil), milliseconds: 128, code: code)
        #expect(!result.passed)
        #expect(result.httpStatus == nil)
        #expect(result.responseSpeed == nil)
    }
    let exhausted = ServiceResult(.localResource)
    #expect(!exhausted.passed && !exhausted.isServiceIssue)
    #expect(exhausted.responseSpeed == nil && exhausted.httpStatus == nil)
    #expect(!ServiceResult(.normal).isServiceIssue)
    #expect(ServiceResult(.reachable).isServiceIssue)
    for failure in [ServiceResult.State.timeout, .tls, .connection, .redirect, .failed] {
        #expect(!ServiceResult(failure, milliseconds: 5000).passed)
    }
}

@Test func serviceStatusMeanings() {
    for (code, meaning) in [(302, "临时重定向"), (401, "需要认证"), (403, "请求被拒绝"), (404, "未找到资源"),
                            (429, "请求过于频繁"), (500, "服务器内部错误"), (503, "服务暂不可用")] {
        let result = ServiceResult(ServiceResult.classify(code: code, expected: nil), milliseconds: 128, code: code)
        #expect(result.httpStatus == "\(code) · \(meaning)")
    }
}

@Test func serviceCheckRequiresExactMatchWhenConfigured() {
    for code in [200, 204, 302, 401, 403, 404, 429, 500, 599] {
        #expect(ServiceResult.classify(code: code, expected: code) == .normal)
        let mismatch = ServiceResult(ServiceResult.classify(code: code, expected: 201), milliseconds: 128, code: code)
        #expect(!mismatch.passed)
    }
}

@Test func serviceResponseSpeedIsIndependentOfAccess() {
    for (ms, speed) in [(999, ServiceResult.ResponseSpeed.normal), (1000, .slow), (2999, .slow), (3000, .verySlow)] {
        let success = ServiceResult(ServiceResult.classify(code: 200, expected: nil), milliseconds: ms, code: 200)
        let blocked = ServiceResult(ServiceResult.classify(code: 403, expected: 200), milliseconds: ms, code: 403)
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
    #expect(ServiceResult(.normal, code: 204, samples: samples).failedPhase == nil)
    #expect(ServiceResult(.redirect, samples: samples).failedPhase == nil)
}

@Test func serviceFailureUsesOnlyTheFinalAttempt() {
    let first = ServiceSample(failed: true, steps: [.init(.tcp, 40)])
    let last = ServiceSample(hop: 1, retry: true, failed: true, steps: [.init(.connect, 100), .init(.tlsReply, 860)])
    #expect(ServiceResult(.timeout, samples: [first, last]).failedPhase == .tlsReply)
    #expect(ServiceResult(.connection, samples: [first, .init(failed: true, steps: [])]).failedPhase == nil)
    #expect(ServiceResult(.timeout).failedPhase == nil)
    #expect(ServiceResult(.forbidden, code: 403, samples: [first]).failedPhase == nil)
}

@Test func serviceGuidanceFollowsFinalProbeEvidence() {
    let timeout = ServiceSample(failed: true, steps: [.init(.headers, 80)])
    #expect(ServiceResult(.normal, code: 403, samples: [timeout]).guidance == nil)
    #expect(ServiceResult(.reachable, code: 401).guidance == nil)
    #expect(ServiceResult(.timeout, samples: [timeout]).guidance != ServiceResult(.timeout).guidance)
    #expect(ServiceResult(.localResource).guidance != ServiceResult(.connection).guidance)
    #expect(ServiceResult(.forbidden, code: 403).guidance != ServiceResult(.forbidden, code: 429).guidance)
    #expect(ServiceResult(.unavailable).guidance != nil)
}
