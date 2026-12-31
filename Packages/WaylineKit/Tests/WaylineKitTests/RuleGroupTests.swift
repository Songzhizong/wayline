import Foundation
import Testing
import WaylineDomain
import WaylineApplication
@testable import WaylinePersistence
@testable import WaylineBridgeMihomo
import Yams

private func addressRule(_ host: String) -> PersonalRule {
    var row = PersonalRule()
    row.name = host
    row.addresses = [host]
    row.exit = .direct
    return row
}

private func ruleGroup(_ members: [PersonalRule]) -> PersonalRule {
    var group = PersonalRule()
    group.name = "示例规则组"
    group.members = members
    group.exit = .reject
    return group
}

@Test func ruleGroupRoutingAndOrigins() throws {
    let first = addressRule("login.example.org")
    var second = addressRule("api.example.org")
    second.enabled = false
    var group = ruleGroup([first, second])
    let last = addressRule("example.org")
    let library = try PersonalLibrary().replacingRules([group, last])
    #expect(library.editableRules.topLevelIndex(of: first.id) == 1)
    #expect(library.editableRules.topLevelIndex(of: last.id) == 2)
    let doc = try compilationDocument("""
    proxies:
      - {name: Example, type: http, server: proxy.example.org, port: 8080}
    rules: ['MATCH,DIRECT']
    """)
    let id = ConfigurationCatalog.identity(doc, doc[.nodes][0], .nodes)
    for mode in RoutingMode.allCases {
        let input = try compilationInput(doc, library: library, mode: mode, pin: id)
        let output = try MihomoCompiler.compile(input)
        let root = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
        let rows = try #require(root["rules"]?.array(of: String.self))
        #expect(rows.prefix(2) == ["DOMAIN,login.example.org,REJECT", "DOMAIN,example.org,DIRECT"])
        #expect(output.rules.prefix(2) == [.personal(first.id), .personal(last.id)])
        #expect(!rows.contains { $0.contains("api.example.org") })
    }
    #expect(RulePlan(library.rules, paused: true, mode: .rule).personal.isEmpty)
    #expect(RuleCoverage.warnings([group, first.copy()]).count == 1)
    group.enabled = false
    let paused = try library.replacingRules([group, last])
    #expect(!paused.ruleSet.hasSameCoverage(as: library.ruleSet))
    #expect(RuleCoverage.warnings([group, first.copy()]).isEmpty)
    #expect(RulePlan(paused.rules, paused: false, mode: .rule).personal == [last])
    group.enabled = true
    #expect(group.members.map(\.enabled) == [true, false])
}

@Test func ruleGroupEditsPreserveOrderAndIdentity() throws {
    let first = addressRule("login.example.org")
    let group = ruleGroup([])
    var another = ruleGroup([])
    another.exit = .direct
    var rows = [first, group, another]
    try rows.moveRule(first.id, to: group.id)
    #expect(rows.map(\.id) == [group.id, another.id])
    let member = try #require(rows.rule(id: first.id))
    #expect(member.exit == .reject)
    let change = try ConnectionRuleChange(rules: rows, target: member, addition: .address(.exact("api.example.org")))
    rows = change.rows
    #expect(rows[0].members.first?.addresses.count == 2)
    try rows.moveRule(first.id, to: another.id)
    #expect(rows[0].members.isEmpty)
    #expect(rows[1].members.first?.exit == .direct)
    try rows.moveRule(first.id, to: nil)
    #expect(rows.last?.id == first.id)
    try rows.moveRule(first.id, to: group.id)
    rows[0].enabled = false
    try rows.dissolveGroup(group.id)
    #expect(rows[0].id == first.id && !rows[0].enabled && rows[0].exit == .reject)
    #expect(throws: (any Error).self) { try rows.moveRule(first.id, to: group.id) }
    #expect(rows[0].id == first.id)
    for invalid in [[first, ruleGroup([first])], [ruleGroup([another])], [ruleGroup([.blocklist(named: "示例规则")])]] {
        #expect(throws: (any Error).self) { try PersonalLibrary().replacingRules(invalid) }
    }
}

@Test @MainActor func ruleGroupStorageAndBackupMerge() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = PersonalFiles(directory: root.appending(path: "Data"))
    let a = addressRule("login.example.org")
    let b = addressRule("api.example.org")
    var group = ruleGroup([a, b])
    let library = try PersonalLibrary().replacingRules([a])
    let digest = try files.save(library, expected: nil)
    let updated = try files.load().0.replacingRules([group])
    _ = try files.saveRules(updated, expected: digest)
    #expect(try files.load().0.rules == [group])
    let backup = try MaintenanceFiles(root: root).dataBackup(settings: nil, state: nil, login: nil, includeSources: true)
    let archive = try SettingsArchive.readBackup(backup.backup(password: nil))
    let target = root.appending(path: "restore")
    _ = try MaintenanceFiles(root: target).restore(archive, store: SettingsStore(repository: SettingsFiles(directory: target)))
    let restored = try PersonalFiles(directory: target.appending(path: "Data")).load().0
    #expect(restored.rules == [group])
    group.members = []
    group.exit = .direct
    let local = try library.replacingRules([group, a])
    let merged = try local.addingMissing(restored)
    #expect(merged.rules[0].members == [b])
    #expect(merged.rules[1] == a)
    #expect(try merged.addingMissing(restored).rules == merged.rules)
}

