import CryptoKit
import Foundation
import Testing
import WaylineApplication
import WaylineDomain
@testable import WaylineBridgeMihomo
import WaylineRuntimeAPI
@testable import WaylinePersistence
import Yams

func compilationInput(_ doc: SourceDocument? = nil, others: [SourceDocument] = [],
                      library: PersonalLibrary = .init(), mode: RoutingMode = .rule,
                      pin: String? = nil, paused: Bool = false, selections: [String:String] = [:],
                      settings: AppSettings = .init(), target: CompilationTarget = .localOnly) throws -> RuntimeConfiguration {
    let sources = others.map { ConfigurationCatalog($0, label: "B") }
    let plan = try combine(doc, others: sources, library: library, mode: mode, pin: pin, paused: paused, selections: selections)
    let documents = Dictionary(uniqueKeysWithValues: (others + [doc].compactMap { $0 }).map { ($0.id, $0) })
    return .init(configuration: plan, documents: documents, library: library, settings: settings, target: target)
}

private func syntheticInput() throws -> RuntimeConfiguration {
    let a = try compilationDocument("""
    mixed-port: 54321
    external-controller: "0.0.0.0:9999"
    secret: marker-not-for-runtime
    dns: {enable: true}
    proxies: [{name: Same, type: socks5, server: a.invalid, port: 1080}]
    proxy-providers:
      Pool: {type: inline, payload: [{name: Same, type: http, server: pool.invalid, port: 8080}]}
    proxy-groups: [{name: Select, type: select, proxies: [Same], use: [Pool]}]
    rule-providers:
      Work: {type: inline, behavior: domain, payload: [example.invalid]}
    rules:
      - 'SUB-RULE,(DOMAIN-SUFFIX,example.invalid),Private'
      - 'MATCH,Select'
      - 'MATCH,DIRECT'
    sub-rules:
      Private: ['RULE-SET,Work,Same']
    """)
    let b = try compilationDocument("""
    proxies:
      - {name: Same, type: socks5, server: b.invalid, port: 1080}
      - {name: Other, type: http, server: unused.invalid, port: 8080}
    """)
    var library = PersonalLibrary()
    let middle = PersonalLibrary.Link(source: b.id, original: "Same", name: "Middle")
    let end = PersonalLibrary.Entry(yaml: "{name: Same, type: socks5, server: end.invalid, port: 1080}")
    let chain = PersonalLibrary.Chain(name: "Chain", relay: middle.id, exit: end.id)
    library.servers = [end]
    library.links = [middle]
    library.chains = [chain]
    var personal = PersonalRule()
    personal.name = "Testing"
    personal.bundlePaths = ["/Applications/Test.app"]
    personal.processPatterns = ["/opt/test/*/tool"]
    personal.ports = "443"
    personal.exit = .personal(chain.id)
    library = try library.replacingRules([personal])
    return try compilationInput(a, others: [b], library: library, target: .capture(.tun))
}

@Test func connectionFlagsUseTheReportedOutletBeforeSelectors() throws {
    let original = try syntheticInput()
    let chain = try #require(original.library.chains.first)
    let id = PersonalLibrary.key(chain.id)
    let input = RuntimeConfiguration(configuration: original.configuration, documents: original.documents,
        library: original.library, settings: original.settings, target: original.target,
        outletRegions: [id: .country("US")])
    let group = try #require(original.configuration.members.keys.first)
    let labels = [id: "示例链路 A", group: "日本组"]
    let candidate = try MihomoBridge.Candidate(input, profile: "fixture", labels: labels)
    let path = try [id, group].map { try candidate.output.names.resolve($0) }
    let exit = candidate.connectionExit(path, known: true)
    #expect(exit.name == "示例链路 A" && exit.region == .country("US"))
    #expect(exit.hops == ["示例链路 A", "日本组"])
    #expect(exit.groupID == String(group.dropFirst("group:".count)) && exit.group == labels[group])
    let entry = try candidate.output.names.route(group, requireProxy: true)
    let required = path + [entry]
    #expect(entry != path[1] && RuntimeNames.outlet(in: required) == path[1])
    #expect(candidate.connectionExit(required, known: true) == exit)
    #expect(candidate.connectionExit([path[0]], known: true).group == nil)
    #expect(candidate.connectionExit(path + ["missing"], known: true).group == nil)
    #expect(candidate.connectionExit(path, known: false) == .unknown)
    #expect(candidate.connectionExit(["DIRECT"] + path, known: true) == .direct)
    #expect(candidate.connectionExit(["REJECT"] + path, known: true) == .reject)
    let unchanged = try MihomoCompiler.compile(original)
    #expect(candidate.output.yaml == unchanged.yaml)
}

