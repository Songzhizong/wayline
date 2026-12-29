import Foundation
import Testing
import WaylineDomain
import WaylineApplication

@Test func selectionUsesOnlyOriginalHostAndExplicitService() throws {
    for bad in ["http://a..b/", "http://a:/", "http://a:0", "http://a:65536", "https://a@b", "https://a/#frag", "ftp://a"] {
        #expect(ServiceSelection.host(ServiceTarget("Test", bad)) == nil)
    }
    for host in ["login.example.org", "192.0.2.12", "[2001:db8::1]"] {
        let target = ServiceTarget("Test", "https://\(host):8080/path?a=b")
        let rule = try ServiceSelection.draft(target, service: nil, exit: .direct, tcpOnly: true)
        #expect(rule.addresses == [host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))])
        #expect(rule.transport == .tcp && rule.serviceIDs == nil && rule.ports.isEmpty)
        #expect(ServiceSelection.related([rule], service: nil, host: "example.org").isEmpty)
    }
}

@Test func selectionRanksExpectedBeforeFastRejections() {
    let cases = [(403, 280), (200, 320), (429, 2), (451, 300), (200, 320), (503, 1)]
    let values = cases.map { ServiceResult(ServiceResult.classify(code: $0.0, expected: 200), milliseconds: $0.1, code: $0.0) }
    let ranked = values.indices.sorted { ServiceSelection.rank(values[$0]) < ServiceSelection.rank(values[$1]) }
    #expect(ranked == [1, 4, 0, 3, 2, 5])
    #expect(ServiceResult.classify(code: 401, expected: 401) == .normal)
    #expect(ServiceResult.classify(code: 403, expected: nil) == .reachable)
    #expect(ServiceSelection.rank(ServiceResult(.timeout, milliseconds: 1)) > ServiceSelection.rank(values[5]))
    #expect(ServiceSelection.rank(nil) > ServiceSelection.rank(ServiceResult(.tls)))
}

@Test func selectionChecksReviewedPresetAgainstCurrentServiceData() throws {
    let target = ServiceTarget("Example", "https://github.com/")
    let covered = try RoutingServices(entries: ["github": [RoutingAddress("github.com")]])
    let changed = try RoutingServices(entries: ["github": [RoutingAddress("example.org")]])
    #expect(ServiceSelection.service(for: target, in: covered) == "github")
    #expect(ServiceSelection.service(for: target, in: changed) == nil)
    #expect(ServiceSelection.service(for: ServiceTarget("GitHub", "https://github.com/login"), in: covered) == nil)
    var specific = try ServiceSelection.draft(target, service: "github", exit: .direct, tcpOnly: false)
    specific.ports = "443"
    specific.excludedAddresses = ["login.example.org"]
    specific.enabled = false
    let exact = try ServiceSelection.draft(target, service: nil, exit: .direct, tcpOnly: false)
    var sameName = exact.copy()
    sameName.addresses = ["example.org"]
    let candidates = ServiceSelection.related([sameName, specific, exact], service: "github", host: "github.com")
    #expect(candidates == [specific, exact])
}

@Test func selectionMatchesEnabledMembersAndReviewedTargetsOnly() throws {
    let services = try RoutingServices(entries: ["github": [RoutingAddress("github.com")]])
    var saved = ServiceTarget("Example", "https://github.com/")
    saved.method = "HEAD"
    saved.expected = 204
    let custom = ServiceTarget("Example", "https://login.example.org/private")
    func match(_ rule: PersonalRule) -> ServiceTarget? {
        ServiceSelection.target(for: rule, in: services, saved: [custom, saved])
    }
    var rule = PersonalRule()
    rule.name = "GitHub"
    rule.addresses = ["login.example.org", "192.0.2.0/24"]
    #expect(match(rule) == nil)
    rule.addresses = ["*.google.com"]
    #expect(match(rule)?.address == "https://www.google.com/generate_204")
    rule.serviceIDs = ["github"]
    #expect(match(rule) == saved)
    rule.excludedAddresses = ["github.com"]
    #expect(match(rule)?.address == "https://www.google.com/generate_204")
    var next = PersonalRule()
    next.addresses = ["github.com"]
    var group = PersonalRule()
    group.members = [rule, next]
    #expect(match(group)?.address == "https://www.google.com/generate_204")
    rule.enabled = false
    group.members = [rule, next]
    #expect(match(group) == saved)
    group.members = [rule]
    #expect(match(group) == nil)
}

@Test func selectionChecksBothDirectionsWhenEnablingRules() {
    var service = PersonalRule()
    service.addresses = ["+.example.org"]
    var specific = PersonalRule()
    specific.addresses = ["api.example.org"]
    var group = PersonalRule()
    group.members = [specific]
    let id = service.id
    #expect(RuleCoverage.firstOverlap(for: id, in: [service, group], includingLater: true)?.id == specific.id)
    #expect(RuleCoverage.firstOverlap(for: id, in: [service, group], includingLater: false) == nil)
    #expect(RuleCoverage.firstOverlap(for: id, in: [group, service], includingLater: false)?.id == specific.id)
    group.enabled = false
    #expect(RuleCoverage.firstOverlap(for: id, in: [service, group], includingLater: true) == nil)
    specific.addresses = ["unrelated.example.net"]
    #expect(RuleCoverage.firstOverlap(for: id, in: [service, specific], includingLater: true) == nil)
}
