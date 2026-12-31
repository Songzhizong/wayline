import Foundation
import Testing
import WaylineApplication
@testable import WaylineDomain

@Suite struct RuleVerificationTests {
    let start = Date()
    let revision = UUID()
    let session = Date(timeIntervalSince1970: 1_700_000_000)
    let target = "group:sample"
    let rule: PersonalRule = {
        var row = PersonalRule()
        row.name = "示例规则"
        row.addresses = ["+.example.org"]
        row.exit = .personal(UUID())
        return row
    }()

    func row(_ id: UUID? = nil, host: String = "login.example.org", age: Double = 1, internalFlow: Bool = false,
             revision: UUID? = nil, session: Date? = nil, process: String? = "Example", node: String = "示例节点 01",
             outlet: String? = "group:sample", ip: String? = nil, port: Int = 443, transport: String = "TCP") -> Connection {
        var value = Connection(session: session ?? self.session, started: start.addingTimeInterval(age),
            process: .init(name: process), host: host, ip: ip, port: port, transport: transport,
            inbound: internalFlow ? "Inner" : "HTTP", capture: "", domainSource: nil,
            origin: id == nil ? .configuration : .personal, rule: "示例规则", ruleID: id, exit: .init(.proxy, node),
            revision: revision ?? self.revision, profile: "")
        value.outletIDs = [outlet].compactMap { $0 }
        return value
    }

    func run(_ item: PersonalRule? = nil, scope: VerificationScope = .init(), existing: [Connection] = []) -> RuleVerification {
        .init(rule: item ?? rule, target: target, revision: revision, session: session, start: start,
              scope: scope, existing: existing)
    }

    @Test func mixedGroupUsesTheMatchedMembersTarget() {
        var custom = rule.copy()
        custom.hasCustomExit = true
        custom.exit = .direct
        var group = PersonalRule()
        group.exit = rule.exit
        group.members = [rule, custom]
        var test = RuleVerification(rule: group, target: target, memberTargets: [rule.id: target, custom.id: "DIRECT"],
                                    revision: revision, session: session, start: start)
        test.observe([row(rule.id), row(custom.id, outlet: "DIRECT"), row(custom.id)])
        #expect(test.records.map(\.finding) == [.confirmed, .confirmed, .otherOutlet])
    }

    @Test func observationWindowAndFrozenIdentity() {
        let baseline = row(rule.id, age: 0)
        let next = row(rule.id, node: "示例节点 02")
        var test = run(existing: [baseline])
        test.observe([baseline, row(age: -1), row(internalFlow: true), row(revision: UUID()),
                      row(session: start), row(host: "example.net"), next])
        test.observe([next, row(rule.id)])
        test.finish()
        test.observe([row()])
        #expect(test.result == .confirmed)
        #expect(test.counts.total == 2)
        #expect(test.previous.count == 2)
        #expect(test.records.first?.row.exit.name == "示例节点 02")
    }

    @Test func sameOutletCanHideAnEarlierRuleAndSameNameCanHideAnotherOutlet() {
        var test = run()
        var protection = row(rule.id)
        protection.protection = true
        test.observe([row(UUID()), row(rule.id, outlet: "group:another"), protection])
        test.finish()
        #expect(test.result == .mismatch)
        #expect(test.records.map(\.finding) == [.otherRule, .otherOutlet, .protection])
    }

    @Test func ambiguousRuleAndMissingOutletCannotConfirmRouting() {
        var test = run()
        var ambiguous = row(host: "example.net")
        ambiguous.candidateRuleIDs = [rule.id, UUID()]
        test.observe([ambiguous, row(rule.id, outlet: nil)])
        test.finish()
        #expect(test.result == .unknown)
        #expect(test.counts.unknown == 2)
    }

    @Test func serviceAndApplicationScopeAreNotRoutingEvidence() {
        var item = rule
        item.processes = ["Example"]
        item.addresses = ["custom.example.net"]
        item.serviceIDs = ["example"]
        item.serviceAddresses = ["+.example.org"]
        item.excludedAddresses = ["skip.example.org"]
        item.ports = "443/8443"
        item.transport = .tcp
        var test = run(item)
        test.observe([row(host: "skip.example.org"), row(host: "example.net"), row(process: "Other"),
                      row(transport: "UDP"), row(port: 80), row(process: nil),
                      row(host: "custom.example.net"), row(item.id, process: nil)])
        test.finish()
        #expect(test.counts.total == 3)
        #expect(test.records.map(\.finding) == [.uncertainScope, .otherRule, .confirmed])
        #expect(test.result == .partial)
    }

    @Test func invalidPortsCannotScopeAnUnrestrictedRule() {
        var scope = VerificationScope()
        for port in [0, -1, 65536] {
            scope.port = port
            #expect(!scope.fits(rule, processes: []))
        }
        scope.port = 65535
        #expect(scope.fits(rule, processes: []))
    }

    @Test func narrowScopeNeverExpandsOrAttributesCounters() {
        let seed = row(rule.id)
        var test = run(scope: VerificationScope(seed))
        test.observe([row(rule.id, host: "api.example.org"), row(rule.id, process: "Other"),
                      row(rule.id, port: 8443), row(rule.id, transport: "UDP")])
        test.finish()
        test.compareHits(before: [rule.id: 0], after: [rule.id: 5])
        #expect(test.result == .empty && !test.hitSignal)
    }

