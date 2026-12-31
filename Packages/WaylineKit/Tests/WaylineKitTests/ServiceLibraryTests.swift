import CryptoKit
import Foundation
import Testing
import WaylineApplication
@testable import WaylineDomain
@testable import WaylinePersistence
@testable import WaylineBridgeMihomo

private struct ServiceFixture {
    static var folder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../../Wayline/Resources/Routing").standardizedFileURL
    }
    static func bytes(_ name: String) throws -> Data {
        try Data(contentsOf: folder.appending(path: name))
    }
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let key = Curve25519.Signing.PrivateKey()
    var files: PersonalFiles { PersonalFiles(directory: root.appending(path: "Data")) }
    func seed(services: Data? = nil) throws {
        let presets = try JSONDecoder().decode([PersonalFiles.Preset].self, from: Self.bytes("presets.json"))
        try PrivateFiles.write(services ?? Self.bytes("services.json"), to: files.serviceFile)
        try files.withWriter { try files.initializeLocked(presets) }
    }
    func signed(_ generation: Int, removing: [String] = [], version: Int = 1, truncated: Bool = false,
                badKey: Bool = false, cachedOnly: Bool = false) throws -> ServiceUpdates {
        var json = try #require(JSONSerialization.jsonObject(with: Self.bytes("services.json")) as? [String: Any])
        let revision = UUID(uuidString: "00000000-0000-4000-8000-00000000000\(generation)")!
        let date = (json["published"] as! Int) + generation
        json["revision"] = revision.uuidString
        json["published"] = date
        var entries = json["entries"] as! [String: Any]
        for id in removing { entries[id] = nil }
        entries["openai"] = [["type": "domainSuffix", "value": "example.org"]]
        json["entries"] = entries
        json["catalog"] = (json["catalog"] as! [[String: Any]]).filter { !removing.contains($0["id"] as! String) }
        let body = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
        let index = ServiceUpdates.Manifest(version: version, revision: revision, published: date,
            file: revision.uuidString.lowercased() + ".json", length: body.count,
            sha256: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined())
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(index)
        let envelope = try encoder.encode(ServiceUpdates.Envelope(payload: data, signature: key.signature(for: data)))
        let signer = badKey ? Curve25519.Signing.PrivateKey() : key
        return ServiceUpdates(files: files, keys: [signer.publicKey.rawRepresentation]) { name, _ in
            if name == "manifest.json" { return envelope }
            guard !cachedOnly, name == index.file else { throw ServiceUpdates.Failure.transfer }
            return truncated ? body.dropLast() : body
        }
    }
}

// Release CI exercises the selected revision with the actual client decoder. New
// services and retirements need not match the checked-in catalog counts below.
@Test(.enabled(if: ProcessInfo.processInfo.environment["WAYLINE_SERVICE_DIR"] != nil))
func serviceLibraryReleaseBundle() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["WAYLINE_SERVICE_DIR"])
    let folder = URL(fileURLWithPath: path)
    let fixture = ServiceFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let keys = String(decoding: try ServiceFixture.bytes("Routing-Keys.txt"), as: UTF8.self)
        .split(whereSeparator: \.isNewline).compactMap { Data(base64Encoded: String($0)) }
    let updates = ServiceUpdates(files: fixture.files, keys: keys) { name, _ in
        try Data(contentsOf: folder.appending(path: name))
    }
    let envelope = try JSONDecoder().decode(ServiceUpdates.Envelope.self,
        from: Data(contentsOf: folder.appending(path: "manifest.json")))
    let manifest = try JSONDecoder().decode(ServiceUpdates.Manifest.self, from: envelope.payload)
    let body = try Data(contentsOf: folder.appending(path: manifest.revision.uuidString.lowercased() + ".json"))
    try fixture.seed(services: body)
    let (initial, _) = try fixture.files.load()
    #expect(initial.services.official == manifest.revision)
    #expect(initial.rules.map(\.memberCount) == [3, 3, 3, 4])
    #expect(try await !updates.check())
}

