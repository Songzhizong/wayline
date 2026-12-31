import Foundation
import Testing
import WaylineApplication
@testable import WaylineDomain
@testable import WaylinePersistence
@testable import WaylineBridgeMihomo
import Yams

private struct RuleStore {
    let root: URL
    init(_ root: URL = .temporaryDirectory.appending(path: UUID().uuidString)) { self.root = root }
    var data: URL { root.appending(path: "Data") }
    var file: URL { data.appending(path: "personal-rules.json") }
    var proxies: URL { data.appending(path: "personal.json") }
    var files: PersonalFiles { PersonalFiles(directory: data) }
    var maintenance: MaintenanceFiles { MaintenanceFiles(root: root) }

    func catalog(_ entries: [String: [String]]) throws {
        let catalog = try RoutingServices(entries: entries.mapValues { try $0.map(RoutingAddress.init) })
        try PrivateFiles.write(JSONEncoder().encode(catalog), to: files.serviceFile)
    }

    func object() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    func seed() throws {
        try catalog(["alpha": ["local.example.org"]])
        try files.withWriter {
            try files.initializeLocked([.init(name: "示例规则组", services: [.init(id: "alpha", name: "示例规则")])])
        }
    }

    func archive(settings: AppSettings? = nil) throws -> SettingsArchive {
        try maintenance.dataBackup(settings: settings, state: nil, login: nil, includeSources: true)
    }
}

private func serviceRule(_ ids: [String] = ["alpha"]) -> PersonalRule {
    var row = PersonalRule()
    row.name = "示例规则"
    row.serviceIDs = ids
    row.exit = .reject
    return row
}

@Test func routingV3MigratesSplitFilesOnce() throws {
    for version in [1, 2] {
        let store = RuleStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        var row = PersonalRule()
        row.name = "示例规则"
        row.processes = ["Literal*?", "/Applications/Example.app"]
        row.processPatterns = ["Sample*", "/opt/*/bin/example"]
        row.bundlePaths = ["/Applications/Example.app"]
        row.bundleIdentifiers = ["/Applications/Example.app": "org.example.app"]
        row.addresses = ["example.org", "*.example.org", "192.0.2.12", "2001:db8::/32"]
        row.transport = .tcp
        row.ports = "443/8000-8010"
        row.exit = .node(source: UUID(), name: "示例节点 01")
        var child = row.copy()
        child.enabled = false
        var group = PersonalRule()
        group.name = "示例规则组"
        group.members = [child]
        group.enabled = false
        group.exit = .direct
        var empty = group.copy()
        empty.members = []
        var list = PersonalRule.defaultBlocklist
        list.enabled = false
        list.addresses = ["192.0.2.12"]
        let rows = version == 1 ? [list, row] : [list, row, group, empty]
        let lib = try PersonalLibrary().replacingRules(rows)
        _ = try store.files.save(lib, expected: nil)
        let resources = try Data(contentsOf: store.proxies)
        let id = try #require(store.object()["storeID"] as? String)
        let legacy: [String: Any] = [
            "version": version, "storeID": id, "revision": lib.ruleSet.revision.uuidString,
            "rules": try JSONSerialization.jsonObject(with: JSONEncoder().encode(rows))
        ]
        let bytes = try JSONSerialization.data(withJSONObject: legacy)
        try bytes.write(to: store.file)
        let migrated = try store.files.load()
        #expect(migrated.0.rules == rows)
        #expect(!migrated.0.isInitialRuleSet)
        #expect(try Data(contentsOf: store.proxies) == resources)
        let v3 = try store.object()
        #expect(v3["version"] as? Int == 3)
        #expect(v3["storeID"] as? String == id)
        #expect(v3["rules"] == nil)
        let items = try #require(v3["items"] as? [[String: Any]])
        #expect(items.count == rows.count - 1)
        if version == 2 {
            let members = try #require(items[1]["rules"] as? [[String: Any]])
            #expect(members.first?["outbound"] == nil && items[1]["match"] == nil)
        }
        let folder = store.root.appending(path: "Recovery/BeforeRulesV3")
        let again = try store.files.load()
        #expect(again.1 == migrated.1 && again.0.rules == rows)
        let copies = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(copies.count == 2)
        let source = try #require(copies.first { $0.lastPathComponent.hasPrefix("personal-rules-") })
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try FileManager.default.attributesOfItem(atPath: source.path)[.posixPermissions] as? Int == 0o600)
    }
}