@Test func deterministicCandidateAndSnapshotBoundaries() throws {
    let input = try syntheticInput()
    let first = try MihomoCompiler.compile(input)
    let reordered = Dictionary(uniqueKeysWithValues: input.documents.reversed().map { ($0.key, $0.value) })
    let second = try MihomoCompiler.compile(.init(configuration: input.configuration, documents: reordered,
        library: input.library, settings: input.settings, target: input.target))
    #expect(first.yaml == second.yaml)
    #expect(first.revision.contentDigest == second.revision.contentDigest)
    #expect(first.names.forward == second.names.forward)
    #expect(first.revision.sources.count == 2)
    let bound = try #require(input.configuration.rules)
    #expect(first.rules.last == .configuration(bound.source, 1))
    #expect(first.sourcePositions.map(\.offset) == [0, 1])
    #expect(first.subrules.count == 1)
    #expect(first.warnings.contains { $0.code == "truncated_rules" })
    let yaml = String(decoding: first.yaml, as: UTF8.self)
    for marker in ["unused.invalid", "external-controller", "marker-not-for-runtime"] {
        #expect(!yaml.contains(marker))
    }
    let node = try YAML.parse(yaml)
    // A random runtime identity can contain the digits of the source port.
    // Assert the actual listener value, not substrings of opaque identifiers.
    let mixed = input.settings.proxy.mixedPort
    #expect(node["mixed-port"]?.int == (mixed.enabled ? mixed.port : 0))
    #expect(node["tun"]?["enable"]?.bool == true)
    #expect(node["dns"] == nil)
    #expect(node["mode"]?.string == "rule")
    let proxies = try #require(node["proxies"]?.sequence)
    #expect(Set(proxies.compactMap { $0["name"]?.string }).count == 4)
    for doc in input.documents.values {
        var docs = input.documents
        docs[doc.id]?.overrideDigest = Data([1, 2])
        #expect(throws: CompilationDiagnostic.self) {
            try MihomoCompiler.compile(.init(configuration: input.configuration, documents: docs,
                library: input.library, settings: input.settings, target: input.target))
        }
    }
    #expect(throws: CompilationDiagnostic.self) {
        try MihomoCompiler.compile(.init(configuration: input.configuration, documents: input.documents,
            library: .init(), settings: input.settings, target: input.target))
    }
}