@Test func serviceLibraryOfflinePresetsAndCompilation() throws {
    let fixture = ServiceFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.seed()
    let (initial, digest) = try fixture.files.load()
    let catalog = initial.services
    #expect(initial.isInitialRuleSet && initial.rules.map(\.memberCount) == [3, 3, 3, 4])
    #expect(initial.rules.flatMap(\.members).flatMap { $0.serviceIDs ?? [] } ==
        ["openai", "claude", "google-ai", "youtube", "netflix", "disney-plus",
         "telegram", "x", "instagram", "github", "gitlab", "docker", "npm"])
    #expect(initial.rules.allSatisfy { !$0.enabled && $0.exit == .unassigned })
    #expect(try compilationInput(library: initial, mode: .direct).configuration.personal.isEmpty)
    #expect(catalog.catalog.count == 32 && catalog.entries.count == 32)
    #expect(RoutingService.Category.allCases.map { category in catalog.catalog.filter { $0.category == category }.count }
            == [7, 6, 8, 4, 4, 3])
    for item in catalog.catalog {
        #expect(try !ServiceFixture.bytes("../Brands/Brand-" + item.icon + ".svg").isEmpty)
        var rule = PersonalRule()
        rule.serviceIDs = [item.id]
        #expect(try !catalog.resolving(rule).expression(target: "REJECT").isEmpty)
    }
    for (alias, id) in [("Gemini", "google-ai"), ("Claude Code", "claude"), ("OpenAI", "openai"), ("Twitter", "x")] {
        #expect(catalog.catalog.filter { $0.matches(alias) }.map(\.id) == [id])
    }
    for (host, ids) in [("api.openai.com", ["openai"]), ("badopenai.com", []),
                        ("grok.x.com", ["grok", "x"]), ("x.com", ["x"]), ("grok.com", ["grok"]),
                        ("registry.npmjs.org", ["npm"]), ("copilot-proxy.githubusercontent.com", ["github-copilot"]),
                        ("api.github.com", ["github"]), ("149.154.160.1", ["telegram"]), ("2001:b28:f23d::1", ["telegram"])] {
        #expect(catalog.catalog.filter { catalog.entries[$0.id]!.contains { $0.matches(host) } }.map(\.id) == ids)
    }
    var groups = initial.rules
    groups[0].enabled = true
    groups[0].exit = .reject
    groups[0].members[1].enabled = false
    groups[0].members[1].name = "示例规则"
    groups[0].members[2].ports = "443"
    try groups[0].appendServices(["claude", "google-ai", "grok", "grok"], from: catalog)
    #expect(groups[0].memberCount == 5 && !groups[0].members[1].enabled)
    let configured = try initial.replacingRules(groups)
    let compiled = try MihomoCompiler.compile(compilationInput(library: configured, mode: .direct))
    #expect(compiled.rules.prefix(4).elementsEqual(groups[0].members.filter(\.enabled).map { .personal($0.id) }))
    let deleted = try initial.replacingRules([])
    _ = try fixture.files.saveRules(deleted, expected: digest)
    let loaded = try fixture.files.load().0
    #expect(loaded.rules.isEmpty && !loaded.isInitialRuleSet)
}

