import Foundation
import Testing
@testable import WaylineDomain
import WaylineApplication
import WaylinePersistence
@testable import WaylineBridgeMihomo

@Suite struct ConnectionRuleTests {
    private let scopes = RuleDomainScopes(list: "org\nco.uk\ngithub.io\n*.ck\n!www.ck\nxn--55qx5d.cn")

    @Test func exactThenParentScopes() {
        #expect(scopes.choices(for: "api.ads.region.example.org.") == [
            .exact("api.ads.region.example.org"), .subdomains("ads.region.example.org"),
            .subdomains("region.example.org"), .subdomains("example.org"), .entireDomain("example.org")
        ])
        #expect(scopes.choices(for: "example.org") == [.exact("example.org"), .entireDomain("example.org")])
        for name in ["localhost", "192.0.2.12", "2001:db8::1", "co.uk", "a.ck", "github.io"] {
            #expect(scopes.choices(for: name) == [.exact(name)])
        }
        for root in ["example.co.uk", "example.github.io", "example.a.ck", "www.ck", "example.xn--55qx5d.cn"] {
            #expect(scopes.choices(for: "a." + root) == [.exact("a." + root), .subdomains(root), .entireDomain(root)])
        }
        #expect(scopes.choices(for: "a.example.公司.cn").last == .entireDomain("example.xn--55qx5d.cn"))
        #expect(RuleDomainScopes(list: "").choices(for: "a.example.org") == [.exact("a.example.org")])
        for invalid in ["", "a..org", "*.org", "192.0.2.12/32", "a.example.org;b.example.org"] {
            #expect(scopes.choices(for: invalid).isEmpty)
        }
    }

    @Test func blocklistAndScopeCoverage() throws {
        var list = PersonalRule.blocklist(named: "示例规则")
        #expect(list.supportsQuickBlock)
        list = try list.adding(.address(.subdomains("example.org"))).rule
        #expect(try list.adding(.address(.exact("a.b.EXAMPLE.org"))).rule == list)
        #expect(try list.adding(.address(.subdomains("b.example.org"))).rule == list)
        list = try list.adding(.address(.entireDomain("example.org"))).rule
        #expect(list.addresses == ["*.example.org", "example.org"])
        #expect(list.exit == .reject && list.issue == nil)
        for host in ["example.org", "a.b.example.org", "otherexample.org"] {
            #expect(RuleCoverage.matches(list, process: .init(), hosts: [host], port: 443, transport: "TCP") == (host != "otherexample.org"))
        }
        list.name = "示例规则 B"
        list.enabled = false
        let restored = try JSONDecoder().decode(PersonalRule.self, from: JSONEncoder().encode(list))
        #expect(restored.supportsQuickBlock && !restored.enabled && !restored.copy().supportsQuickBlock)
        list.exit = .direct
        #expect(!list.supportsQuickBlock)
    }

    @Test func appendOnlyOneCondition() throws {
        var rule = PersonalRule()
        rule.name = "示例规则"
        rule.exit = .direct
        rule.ports = "443"
        rule.transport = .tcp
        rule.addresses = ["192.0.2.0/24"]
        rule.processes = ["Example"]
        #expect(try rule.adding(.address(.exact("192.0.2.12"))).rule == rule)
        #expect(try rule.adding(.application(.name("example"), identifier: nil)).rule == rule)
        let app = try rule.adding(.application(.bundle("/Applications/Test.app"), identifier: "org.example.test")).rule
        #expect(app.bundleIdentifiers?["/Applications/Test.app"] == "org.example.test")
        #expect(app.addresses == rule.addresses && app.processes == rule.processes)
        let result = try app.adding(.address(.entireDomain("example.org"))).rule
        #expect(result.applications == app.applications && result.ports == "443" && result.transport == .tcp)
        #expect(result.addresses == ["192.0.2.0/24", "example.org", "*.example.org"])
        #expect(result.exit == .direct && result.id == rule.id)
    }

    @Test func appendToPresetPinsItAndDetectsNarrowing() throws {
        var original = PersonalRule()
        original.name = "示例规则"
        original.exit = .direct
        original.processes = ["Example"]
        let list = PersonalRule.blocklist(named: "示例规则")
        let add = PersonalRule.Addition.address(.entireDomain("example.org"))
        let first = try ConnectionRuleChange(rules: [list, original], target: list, addition: add)
        #expect(first.rows == [first.rule, original])
        #expect(!first.narrows && !first.duplicate)
        for mode in RoutingMode.allCases {
            let plan = RulePlan(first.rows, paused: false, mode: mode)
            let entry = try #require(plan.prefix { _ in nil }.first)
            #expect(entry.text == "OR,((DOMAIN,example.org),(DOMAIN-WILDCARD,*.example.org)),REJECT")
        }
        var moved = first.rule
        moved.enabled = false
        let second = try ConnectionRuleChange(rules: [original, moved], target: moved, addition: .address(.exact("192.0.2.12")))
        #expect(second.rows == [second.rule, original] && !second.rule.enabled)
        let duplicate = try ConnectionRuleChange(rules: second.rows, target: second.rule, addition: add)
        #expect(duplicate.duplicate && duplicate.rows == second.rows)
        let address = try ConnectionRuleChange(rules: [original], target: original, addition: add)
        #expect(address.narrows && address.rule.applications == original.applications)
        let addition = PersonalRule.Addition.application(.name("Test"), identifier: nil)
        #expect(throws: SourceIssue.self) { try ConnectionRuleChange(rules: [moved], target: moved, addition: addition) }
        let ordinary = moved.copy()
        let app = try ConnectionRuleChange(rules: [ordinary], target: ordinary, addition: addition)
        #expect(app.narrows && !app.rule.supportsQuickBlock)
        #expect(throws: SourceIssue.stale) { try ConnectionRuleChange(rules: [], target: original, addition: add) }
        #expect(throws: SourceIssue.stale) { try ConnectionRuleChange(rules: second.rows, target: moved, addition: add) }
    }

    @Test func emptyPresetNeverMatchesOrShadowsOtherRules() throws {
        let library = PersonalLibrary()
        let empty = try #require(library.editableRules.first)
        #expect(library.editableRules.count == 1 && empty.supportsQuickBlock && empty.enabled)
        #expect(empty.issue == nil && empty.isEmptyBlocklist)
        #expect(!RuleCoverage.matches(empty, process: .init(), hosts: ["example.org"], port: 443, transport: "TCP"))
        #expect(throws: SourceIssue.self) { try empty.expression(target: "REJECT") }
        var ordinary = empty.copy()
        #expect(ordinary.issue != nil)
        ordinary.addresses = ["example.org"]
        ordinary.exit = .direct
        let old = try library.replacingRules([ordinary])
        #expect(old.editableRules == [empty, ordinary])
        #expect(RuleCoverage.warnings([empty, ordinary]).isEmpty)
        let full = try empty.adding(.address(.exact("example.org"))).rule
        let blocked = try old.replacingRules([full, ordinary])
        #expect(RuleCoverage.warnings(blocked.rules)[ordinary.id]?.complete == true)
        #expect(throws: SourceIssue.self) { try blocked.replacingRules([ordinary]) }
        var changed = full
        changed.exit = .direct
        #expect(throws: SourceIssue.self) { try blocked.replacingRules([changed, ordinary]) }
        let cleared = try blocked.replacingRules(old.editableRules)
        #expect(cleared.ruleSet.hasSameCoverage(as: old.ruleSet))
        #expect(!cleared.ruleSet.hasSameCoverage(as: blocked.ruleSet))
        #expect(cleared.editableRules == [empty, ordinary])
        #expect(throws: SourceIssue.self) { try cleared.replacingRules([ordinary]) }
    }

    @Test func clearedPresetStaysFirstAndDisabledAcrossReload() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = PersonalFiles(directory: folder)
        let library = try files.load().0
        var list = try #require(library.editableRules.first)
        list.enabled = false
        list.addresses = ["example.org", "*.example.org"]
        let ordinary = list.copy()
        let stored = try library.replacingRules([ordinary, list])
        let digest = try files.saveRules(stored, expected: nil)
        list.addresses.removeAll()
        _ = try files.saveRules(stored.replacingRules([ordinary, list]), expected: digest)
        let reopened = try files.load().0
        #expect(reopened.editableRules == [list, ordinary])
        let change = try ConnectionRuleChange(rules: reopened.editableRules, target: list, addition: .address(.exact("example.org")))
        #expect(!change.rule.enabled && !change.narrows && change.rows.first == change.rule)
    }

    @Test func legacyPriorityIsNormalizedOnceDuringMigration() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let dataFolder = folder.appending(path: "Data")
        let files = PersonalFiles(directory: dataFolder)
        var list = PersonalRule.defaultBlocklist
        list.addresses = ["login.example.org"]
        var allow = list.copy()
        allow.exit = .direct
        var other = list.copy()
        other.addresses = ["192.0.2.12"]
        let old = [allow, list, other]
        let expected = [list, allow, other]
        let library = try PersonalLibrary().replacingRules(old)
        #expect(library.rules == expected)
        let encoder = JSONEncoder()
        func legacy(_ data: Data, key: String) throws -> Data {
            var object = try #require(JSONSerialization.jsonObject(with: data) as? [String:Any])
            object[key] = try JSONSerialization.jsonObject(with: encoder.encode(old))
            return try JSONSerialization.data(withJSONObject: object)
        }
        let backup = try legacy(encoder.encode(library), key: "personalRules")
        #expect(try JSONDecoder().decode(PersonalLibrary.self, from: backup).rules == expected)
        let set = try legacy(encoder.encode(library.ruleSet), key: "rules")
        #expect(try JSONDecoder().decode(PersonalRuleSet.self, from: set).rules == expected)
        _ = try files.saveRules(library, expected: nil)
        let url = dataFolder.appending(path: "personal-rules.json")
        var v1 = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        v1["version"] = 1
        v1["blocklist"] = nil
        v1["items"] = nil
        let data = try legacy(JSONSerialization.data(withJSONObject: v1), key: "rules")
        try data.write(to: url)
        let loaded = try files.load().0
        #expect(loaded.editableRules == expected && loaded.ruleSet.revision == library.ruleSet.revision)
        let updated = try Data(contentsOf: url)
        #expect(updated != data)
        #expect(try files.load().0.editableRules == expected)
        #expect(try Data(contentsOf: url) == updated)
        #expect(RuleCoverage.warnings(old)[allow.id]?.earlier == list.id)
        for mode in RoutingMode.allCases {
            #expect(RulePlan(old, paused: false, mode: mode).personal == expected)
            #expect(RulePlan(old, paused: true, mode: mode).personal.isEmpty)
        }
    }

    @Test func customizedLegacyBlocklistRetainsOriginalConditions() throws {
        var customized = PersonalRule.blocklist(named: "示例规则")
        customized.addresses = ["example.org"]
        customized.processes = ["Test"]
        let encoder = JSONEncoder()
        var object = try #require(JSONSerialization.jsonObject(with: encoder.encode(PersonalLibrary())) as? [String:Any])
        object["personalRules"] = try JSONSerialization.jsonObject(with: encoder.encode([customized]))
        let data = try JSONSerialization.data(withJSONObject: object)
        let old = try JSONDecoder().decode(PersonalLibrary.self, from: data)
        let preserved = try #require(old.rules.first)
        #expect(old.editableRules.count == 2 && old.editableRules.first?.isEmptyBlocklist == true)
        #expect(preserved.id != customized.id && preserved.exit == .reject && preserved.processes == ["Test"])
        #expect(preserved.addresses == customized.addresses && preserved.name == customized.name)
        #expect(try JSONDecoder().decode(PersonalLibrary.self, from: data).rules == old.rules)
        #expect(RulePlan(old.editableRules, paused: false, mode: .direct).personal == [preserved])
    }
}