@Test func rejectUnsafeYAMLFragments() {
    for raw in ["a: 1\na: 2", "a: 1\n---\na: 2", "value: &nested [one, two]\ncopy: *nested", "<<: {name: test}"] {
        #expect(throws: CompilationDiagnostic.self) { try YAML.parse(raw) }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"] != nil))
func checkCompiledFixturesInIsolatedCore() async throws {
    let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"]))
    let executable = dir.appendingPathComponent("WaylineCore")
    let digest = Data(SHA256.hash(data: try Data(contentsOf: executable, options: .mappedIfSafe)))
    let checker = CoreChecker(executable: executable, expectedSHA256: digest)
    var fields = NodeSettings("ssh").defaults
    fields.merge(["name": "SSH", "server": "ssh.example.org", "username": "example", "host-key": sshHost,
                  "private-key": P256.Signing.PrivateKey().pemRepresentation]) { _, new in new }
    let ssh = try PersonalEditor.draft(.nodes, yaml: "", fields: fields)
    let library = try PersonalEditor.applying(.resource(.fragment(.nodes, nil, ssh.yaml)), to: .init())
    let input = try compilationInput(library: library, mode: .global, pin: PersonalLibrary.key(library.servers[0].id))
    let subscription = try compilationDocument("""
    dns: {enable: true, nameserver-policy: {'+.example.org': 'tcp://resolver.example.org:5353'}}
    proxies: [{name: Entry, type: ss, server: entry.example.org, port: 443, cipher: aes-128-gcm, password: fixture}]
    rules: ['MATCH,Entry']
    """)
    let scoped = try MihomoCompiler.compile(compilationInput(subscription))
    #expect(try await checker.check(scoped).valid)
    let sshCandidate = try MihomoCompiler.compile(input)
    #expect(try await checker.check(sshCandidate).valid)
    let country = try Data(contentsOf: dir.appending(path: "synthetic.metadb"))
    try await checker.validateCountry(country)
    let regions = try await checker.countries(["1.1.1.1", "203.0.113.3", "2001:db8::1", "10.1.2.3"], data: country)
    #expect(regions == ["CN", "US", "CN", ""])
    let countryInput = try compilationInput(compilationDocument("rules: ['GEOIP,CN,REJECT,no-resolve','MATCH,DIRECT']"))
    let compiled = try MihomoCompiler.compile(countryInput) { country }
    #expect(try await checker.check(compiled).valid)
    await #expect(throws: CompilationDiagnostic.self) { try await checker.validateCountry(country.prefix(50)) }
    let fixture = try syntheticInput()
    let candidates = try [
        MihomoCompiler.compile(fixture),
        MihomoCompiler.compile(compilationInput(mode: .direct, target: .capture(.system))),
        MihomoCompiler.compile(compilationInput(library: fixture.library, mode: .global,
            pin: PersonalLibrary.key(fixture.library.servers[0].id), paused: true))
    ]
    for (i, candidate) in candidates.enumerated() {
        let report = try await checker.check(candidate)
        try #require(report.valid, "Reported \(report.diagnostics.map(\.code))")
        // Only synthetic fixtures are exported, inside the integration script's private workspace.
        try candidate.yaml.write(to: dir.appendingPathComponent("fixture-\(i).yaml"), options: .withoutOverwriting)
    }
    // The Swift parser preserves the source regex. Only the real parser can
    // reject this invalid expression, and its original text must stay private.
    let bad = try compilationDocument("rules: ['DOMAIN-REGEX,[private-marker,DIRECT','MATCH,REJECT']")
    let invalid = try MihomoCompiler.compile(compilationInput(bad))
    let rejection = try await checker.check(invalid)
    #expect(!rejection.valid)
    let issue = try #require(rejection.diagnostics.first)
    #expect(issue.code == "invalid_rule")
    #expect(issue.section == "rules")
    #expect(issue.index == 0)
    #expect(invalid.rules.first == .configuration(bad.id, 0))
    // The protected executable must still run the offline parser, even when
    // the application bundle is unavailable. A different binary cannot substitute.
    let installed = CoreChecker(executable: dir.appending(path: "missing"), expectedSHA256: digest,
                                protectedCore: { executable })
    #expect(try await installed.check(candidates[0]).valid)
    #expect(try await installed.check(invalid).diagnostics.first?.code == "invalid_rule")
    let different = CoreChecker(executable: executable, expectedSHA256: digest,
                                protectedCore: { URL(fileURLWithPath: "/usr/bin/false") })
    #expect(try await different.check(candidates[0]).valid)
    let unavailable = CoreChecker(executable: executable, expectedSHA256: digest,
                                  protectedCore: { throw CocoaError(.fileReadNoPermission) })
    #expect(try await unavailable.check(candidates[0]).valid)
    let untrusted = CoreChecker(executable: executable, expectedSHA256: Data())
    await #expect(throws: CompilationDiagnostic.self) { try await untrusted.check(candidates[0]) }
    await #expect(throws: CompilationDiagnostic.self) { try await checker.check(candidates[0], timeout: .zero) }
}

@Test func filteredSourceStillInvalidatesTheCandidate() throws {
    let source = try compilationDocument("proxies: [{name: A, type: http, server: a.invalid, port: 80}]")
    var links = ConfigurationLinks()
    links.defaults.nodes.insert(source.id)
    var settings = MemberSettings(type: "select")
    settings.followDefaults = true
    links.groups["OnlyB"] = settings
    let profile = try compilationDocument("""
    proxy-groups: [{name: OnlyB, type: select, proxies: [REJECT], filter: '^B'}]
    rules: ['MATCH,OnlyB']
    """, links: links)
    let input = try compilationInput(profile, others: [source])
    let result = try MihomoCompiler.compile(input)
    #expect(result.revision.sources[source.id]?.version == source.version)
    #expect(!String(decoding: result.yaml, as: UTF8.self).contains("a.invalid"))
    var docs = input.documents
    docs[source.id]?.revision += 1
    #expect(throws: CompilationDiagnostic.self) {
        try MihomoCompiler.compile(.init(configuration: input.configuration, documents: docs,
            library: input.library, settings: input.settings, target: input.target))
    }
}

@Test func compiledRulePositionsIncludeOverrides() throws {
    let raw = try compilationDocument("rules: ['DOMAIN,main.example,REJECT','MATCH,DIRECT']")
    var edits = SourceOverrides()
    try edits.apply(.rule(nil, "DOMAIN,first.example,REJECT", append: false), to: raw)
    try edits.apply(.rule(nil, "DOMAIN,last.example,DIRECT", append: true), to: raw)
    let doc = try edits.merge(raw)
    let compiled = try MihomoCompiler.compile(compilationInput(doc))
    #expect(compiled.sourcePositions.map(\.origin) == [.prepend, .original, .append, .fallback])
    #expect(compiled.sourcePositions.map(\.offset) == [0, 0, 0, 1])
    #expect(compiled.rules == (0..<4).map { .configuration(doc.id, $0) })
}

@Test func unresolvedScopeIsNeverCompiledAsPartialMembership() throws {
    let profile = try SourceYAML.document("""
    proxies: [{name: A, type: http, server: a.invalid, port: 80}]
    proxy-groups: [{name: Filter, type: select, proxies: [REJECT], include-all-proxies: true, filter: '[invalid'}]
    rules: ['MATCH,Filter']
    """, id: UUID(), version: UUID())
    #expect(try SourceOverrides().merge(profile).mergeBlocked)
}

@Test func explicitLocalAndOverrideExitsCannotFallThrough() throws {
    let source = try compilationDocument("""
    proxies: [{name: Work, type: http, server: work.invalid, port: 8080}]
    rules: ['DOMAIN,company.invalid,Work', 'MATCH,DIRECT']
    """)
    var local = source
    local.local = true
    let result = try MihomoCompiler.compile(compilationInput(local))
    #expect(result.rules == [.configuration(local.id, 0), .configurationProtection(local.id, 0),
                             .configuration(local.id, 1)])
    var edits = SourceOverrides()
    try edits.apply(.rule(nil, "DST-PORT,443,Work", append: false), to: source)
    let overlay = try MihomoCompiler.compile(compilationInput(edits.merge(source)))
    let lines = try #require(YAML.parse(String(decoding: overlay.yaml, as: UTF8.self))["rules"]?.array(of: String.self))
    #expect(lines[1] == "DST-PORT,443,REJECT")
    #expect(overlay.rules.filter { $0 == .configurationProtection(source.id, 0) }.count == 1)
    #expect(!overlay.rules.contains(.configurationProtection(source.id, 1)))
}