@Test func serviceLibraryCopyAppendAndCoverage() throws {
    let address = try ["example.org", "+.example.org", "*.example.org", "192.0.2.0/24", "2001:db8::/32"].map(RoutingAddress.init)
    #expect(RoutingAddress.clipboard(address) == "example.org\n*.example.org\n192.0.2.0/24\n2001:db8::/32")
    #expect(!address[2].matches("example.org") && address[2].matches("a.b.example.org"))
    #expect(!address[3].matches("192.0.3.0") && address[4].matches("2001:db8:ffff::1"))
    var rule = PersonalRule()
    rule.name = "示例规则"
    rule.serviceIDs = ["a"]
    rule.exit = .reject
    rule.excludedAddresses = ["login.example.org", "192.0.2.12", "2001:db8::1"]
    rule = try RoutingServices(entries: ["a": address]).resolving(rule)
    func add(_ choice: RuleAddressRange) throws -> ConnectionRuleChange {
        try ConnectionRuleChange(rules: [rule], target: rule, addition: .address(choice))
    }
    #expect(try add(.exact("api.example.org")).duplicate)
    #expect(try add(.exact("login.example.org")).restoresExcluded)
    #expect(try add(.entireDomain("example.org")).restoresExcluded)
    #expect(try add(.exact("192.0.2.0/24")).restoresExcluded)
    #expect(try add(.exact("2001:db8::/48")).restoresExcluded)
    let observed = try ConnectionRuleChange(rules: [rule], target: rule, addition: .address(.exact("api.example.org")),
                                            knownAddresses: ["api.example.org", "192.0.2.12"])
    #expect(observed.restoresExcluded && !observed.duplicate && observed.rule.addresses == ["api.example.org"])
    #expect(RuleCoverage.subnet("192.0.2.12/25", containing: "192.0.2.12") == "192.0.2.0/25")
    #expect(RuleCoverage.subnet("192.0.2.128/25", containing: "192.0.2.12") == nil)
    #expect(RuleCoverage.subnet("2001:db8::1/64", containing: "2001:db8::1") == "2001:db8::/64")
    #expect(RuleCoverage.subnet("2001:db8::1/129", containing: "2001:db8::1") == nil)
    let changed = try add(.exact("example.net"))
    #expect(!changed.narrows && !changed.duplicate && changed.rule.addresses == ["example.net"])
    #expect(changed.rule.excludedAddresses == rule.excludedAddresses)
    let duplicate = changed.rule.copy()
    #expect(duplicate.id != rule.id && duplicate.serviceIDs == ["a"] && duplicate.excludedAddresses == rule.excludedAddresses)
    #expect(RuleCoverage.warnings([changed.rule, duplicate])[duplicate.id]?.complete == true)
    rule.addresses = ["login.example.org", "192.0.2.12"]
    #expect(try add(.entireDomain("example.org")).duplicate)
    #expect(try add(.exact("192.0.2.0/24")).duplicate)
    var later = PersonalRule()
    later.exit = .direct
    later.addresses = ["api.example.org"]
    #expect(RuleCoverage.warnings([rule, later])[later.id]?.complete != true)
}

@Test func serviceLibrarySignedActivationAndRetirement() async throws {
    let fixture = ServiceFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.seed()
    let (initial, digest) = try fixture.files.load()
    for invalid in [try fixture.signed(1, version: 2), try fixture.signed(1, badKey: true),
                    try fixture.signed(1, truncated: true), try fixture.signed(1, cachedOnly: true)] {
        await #expect(throws: (any Error).self) { try await invalid.check() }
        #expect(try invalid.pending() == nil)
    }
    for generation in 1...3 {
        let updates = try fixture.signed(generation, removing: ["claude"])
        let before = try fixture.files.load().0
        #expect(try await updates.check())
        let pending = try #require(try fixture.files.withWriter { try updates.pending() })
        #expect(try fixture.files.load().0.services.official == before.services.official)
        #expect(throws: (any Error).self) { try updates.activate(pending, expected: Data()) }
        #expect(try fixture.files.load().0.services.revision == before.services.revision)
        try updates.activate(pending, expected: digest)
        let (current, unchanged) = try fixture.files.load()
        #expect(unchanged == digest && current.ruleSet.revision == initial.ruleSet.revision)
        #expect(current.services.retired == ["claude"] && current.services.name("claude") == "Claude")
        #expect(current.services.entries["claude"] == initial.services.entries["claude"])
        #expect(current.rules[0].members.first?.serviceAddresses == ["+.example.org"])
        #expect(try updates.pending() == nil)
    }
    let saved = try fixture.files.load().0.services
    let restored = try saved.restoring(initial.services, ids: ["openai", "claude"], preferBackup: true)
    try PrivateFiles.write(JSONEncoder().encode(restored), to: fixture.files.serviceFile)
    let updates = try fixture.signed(3, removing: ["claude"], cachedOnly: true)
    #expect(try await updates.check())
    #expect(try fixture.files.load().0.services.restored.count == 2)
    let pending = try #require(try updates.pending())
    try updates.activate(pending, expected: digest)
    let final = try fixture.files.load().0.services
    #expect(final.entries == saved.entries && final.official == saved.official && final.revision != restored.revision)
    #expect(final.restored.keys.sorted() == ["claude"])
    await #expect(throws: (any Error).self) { try await fixture.signed(1).check() }
}