@Test func ruleGroupLogLinks() {
    let member = addressRule("login.example.org")
    let group = ruleGroup([member])
    var updated = group
    updated.members[0].enabled = false
    let toggled = ApplicationEvent.ruleChanges(from: [group], to: [updated])
    #expect(toggled.map(\.0) == [.ruleDisabled])
    #expect(toggled.first?.1 == member.id)
    updated = group
    updated.exit = .direct
    let changed = ApplicationEvent.ruleChanges(from: [group], to: [updated])
    #expect(changed.map(\.0) == [.ruleExit])
    #expect(changed.first?.1 == group.id)
}

@Test @MainActor func ruleProxyExitsRestoreWithProfile() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let data = root.appending(path: "Data")
    let sources = SubscriptionFiles(data: data, subscriptions: root.appending(path: "Subscriptions"))
    var feed = Subscription(name: "示例订阅 A", host: "example.org")
    try sources.register(feed.id, url: URL(string: "https://example.org/feed")!)
    let version = UUID()
    let yaml = """
    proxies: [{name: Work, type: http, server: proxy.example.org, port: 8080}]
    proxy-groups: [{name: Office, type: select, proxies: [Work]}]
    rules: ['MATCH,Office']
    """
    try sources.writeCache(Data(yaml.utf8), for: feed.id, version: version)
    feed.cacheID = version
    try sources.save([feed])
    var group = ruleGroup([addressRule("login.example.org")])
    group.exit = .configurationGroup(source: feed.id, name: "Office")
    var rule = addressRule("api.example.org")
    rule.exit = .defaultProxy
    let library = try PersonalLibrary().replacingRules([group, rule])
    _ = try PersonalFiles(directory: data).save(library, expected: nil)
    let snapshot = try MaintenanceFiles(root: root).dataBackup(settings: nil, state: nil, login: nil, includeSources: true)
    let archive = try SettingsArchive.readBackup(snapshot.backup(password: nil))
    let target = root.appending(path: "restore")
    _ = try MaintenanceFiles(root: target).restore(archive, store: SettingsStore(repository: SettingsFiles(directory: target)))
    #expect(try PersonalFiles(directory: target.appending(path: "Data")).load().0.rules == [group, rule])
}

@Test func customMemberExitRoutingAndMoves() throws {
    var first = addressRule("login.example.org")
    first.hasCustomExit = true
    let second = addressRule("api.example.org")
    var group = ruleGroup([first, second])
    group.exit = .direct
    #expect(group.followingMembers.map(\.id) == [second.id])
    group.exit = .reject
    #expect(group.copy().members.map(\.exit) == [.direct, .reject])
    var rows = [group]
    #expect(rows.exitOwners.map(\.id) == [group.id, first.id])
    let mixed = try PersonalLibrary().replacingRules(rows)
    let output = try MihomoCompiler.compile(compilationInput(library: mixed, mode: .direct))
    let yaml = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
    let compiled = try #require(yaml["rules"]?.array(of: String.self))
    #expect(compiled.prefix(2) == ["DOMAIN,login.example.org,DIRECT", "DOMAIN,api.example.org,REJECT"])
    #expect(output.rules.prefix(2) == [.personal(first.id), .personal(second.id)])
    var restored = try #require(rows.rule(id: first.id))
    restored.hasCustomExit = false
    try rows.storeRule(restored, in: group.id)
    #expect(rows.rule(id: first.id)?.exit == .reject)
    group.enabled = false
    rows = [group]
    #expect(RulePlan(rows, paused: false, mode: .rule).personal.isEmpty)
    #expect(rows.exitOwners.allSatisfy { !$0.enabled })
    try rows.dissolveGroup(group.id)
    #expect(rows.map(\.exit) == [.direct, .reject])
    #expect(rows.allSatisfy { !$0.enabled && !$0.hasCustomExit })
    let other = ruleGroup([])
    rows = [group, other]
    try rows.moveRule(first.id, to: other.id)
    #expect(rows.rule(id: first.id)?.hasCustomExit == true)
    try rows.moveRule(first.id, to: nil)
    first.hasCustomExit = false
    #expect(rows.last == first)
    first.hasCustomExit = true
    let source = UUID()
    first.exit = .node(source: source, name: "示例节点 01")
    group.members = [first, second]
    let library = try PersonalLibrary().replacingRules([group])
    #expect(library.references(to: source, document: nil).map(\.owner) == [first.id])
    group.enabled = true
    let broken = try library.replacingRules([group])
    #expect {
        try combine(library: broken, mode: .direct)
    } throws: { error in
        guard case ConfigurationComposer.Issue.personal(let failure) = error else { return false }
        return failure.id == first.id && failure.isOutlet
    }
    first.exit = .personal(UUID())
    group.members = [first]
    #expect(throws: (any Error).self) { try PersonalLibrary().replacingRules([group]) }
}