@Test func routingV3RefusesLossyReads() throws {
    let store = RuleStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    var row = serviceRule()
    row.processes = ["Example"]
    _ = try store.files.save(PersonalLibrary().replacingRules([row]), expected: nil)
    let initial = try store.object()
    let item = try #require((initial["items"] as? [[String: Any]])?.first)
    for bad in [
        ["version": 5], ["storeID": UUID().uuidString], ["items": [item, item]],
        ["items": [item.merging(["outbound": ["type": "unknown"]]) { $1 }]],
        ["items": [item.merging(["match": ["network": "udp", "destination": ["excludedAddresses": []]]]) { $1 }]],
        ["items": [item.merging(["match": ["network": "tcp", "futureCondition": true]]) { $1 }]],
        ["items": [item.merging(["match": ["destination": ["addresses": [["type":"domain", "value":"*.example.org"]]]]]) { $1 }]]
    ] as [[String: Any]] {
        let bytes = try JSONSerialization.data(withJSONObject: initial.merging(bad) { $1 })
        try bytes.write(to: store.file)
        #expect(throws: (any Error).self) { try store.files.load() }
        #expect(try Data(contentsOf: store.file) == bytes)
    }
}

@Test func routingV3ServiceRevisionAndMatching() throws {
    let store = RuleStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    try store.catalog(["alpha": ["+.example.org", "192.0.2.0/24"], "beta": ["2001:db8::/32"]])
    var row = serviceRule(["alpha", "alpha", "beta"])
    row.excludedAddresses = ["login.example.org", "192.0.2.12", "2001:db8::1"]
    row.processes = ["Example"]
    row.ports = "443"
    _ = try store.files.save(PersonalLibrary().replacingRules([row]), expected: nil)
    let first = try store.files.load()
    let rule = try #require(first.0.rules.first)
    #expect(rule.serviceIDs == ["alpha", "beta"])
    let raw = try String(contentsOf: store.file, encoding: .utf8)
    #expect(!raw.contains("192.0.2.0/24") && !raw.contains("serviceAddresses"))
    let input = try compilationInput(library: first.0, mode: .direct)
    let result = try MihomoCompiler.compile(input)
    let service = "AND,((OR,((DOMAIN-SUFFIX,example.org),(IP-CIDR,192.0.2.0/24,no-resolve),(IP-CIDR,2001:db8::/32,no-resolve))),(NOT,((OR,((DOMAIN,login.example.org),(IP-CIDR,192.0.2.12/32,no-resolve),(IP-CIDR,2001:db8::1/128,no-resolve))))))"
    let root = try YAML.parse(String(decoding: result.yaml, as: UTF8.self))
    #expect(root["rules"]?.array(of: String.self).first == "AND,((PROCESS-NAME,Example),(" + service + "),(DST-PORT,443)),REJECT")
    #expect(result.rules.first == .personal(rule.id))
    let added = try ConnectionRuleChange(rules: [rule], target: rule, addition: .address(.exact("login.example.org")))
    #expect(!added.narrows && !added.duplicate)
    var custom = rule
    custom.processes = []
    custom.ports = ""
    custom.addresses = ["login.example.org", "203.0.113.10"]
    #expect(try custom.expression(target: "REJECT") == "OR,((DOMAIN,login.example.org),(IP-CIDR,203.0.113.10/32),(" + service + ")),REJECT")
    custom.removeService("alpha")
    #expect(custom.serviceIDs == ["beta"] && custom.excludedAddresses == row.excludedAddresses)
    custom.removeService("beta")
    #expect(!custom.hasServices && custom.excludedAddresses == nil && custom.addresses.count == 2)
    custom.addresses = []
    #expect(custom.issue != nil)

    try store.catalog(["alpha": ["api.example.org"], "beta": ["login.example.org"]])
    let second = try store.files.load()
    #expect(first.1 == second.1 && first.0.ruleSet.revision == second.0.ruleSet.revision)
    #expect(!first.0.ruleSet.hasSameCoverage(as: second.0.ruleSet))
    #expect(throws: (any Error).self) {
        try MihomoCompiler.compile(.init(configuration: input.configuration, documents: input.documents,
                                         library: second.0, settings: input.settings, target: input.target))
    }
}