@Test func serviceLibraryBackupChecksEachAddressSetAndRecoversInterruptedSwitch() throws {
    let fixture = ServiceFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.seed()
    let files = fixture.files
    let archive = try MaintenanceFiles(root: fixture.root).dataBackup(settings: nil, state: nil, login: nil, includeSources: true)
    let clear = try JSONEncoder().encode(archive)
    var object = try #require(JSONSerialization.jsonObject(with: clear) as? [String: Any])
    var services = object["referencedServices"] as! [String: Any]
    var entries = services["entries"] as! [String: Any]
    entries["claude"] = [["type":"domain","value":"example.org"]]
    entries["google-ai"] = [["type":"cidr","value":"invalid"]]
    var checks = services["checks"] as! [String: Any]
    checks["openai"] = 1
    services["checks"] = checks
    services["entries"] = entries
    object["referencedServices"] = services
    let data = try BackupZIP.pack(JSONSerialization.data(withJSONObject: object))
    let decoded = try SettingsArchive.readBackup(data)
    #expect(decoded.missingServices.count == 3)
    #expect(decoded.referencedServices?.services.entries.count == 10)
    let old = try files.snapshotLocked()
    var interrupted = PersonalFiles.Undo(before: old, after: old)
    interrupted.services = try files.serviceStateLocked()
    try PrivateFiles.write(JSONEncoder().encode(interrupted), to: fixture.root.appending(path: "Data").appending(path: ".personal-transaction.json"))
    try PrivateFiles.write(Data("invalid".utf8), to: files.serviceFile)
    #expect(try files.load().0.services.catalog.count == 32)
    #expect(try files.snapshotLocked().digest == old.digest)
}

@Test func serviceLibraryReloadAndFallbackPreserveRuleIdentity() async throws {
    let fixture = ServiceFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.seed()
    let files = fixture.files
    let (initial, digest) = try files.load()
    let bundled = initial.services
    let legacy = try RoutingServices(entries: ["claude": [RoutingAddress("login.example.org")]])
    let upgraded = legacy.upgrading(with: bundled)
    #expect(upgraded.revision != legacy.revision)
    #expect(upgraded.revision == legacy.upgrading(with: bundled).revision)
    #expect(upgraded.entries.count == 32 && upgraded.entries["claude"] == legacy.entries["claude"])
    let updates = try fixture.signed(1)
    #expect(try await updates.check())
    try updates.activate(try #require(try updates.pending()), expected: digest)
    try PrivateFiles.write(Data("broken".utf8), to: files.pendingServiceFile)
    #expect(throws: ServiceUpdates.Failure.format) { try updates.pending() }
    #expect(try await !updates.check())
    #expect(try updates.pending() == nil)
    try PrivateFiles.write(Data("broken".utf8), to: files.serviceFile)
    let (fallback, unchanged) = try files.load()
    #expect(fallback.services.entries == bundled.entries)
    #expect(unchanged == digest && fallback.ruleSet.revision == initial.ruleSet.revision)
    #expect(try await fixture.signed(1, cachedOnly: true).check())
    let replacement = try #require(try updates.pending())
    _ = try files.saveRules(initial.replacingRules([]), expected: digest)
    #expect(throws: (any Error).self) { try updates.activate(replacement, expected: digest) }
    #expect(try files.load().0.rules.isEmpty)
    #expect(try files.load().0.services.entries == bundled.entries)
}

@Test func serviceLibraryProbeCoverage() throws {
    let services = try JSONDecoder().decode(RoutingServices.self, from: ServiceFixture.bytes("services.json"))
    let targets = ServiceTarget.presets
    #expect(Set(targets.map(\.address)).count == targets.count)
    #expect(ServiceTarget.defaults.map(\.name) == ["Google", "GitHub", "ChatGPT", "Claude"])
    let mapped = targets.compactMap { ServiceSelection.service(for: $0, in: services) }
    #expect(mapped.sorted() == services.catalog.map(\.id).sorted())
    for item in services.catalog {
        var rule = PersonalRule()
        rule.serviceIDs = [item.id]
        let target = try #require(ServiceSelection.target(for: rule, in: services, saved: []))
        #expect(target.valid && target.address.hasPrefix("https://"))
        #expect(ServiceSelection.service(for: target, in: services) == item.id)
        let host = try #require(ServiceSelection.host(target))
        #expect(services.entries.filter { $0.value.contains { $0.matches(host) } }.map(\.key) == [item.id])
    }
    for (address, id) in [("https://www.npmjs.com/", "npm"), ("https://claude.ai/", "claude"), ("https://gitlab.com/", "gitlab")] {
        let saved = ServiceTarget("Example", address)
        #expect(ServiceSelection.service(for: saved, in: services) == id)
        #expect(!targets.contains { $0.address == address })
    }
}