    @Test func groupMembersAndInterruption() {
        var group = PersonalRule()
        group.exit = rule.exit
        var other = rule.copy()
        other.addresses = ["example.net"]
        var disabled = rule.copy()
        disabled.enabled = false
        disabled.addresses = ["example.com"]
        group.members = [rule, other, disabled]
        var test = run(group)
        test.observe([row(rule.id), row(host: "example.net"), row(host: "example.com")])
        test.finish(interrupted: true)
        test.observe([row(other.id)])
        test.finish()
        #expect(test.result == .interrupted)
        #expect(test.memberCounts[rule.id]?.result == .confirmed)
        #expect(test.memberCounts[other.id]?.result == .mismatch)
        #expect(test.memberCounts[disabled.id] == nil)
        #expect(test.counts.total == 2)
    }

    @Test func aLaterIPDoesNotDisproveAMatchingDomain() {
        var item = rule
        item.addresses.append("192.0.2.0/24")
        var test = run(item)
        test.observe([row(host: "example.net", ip: "192.0.2.12"), row(host: "login.example.org", ip: "192.0.2.12")])
        #expect(test.records.map(\.finding) == [.uncertainScope, .otherRule])
    }

    @Test func oldTrafficAndLateFailuresDoNotDisappearFromTheSummary() {
        var old = row(rule.id, age: -1)
        var test = run(existing: [old])
        old.uploaded += 1
        test.observe([old] + (0..<500).map { _ in row(rule.id) })
        test.observe([row(UUID())])
        test.finish()
        #expect(test.result == .partial && test.previousTraffic)
        #expect(test.counts.total == 501 && test.records.count == 500)
        #expect(test.example?.finding == .otherRule)
        #expect(test.hostCounts["login.example.org"]?.result == .partial)
        #expect(test.memberExamples[rule.id]?.finding == .otherRule)
    }

    @Test func countersAndGapsAreOnlyHints() {
        var test = run()
        test.missedSample()
        test.finish()
        test.compareHits(before: [rule.id: 2], after: [rule.id: 3])
        #expect(test.hitSignal && test.incomplete && test.result == .unknown)
        test.compareHits(before: [rule.id: 2], after: [rule.id: 1])
        #expect(!test.hitSignal)
    }

    @Test func noSampleIsDifferentFromAnEmptySnapshot() {
        var early = run()
        early.finish()
        #expect(early.result == .unknown && early.incomplete)
        var empty = run()
        empty.observe([])
        empty.finish()
        #expect(empty.result == .empty && !empty.incomplete)
    }

    @Test func oldTrafficOutsideDetailLimitAndDuplicateRows() {
        let rows = (0..<51).map { _ in row(rule.id, age: -1) }
        var test = run(existing: rows + rows)
        var last = rows[50]
        last.downloaded += 32
        test.observe([last])
        #expect(test.previous.count == 50 && test.previousCount == 51 && test.previousTraffic)
    }

    @Test func nameAloneDoesNotIdentifyAnExecutable() {
        var item = rule
        item.bundlePaths = ["/Applications/Example.app"]
        var test = run(item)
        test.observe([row(), row(host: "other.example.net")])
        #expect(test.records.map(\.finding) == [.uncertainScope])
        #expect(test.memberCounts.isEmpty)
    }

    @Test func aResolvedIPCannotOverrideAMoreCertainMember() {
        var network = rule.copy()
        network.addresses = ["192.0.2.0/24"]
        var group = PersonalRule()
        group.members = [rule, network]
        group.exit = rule.exit
        var test = run(group)
        test.observe([row(ip: "192.0.2.12"), row(host: "other.example.net", ip: "192.0.2.12")])
        #expect(test.memberCounts[rule.id]?.mismatch == 1 && test.memberCounts[network.id] == nil)
        #expect(test.counts.unknown == 1)
    }

    @Test func filtersPreserveServiceExclusionsAndAddressBoundaries() {
        var item = rule
        item.serviceIDs = ["example"]
        item.serviceAddresses = ["*.example.org", "+.example.net", "192.0.2.128/25", "2001:db8::/48"]
        item.excludedAddresses = ["skip.example.org", "192.0.2.130"]
        item.addresses = ["skip.example.org"]
        var test = run(item)
        for host in ["example.org", "a.example.org", "skip.example.org", "example.net", "x.example.net.",
                     "notexample.net", "192.0.2.127", "192.0.2.128", "192.0.2.130", "2001:db8::1", "2001:db8:1::1"] {
            let connection = row(host: host)
            let expected = RuleCoverage.matches(item, process: connection.process, hosts: [host], port: 443, transport: "TCP")
            #expect(test.related(connection) == expected)
        }
        test.observe([row(host: "example.net", ip: "192.0.2.130")])
        #expect(test.records.first?.finding == .uncertainScope)
    }

    @Test func seedUsesTheAddressAllowedByTheRule() throws {
        var item = rule
        item.addresses = ["2001:db8::/32"]
        let seed = row(ip: "2001:db8::1")
        let scope = try #require(VerificationScope(seed, for: item))
        #expect(scope.contains(row(ip: "2001:0db8:0:0:0:0:0:1")))
        #expect(!scope.contains(row(process: "Other", ip: seed.ip)))
        #expect(!scope.contains(row(ip: seed.ip, port: 8443)))
        #expect(VerificationScope(row(internalFlow: true), for: rule) == nil)
        var name = row(host: "other.example.net")
        name.sniffHost = "LOGIN.EXAMPLE.ORG."
        let domain = try #require(VerificationScope(name, for: rule))
        #expect(domain.contains(row()))
        #expect(!domain.fits(rule, processes: []))
        item.addresses = ["other.example.net"]
        let original = try #require(VerificationScope(name, for: item))
        #expect(original.host == "other.example.net")
        #expect(original.contains(row(host: "OTHER.EXAMPLE.NET.")))
        // The original name does not override new evidence of a different target.
        #expect(!original.contains(name))
        item.addresses = ["unrelated.example.org"]
        #expect(VerificationScope(name, for: item) == nil)
    }
}
