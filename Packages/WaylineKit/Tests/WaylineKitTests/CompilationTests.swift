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
    #expect(first.revision.target == .capture(.tun))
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
    settings.proxy.credentialID = reference
    let input = try compilationInput(mode: .direct, settings: settings)
    let ephemeral = UUID().uuidString
    let login = try ProxyLogin(username: "test", password: ephemeral)
    func candidate(_ id: UUID) -> RuntimeConfiguration {
        .init(configuration: input.configuration, documents: [:], library: input.library,
              settings: settings, target: .localOnly, login: (id, login))
    }
    #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(candidate(UUID())) }
    let current = candidate(reference)
    let result = try MihomoCompiler.compile(current)
    let yaml = try YAML.parse(String(decoding: result.yaml, as: UTF8.self))
    let matches = yaml["authentication"]?[0]?.string == "test:" + ephemeral
    #expect(matches)
    let isPrivate = !String(reflecting: current).contains(ephemeral) && !String(reflecting: result).contains(ephemeral)
    #expect(isPrivate)
}

@Test func malformedNestedNodeFieldsFailBeforeChecking() throws {
    let doc = try compilationDocument("""
    proxies:
      - name: Work
        type: http
        server: work.invalid
        port: 8080
        headers: {X-Test: {path: example.invalid}}
    rules: ['MATCH,Work']
    """)
    let input = try compilationInput(doc)
    #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(input) }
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
    proxy-groups: [{name: Select, type: select, proxies: [First, Second, Outside, Literal]}]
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
    }
}