@Test @MainActor func routingV3PortableBackupAndFirstMerge() throws {
    let source = RuleStore()
    defer { try? FileManager.default.removeItem(at: source.root) }
    try source.catalog(["alpha": ["backup.example.org"], "other": ["other.example.org"]])
    var list = PersonalRule.defaultBlocklist
    list.addresses = ["blocked.example.org"]
    var group = PersonalRule()
    group.name = "示例规则组"
    group.enabled = false
    group.exit = .unassigned
    group.members = [serviceRule(["alpha", "missing"])]
    var disabled = serviceRule(["alpha", "missing"])
    disabled.enabled = false
    _ = try source.files.save(PersonalLibrary().replacingRules([list, group, disabled]), expected: nil)
    let archive = try source.archive(settings: AppSettings())
    #expect(archive.format == 4 && archive.missingServices.count == 2)
    #expect(archive.referencedServices?.services.entries.count == 1)
    let zip = try BackupZIP.unpack(archive.backup(password: nil))
    let object = try #require(JSONSerialization.jsonObject(with: zip) as? [String: Any])
    let personal = try #require(object["personal"] as? [String: Any])
    #expect(personal["personalRules"] == nil)
    #expect(try JSONSerialization.data(withJSONObject: #require(personal["routingRules"]), options: .sortedKeys) ==
        JSONSerialization.data(withJSONObject: source.object(), options: .sortedKeys))
    for password in [nil, UUID().uuidString] {
        let target = RuleStore()
        defer { try? FileManager.default.removeItem(at: target.root) }
        try target.seed()
        let decoded = try SettingsArchive.readBackup(archive.backup(password: password), password: password)
        let store = SettingsStore(repository: SettingsFiles(directory: target.root))
        let before = try target.files.load()
        #expect(before.0.isInitialRuleSet && !decoded.keepsDifferentBlocklist(before.0))
        let conflict = target.root.appending(path: "settings.json")
        try Data("invalid".utf8).write(to: conflict)
        #expect(throws: (any Error).self) { try target.maintenance.restore(decoded, store: store) }
        let rollback = try target.files.load()
        #expect(rollback.1 == before.1 && rollback.0.isInitialRuleSet)
        #expect(rollback.0.services.revision == before.0.services.revision)
        try FileManager.default.removeItem(at: conflict)
        _ = try target.maintenance.restore(decoded, store: store)
        let restored = try target.files.load().0
        #expect(!restored.isInitialRuleSet && restored.rules == [list, group, disabled])
        #expect(restored.services.entries == archive.referencedServices?.services.entries)
        _ = try compilationInput(library: restored, mode: .direct)
        group.enabled = true
        let missing = try restored.replacingRules([list, group, disabled])
        #expect(throws: (any Error).self) { try compilationInput(library: missing, mode: .direct) }
        _ = try compilationInput(library: missing, mode: .direct, paused: true)
        group.enabled = false
        _ = try target.maintenance.restore(decoded, store: store)
        #expect(try target.files.load().0.rules == restored.rules)
    }
}