@Test func onlyAnExactSelectorChangeCanReuseTheRunningGraph() throws {
    let doc = try compilationDocument("""
    proxy-groups: [{name: Sample, type: select, proxies: [DIRECT, REJECT]}]
    rules: ['MATCH,Sample']
    """)
    let group = ConfigurationCatalog.identity(doc, doc[.groups][0], .groups)
    let first = try MihomoCompiler.compile(compilationInput(doc))
    let pins = [group: ProxyMember.reject.id]
    let selected = try MihomoCompiler.compile(compilationInput(doc, selections: pins), previous: first)
    let change = try #require(selected.selection)
    #expect(change.base == first.revision.contentDigest)
    #expect(change.member == "REJECT")
    #expect(selected.pins[change.group] == change.member)
    var settings = AppSettings()
    settings.proxy.mixedPort.port = 17896
    let changed = try compilationInput(doc, selections: pins, settings: settings)
    #expect(try MihomoCompiler.compile(changed, previous: first).selection == nil)
}

@Test func selectorChangeCannotHideNewCredentialsUnderTheSameReference() throws {
    let doc = try compilationDocument("""
    proxy-groups: [{name: Sample, type: select, proxies: [DIRECT, REJECT]}]
    rules: ['MATCH,Sample']
    """)
    let group = ConfigurationCatalog.identity(doc, doc[.groups][0], .groups)
    let library = PersonalLibrary()
    let reference = UUID()
    var settings = AppSettings()
    settings.proxy.allowLan = true
    settings.proxy.credentialID = reference
    func input(_ member: ProxyMember, _ password: String) throws -> RuntimeConfiguration {
        let plan = try combine(doc, library: library, selections: [group: member.id])
        return .init(configuration: plan, documents: [doc.id: doc], library: library, settings: settings,
                     target: .localOnly, login: (reference, try ProxyLogin(username: "test", password: password)))
    }
    let first = try MihomoCompiler.compile(input(.direct, "first"))
    let pin = try MihomoCompiler.compile(input(.reject, "first"), previous: first)
    let both = try MihomoCompiler.compile(input(.reject, "second"), previous: first)
    #expect(pin.selection?.member == "REJECT")
    #expect(both.pins == pin.pins)
    #expect(both.revision.sources == pin.revision.sources)
    #expect(both.revision.contentDigest != pin.revision.contentDigest)
    #expect(both.selection == nil)
}