@Test @MainActor func routingV3ExistingMergeKeepsLocalChoices() throws {
    let source = RuleStore(), target = RuleStore()
    defer {
        try? FileManager.default.removeItem(at: source.root)
        try? FileManager.default.removeItem(at: target.root)
    }
    try source.catalog(["alpha": ["backup.example.org"], "beta": ["+.example.org"]])
    try target.seed()
    var list = PersonalRule.defaultBlocklist
    list.addresses = ["blocked.example.org"]
    _ = try source.files.save(PersonalLibrary().replacingRules([list, serviceRule(["alpha", "beta"])]), expected: nil)
    let initial = try target.files.load()
    var local = initial.0.editableRules
    local[0].enabled = false
    _ = try target.files.saveRules(initial.0.replacingRules(local), expected: initial.1)
    let archive = try source.archive()
    #expect(try archive.keepsDifferentBlocklist(target.files.load().0))
    let store = SettingsStore(repository: SettingsFiles(directory: target.root))
    _ = try target.maintenance.restore(archive, store: store)
    let merged = try target.files.load().0
    #expect(merged.rules.first == local[0] && merged.rules.count == 3)
    #expect(merged.rules.last?.serviceAddresses == ["local.example.org", "+.example.org"])
    _ = try target.maintenance.restore(archive, store: store, mode: .replace)
    let replaced = try target.files.load().0
    #expect(replaced.rules.first == list && replaced.rules.count == 2)
    #expect(replaced.rules.last?.serviceAddresses == ["backup.example.org", "+.example.org"])
}

@Test @MainActor func routingV3OldBackupIntoUpgradedEmptyLibrary() throws {
    let source = RuleStore(), target = RuleStore()
    defer {
        try? FileManager.default.removeItem(at: source.root)
        try? FileManager.default.removeItem(at: target.root)
    }
    var row = PersonalRule()
    row.name = "示例规则"
    row.exit = .direct
    row.addresses = ["*.example.org"]
    var list = PersonalRule.defaultBlocklist
    list.addresses = ["blocked.example.org"]
    var old = try source.archive()
    old.format = 3
    old.personal = try PersonalLibrary().replacingRules([list, row])
    let revision = try #require(old.personal?.ruleSet.revision)
    old.personal?.revision = revision
    let decoded = try SettingsArchive.readBackup(old.backup(password: nil))
    #expect(decoded.personal?.ruleSet.revision == old.personal?.revision)
    try PrivateFiles.write(JSONEncoder().encode(PersonalLibrary()), to: target.proxies)
    let upgraded = try target.files.load().0
    #expect(!upgraded.isInitialRuleSet && decoded.keepsDifferentBlocklist(upgraded))
    let store = SettingsStore(repository: SettingsFiles(directory: target.root))
    _ = try target.maintenance.restore(decoded, store: store)
    #expect(try target.files.load().0.rules == [row])
    let password = UUID().uuidString
    let encrypted = try SettingsArchive.readBackup(old.backup(password: password), password: password)
    _ = try target.maintenance.restore(encrypted, store: store, mode: .replace)
    #expect(try target.files.load().0.rules == [list, row])
    #expect(try target.object()["version"] as? Int == 3)
    old.format = 4
    #expect(throws: (any Error).self) { try old.backup(password: nil) }
}

@Test func routingV3FallsBackWithoutChangingRules() throws {
    let store = RuleStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    try store.seed()
    let first = try store.files.load()
    try FileManager.default.moveItem(at: store.files.serviceFile, to: store.files.previousServiceFile)
    try Data("invalid".utf8).write(to: store.files.serviceFile)
    let previous = try store.files.load()
    #expect(previous.1 == first.1 && previous.0.services.revision == first.0.services.revision)
    #expect(try store.archive().referencedServices?.services.revision == first.0.services.revision)
    try FileManager.default.removeItem(at: store.files.previousServiceFile)
    let partial = try store.archive()
    #expect(partial.referencedServices == nil && partial.missingServices.count == 1)
    #expect(try SettingsArchive.readBackup(partial.backup(password: nil)).missingServices == partial.missingServices)
    #expect(try store.files.load().1 == first.1)
}

@Test func routingV3PreviewUsesEffectiveAddresses() throws {
    let catalog = try RoutingServices(entries: [
        "alpha": [RoutingAddress("+.example.org"), RoutingAddress("192.0.2.0/24")],
        "beta": [RoutingAddress("login.example.org"), RoutingAddress("2001:db8::/32")]
    ])
    var rule = catalog.resolving(serviceRule(["alpha", "beta"]))
    rule.excludedAddresses = ["login.example.org", "192.0.2.12", "2001:db8::1"]
    func matches(_ host: String) -> Bool {
        RuleCoverage.matches(rule, process: .init(), hosts: [host], port: 443, transport: "TCP")
    }
    #expect(matches("example.org") && matches("www.example.org") && !matches("badexample.org"))
    #expect(!matches("login.example.org") && !matches("192.0.2.12") && !matches("2001:db8::1"))
    #expect(matches("192.0.2.13") && matches("2001:db8::2"))
    var next = PersonalRule()
    next.addresses = ["login.example.org"]
    next.exit = .direct
    #expect(RuleCoverage.warnings([rule, next])[next.id] == nil)
    rule.addresses = next.addresses
    #expect(matches("login.example.org"))
    #expect(RuleCoverage.warnings([rule, next])[next.id]?.complete == true)
    rule.exit = .unassigned
    #expect(matches("login.example.org"))
    #expect(RuleCoverage.warnings([rule, next])[next.id]?.complete == true)
    rule.enabled = false
    #expect(!matches("login.example.org"))
    let ip = try RoutingServices(entries: ["alpha": [RoutingAddress("192.0.2.12")]])
    #expect(try ip.resolving(serviceRule()).expression(target: "REJECT") == "IP-CIDR,192.0.2.12/32,REJECT,no-resolve")
}

@Test @MainActor func routingV3InitialStateSurvivesSettingsOnlyRestore() throws {
    let store = RuleStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    try StorageMigration.prepare(root: store.root) { _, _ in throw CredentialFailure.unavailable }
    let first = try store.files.load()
    #expect(first.0.isInitialRuleSet && first.1 != nil)
    let settings = SettingsStore(repository: SettingsFiles(directory: store.root))
    let backup = try store.maintenance.dataBackup(settings: AppSettings(), state: nil, login: nil, includeSources: false)
    _ = try store.maintenance.restore(backup, store: settings, mode: .replace)
    let restored = try store.files.load()
    #expect(restored.0.isInitialRuleSet && restored.1 == first.1)
    let digest = try store.files.saveRules(restored.0.replacingRules([]), expected: restored.1)
    try StorageMigration.prepare(root: store.root) { _, _ in throw CredentialFailure.unavailable }
    let cleared = try store.files.load()
    #expect(!cleared.0.isInitialRuleSet && cleared.1 == digest && cleared.0.rules.isEmpty)
}

@Test func customMemberExitRoundTrip() throws {
    let store = RuleStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    var member = PersonalRule()
    member.name = "示例规则"
    member.addresses = ["login.example.org"]
    member.hasCustomExit = true
    member.exit = .direct
    var group = PersonalRule()
    group.name = "示例规则组"
    group.exit = .direct
    group.members = [member]
    _ = try store.files.save(PersonalLibrary().replacingRules([group]), expected: nil)
    #expect(try store.object()["version"] as? Int == 4)
    #expect(try store.files.load().0.rules == [group])
    let archive = try SettingsArchive.readBackup(store.archive().backup(password: nil))
    #expect(archive.personal?.rules == [group])
    var legacy = try store.object()
    legacy["version"] = 3
    try JSONSerialization.data(withJSONObject: legacy).write(to: store.file)
    #expect(throws: (any Error).self) { try store.files.load() }
}