@Test func explicitSelectorDefaultMustBeUniqueAfterExpansion() throws {
    let doc = try compilationDocument("""
    proxies: [{name: Same, type: http, server: a.invalid, port: 8080}]
    proxy-providers:
      Pool: {type: inline, payload: [{name: Same, type: socks5, server: b.invalid, port: 1080}]}
    proxy-groups:
      - {name: Work, type: select, proxies: [Same], use: [Pool], default-selected: Same}
    rules: ['MATCH,Work']
    """)
    let input = try compilationInput(doc)
    #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(input) }
    let group = ConfigurationCatalog.identity(doc, doc[.groups][0], .groups)
    let node = ConfigurationCatalog.identity(doc, doc[.nodes][0], .nodes)
    let pinned = try compilationInput(doc, selections: [group: node])
    #expect(try MihomoCompiler.compile(pinned).names.resolve(node).hasPrefix("wl_n_"))
}

@Test func credentialsFollowTheSavedReferenceAndStayPrivate() throws {
    var settings = AppSettings()
    let reference = UUID()
    settings.proxy.allowLan = true
    settings.proxy.credentialID = reference
    let input = try compilationInput(mode: .direct, settings: settings)
    let ephemeral = UUID().uuidString
    let login = try ProxyLogin(username: "test", password: ephemeral)
    func candidate(_ id: UUID, target: CompilationTarget = .localOnly) -> RuntimeConfiguration {
        .init(configuration: input.configuration, documents: [:], library: input.library,
              settings: settings, target: target, login: (id, login))
    }
    settings.proxy.allowLan = false
    let local = candidate(reference)
    #expect(local.login == nil && local.settings.proxy.credentialID == nil)
    #expect(try MihomoSettings.compile(local)["authentication"] == nil)
    settings.proxy.allowLan = true
    #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(candidate(UUID())) }
    for mode in [CaptureMode.system, .tun] {
        let fields = try MihomoSettings.compile(candidate(reference, target: .capture(mode)))
        #expect(fields["authentication"]?.sequence?.count == 1)
        #expect(fields["tun"]?["enable"]?.bool == (mode == .tun))
    }
    let current = candidate(reference)
    let result = try MihomoCompiler.compile(current)
    let yaml = try YAML.parse(String(decoding: result.yaml, as: UTF8.self))
    let matches = yaml["authentication"]?[0]?.string == "test:" + ephemeral
    #expect(matches)
    let isPrivate = !String(reflecting: current).contains(ephemeral) && !String(reflecting: result).contains(ephemeral)
    #expect(isPrivate)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"] != nil))
func nodeErrorsComeFromIsolatedCore() async throws {
    let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"]))
    let executable = dir.appendingPathComponent("WaylineCore")
    let digest = Data(SHA256.hash(data: try Data(contentsOf: executable)))
    let checker = CoreChecker(executable: executable, expectedSHA256: digest)
    for (options, code) in [
        ("http, headers: {X-Test: {path: example.invalid}}", "invalid_proxy"),
        ("http, tls: true, private-key: unwanted.pem", "offline_unsupported"),
        ("ssh, host-key: ['\(sshHost)'], private-key: unwanted.pem", "offline_unsupported")
    ] {
        let doc = try compilationDocument("""
        proxies: [{name: Work, server: work.invalid, port: 8080, type: \(options)}]
        rules: ['MATCH,Work']
        """)
        let candidate = try MihomoCompiler.compile(compilationInput(doc))
        let report = try await checker.check(candidate)
        let issue = try #require(report.diagnostics.first)
        #expect(issue.index == 0)
        #expect(report.failure(for: candidate).resource != nil)
        #expect(issue.code == code)
        #expect(issue.section == "proxies")
    }
}

@Test func subscriptionDNSStaysWithOriginalNode() throws {
    let a = try compilationDocument("""
    dns:
      enable: true
      nameserver-policy:
        '+.example.org': tcp://resolver.example.org:5353
        'other.example.org': [192.0.2.1, 192.0.2.2]
    proxies:
      - {name: First, type: socks5, server: entry.example.org, port: 1080}
      - {name: Second, type: socks5, server: other.example.org, port: 1081}
      - {name: Outside, type: socks5, server: notexample.org, port: 1082}
      - {name: Literal, type: socks5, server: 192.0.2.12, port: 1083}
      - {name: Alias, type: socks5, SeRvEr: entry.example.org, port: 1085}
      - {name: Exact, type: socks5, SERVER: entry.example.org, server: other.example.org, port: 1086}
    proxy-groups: [{name: Select, type: select, proxies: [First, Second, Outside, Literal, Alias, Exact]}]
    rules: ['MATCH,Select']
    """)
    let b = try compilationDocument("""
    proxies:
      - {name: First, type: socks5, server: entry.example.org, port: 1084, Wayline_Node_DNS: {host: entry.example.org, servers: [192.0.2.3]}}
    """)
    var library = PersonalLibrary()
    let link = PersonalLibrary.Link(source: b.id, original: "First", name: "Other")
    library.links = [link]
    var rule = PersonalRule()
    rule.name = "Other"
    rule.ports = "443"
    rule.exit = .personal(link.id)
    library = try library.replacingRules([rule])
    let input = try compilationInput(a, others: [b], library: library)
    for measurement in [false, true] {
        let result = try MihomoCompiler.compile(input, measurement: measurement)
        let yaml = String(decoding: result.yaml, as: UTF8.self)
        let root = try YAML.parse(yaml)
        #expect(root["dns"] == nil)
        #expect(!yaml.contains("192.0.2.3"))
        let proxies = try #require(root["proxies"]?.sequence)
        func servers(_ port: Int) throws -> [String]? {
            let proxy = try #require(proxies.first { $0["port"]?.int == port })
            return proxy["wayline-node-dns"]?["servers"]?.sequence?.compactMap(\.string)
        }
        #expect(try servers(1080) == ["tcp://resolver.example.org:5353"])
        #expect(try servers(1081) == ["192.0.2.1", "192.0.2.2"])
        for port in 1082...1084 { #expect(try servers(port) == nil) }
        let alias = try #require(proxies.first { $0["port"]?.int == 1085 })
        #expect(alias["SeRvEr"]?.string == "entry.example.org")
        #expect(alias["server"] == nil)
        #expect(try servers(1085) == servers(1080))
        #expect(try servers(1086) == servers(1081))
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"] != nil))
func providerPreviewAndSelectionInIsolatedCore() async throws {
    let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"]))
    let executable = dir.appending(path: "WaylineCore")
    let digest = Data(SHA256.hash(data: try Data(contentsOf: executable, options: .mappedIfSafe)))
    let bridge = MihomoBridge(executable: executable, expectedSHA256: digest)
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try compilationDocument("""
    proxy-providers:
      Pool: {type: file, path: sample.yaml, override: {proxy-name: [{pattern: '^Alias$', target: B}], additional-prefix: 'N-'}}
    proxy-groups: [{name: Main, type: select, include-all: true, filter: '^N-'}]
    rules: ['MATCH,Main']
    """)
    let folder = root.appending(path: source.id.uuidString + "/Providers")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let doc = try RuntimeProviders.stage(source, plan: combine(source), root: root)
    let catalog = ConfigurationCatalog(doc, label: "A")
    let group = try #require(catalog.preview(in: [catalog], personal: nil).groups.first)
    let input = try compilationInput(doc)
    let missing = try await bridge.previewGroup(group, input: input)
    #expect(missing.providerFailure && missing.members.isEmpty)
    let file = folder.appending(path: "sample.yaml")
    try Data("proxies: [{name: A, type: direct}, {name: B, type: direct}]".utf8).write(to: file)
    let first = try await bridge.previewGroup(group, input: input)
    #expect(first.members.map(\.name) == ["N-A", "N-B"])
    let choice = try #require(first.members.last?.id)
    let selected = try compilationInput(doc, selections: [group.id: choice])
    let output = try MihomoCompiler.compile(selected, previous: MihomoCompiler.compile(input))
    #expect(output.selection?.member == choice)
    let restored = try await bridge.previewGroup(group, input: selected)
    #expect(restored.currentID == choice)

    // The native group filter collapses both post-override B entries.
    try Data("proxies: [{name: Alias, type: direct}, {name: B, type: direct}, {name: A, type: direct}]".utf8).write(to: file)
    let conflict = try await bridge.previewGroup(group, input: selected)
    #expect(conflict.members.map(\.name) == ["N-B", "N-A"])
    #expect(conflict.shadowedIDs == [choice])
    var session = SessionState()
    session.mockProfile = catalog.key
    session.mockSelections[catalog.key] = [group.id: choice]
    let snapshot = ProxySelection(profile: catalog.key, groups: [conflict], state: session)
    #expect(snapshot.lostPin(conflict) && snapshot.selected(conflict) == nil)
    #expect(!snapshot.canChoose(choice, in: group.id, state: session))
    let other = try #require(conflict.members.last?.id)
    #expect(snapshot.canChoose(other, in: group.id, state: session))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"] != nil))
func providerMixedIdentityAndRecovery() async throws {
    let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"]))
    let executable = dir.appending(path: "WaylineCore")
    let digest = Data(SHA256.hash(data: try Data(contentsOf: executable, options: .mappedIfSafe)))
    let bridge = MihomoBridge(executable: executable, expectedSHA256: digest)
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = UUID()
    let folder = root.appending(path: owner.uuidString + "/Providers")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "sample.yaml")
    try Data("proxies: [{name: Alpha, type: direct}, {name: Beta, type: socks5, server: 127.0.0.1, port: 82}]".utf8).write(to: file)
    func source(mixed: Bool, removed: Bool = false) throws -> SourceDocument {
        let text = """
        proxies: [{name: Alpha, type: http, server: 127.0.0.1, port: 81}]
        proxy-providers:
          Local: {type: inline, override: {additional-prefix: 'N-'}, payload: [{name: A, type: direct}\(removed ? "" : ", {name: B, type: direct}")]}
          Remote: {type: file, path: sample.yaml, dialer-proxy: Obsolete, override: {dialer-proxy: ""}}
        proxy-groups:
          - {name: Main, type: select, proxies: [Alpha], use: [Local\(mixed ? ", Remote" : "")], filter: '^A\u{60}^B\u{60}^N-', exclude-type: Http}
        rules: ['MATCH,Main']
        """
        return try SourceOverrides().merge(SourceYAML.document(text, id: owner, version: UUID()))
    }
    let first = try source(mixed: false)
    let catalog = ConfigurationCatalog(first, label: "A")
    let group = try #require(catalog.preview(in: [catalog], personal: nil).groups.first)
    let original = try await bridge.previewGroup(group, input: compilationInput(first))
    let pin = try #require(original.members.first { $0.name == "N-B" }?.id)
    let saved = [group.id: pin]
    let mixed = try source(mixed: true)
    let staged = try RuntimeProviders.stage(mixed, plan: combine(mixed), root: root)
    let actual = try await bridge.previewGroup(group, input: compilationInput(staged, selections: saved))
    #expect(actual.members.map(\.name) == ["Beta", "N-A", "N-B"])
    #expect(actual.currentID == pin)
    let removed = try source(mixed: false, removed: true)
    let stale = try compilationInput(removed, selections: saved)
    let reset = try MihomoCompiler.compile(stale)
    #expect(reset.names.removedChoices == saved)
    #expect(reset.yaml == (try MihomoCompiler.compile(compilationInput(removed))).yaml)
    let remaining = try await bridge.previewGroup(group, input: stale)
    #expect(remaining.members.map(\.name) == ["N-A"])
    let replacement = try #require(remaining.members.first?.id)
    #expect(remaining.currentID == replacement)
    let reselected = try MihomoCompiler.compile(compilationInput(removed, selections: [group.id: replacement]))
    #expect(reselected.names.removedChoices.isEmpty)
}

@Test func providerColdTargetAndPersonalMembers() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let yaml = """
    dns: {enable: true, proxy-server-nameserver-policy: {'+.example.org': ['192.0.2.1']}}
    proxy-providers: {Remote: {type: http, url: https://cdn.example.org/pool}}
    proxy-groups: [{name: Main, type: select, use: [Remote]}]
    rules: ['MATCH,Main']
    """
    let source = try compilationDocument(yaml)
    let group = ConfigurationCatalog.identity(source, source[.groups][0], .groups)
    let id = "group:" + group
    let saved = [group: "wl_pick_" + String(repeating: "1", count: 64)]
    #expect(try combine(source, mode: .global, pin: id, selections: saved).fallback == id)
    for exit in [PersonalRule.Exit.defaultProxy, .configurationGroup(source: source.id, name: "Main")] {
        var rule = PersonalRule()
        rule.name = "Test"
        rule.addresses = ["login.example.org"]
        rule.exit = exit
        let library = try PersonalLibrary().replacingRules([rule])
        #expect(try combine(source, library: library, selections: saved).personal.first?.target == id)
    }
    let other = try compilationDocument("proxies: [{name: Relay, type: socks5, server: relay.invalid, port: 1080}]")
    let link = PersonalLibrary.Link(source: other.id, original: "Relay", name: "Alias")
    let server = PersonalLibrary.Entry(yaml: "{name: Exit, type: socks5, server: exit.invalid, port: 1080}")
    let chain = PersonalLibrary.Chain(name: "Chain", relay: link.id, exit: server.id)
    var library = PersonalLibrary()
    library.links = [link]
    library.servers = [server]
    library.chains = [chain]
    var links = ConfigurationLinks()
    var options = MemberSettings(type: "select")
    options.additions = [server.id, link.id, chain.id].map(PersonalLibrary.key)
    links.groups["Main"] = options
    let edited = try compilationDocument(yaml, links: links)
    let input = try compilationInput(edited, others: [other], library: library)
    let staged = try RuntimeProviders.stage(edited, plan: input.configuration, root: root)
    var settings = AppSettings()
    settings.kernel.fingerprint = .safari
    let output = try MihomoCompiler.compile(compilationInput(staged, others: [other], library: library, settings: settings))
    let rootNode = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
    let titles = try #require(rootNode["proxy-groups"]?.sequence?.compactMap { $0["wayline-titles"] }.first)
    for (token, title) in zip(options.additions, ["Exit", "Alias", "Chain"]) {
        let name = try output.names.resolve(token)
        #expect(titles[name]?.string == title)
    }
    let pool = try #require(rootNode["proxy-providers"]?.mapping?.first?.value)
    #expect(pool["wayline-fingerprint"]?.string == "safari")
    #expect(pool["wayline-node-policy"]?["+.example.org"]?[0]?.string == "192.0.2.1")
}
