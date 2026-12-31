import CryptoKit
import Foundation
import Testing
import WaylineApplication
@testable import WaylineBridgeMihomo
import WaylineDomain
@testable import WaylinePersistence
import WaylineRuntimeAPI
import Yams

@Test func classicalRuleCompilationSample() throws {
    let payload = (0..<1000).map { "      - 'AND,((DOMAIN,a\($0).example.org),(NETWORK,TCP))'" }.joined(separator: "\n")
    let doc = try compilationDocument("""
    rule-providers:
      A:
        type: inline
        behavior: classical
        payload:
    \(payload)
    rules: ['RULE-SET,A,REJECT', 'MATCH,DIRECT']
    """)
    let input = try compilationInput(doc)
    let first = try MihomoCompiler.compile(input)
    for _ in 0..<5 {
        let start = ContinuousClock.now
        let output = try MihomoCompiler.compile(input)
        print(start.duration(to: .now))
        #expect(output.yaml == first.yaml)
    }
}

private func failure(_ candidate: MihomoCompilation, section: String = "rules", code: String = "invalid_rule",
                     group: Int? = nil, index: Int?) -> CompilationDiagnostic {
    let issue = CoreChecker.Report.Issue(code: code, section: section, group: group, index: index)
    let report = CoreChecker.Report(schemaVersion: 1, mihomoVersion: CoreProcess.expectedVersion, valid: false,
                                    diagnostics: [issue], countries: nil)
    return report.failure(for: candidate)
}

@Test func offlineFailureLogsOnlyKnownSections() throws {
    let doc = try compilationDocument("""
    proxies: [{name: A, type: http, server: proxy.example.org, port: 8080}]
    rules: ['MATCH,A']
    """)
    let candidate = try MihomoCompiler.compile(compilationInput(doc))
    for section in ["proxy-providers", "proxy-groups", "proxies", "rule-providers", "sub-rules", "rules"] {
        let issue = failure(candidate, section: section, code: "offline_unsupported", index: 0)
        #expect(issue.code == "offline_unsupported")
        #expect(issue.logCode.description == "offline_unsupported.\(section)")
    }
    let unknown = failure(candidate, section: "private-marker", code: "offline_unsupported", index: nil)
    #expect(unknown.logCode.description == "compilation")
    let untrusted = failure(candidate, section: "proxy-providers", code: "private-marker", index: nil)
    #expect(untrusted.logCode.description == "compilation")
}

@Test func ruleLocationsKeepOriginalOffsetsAndGuards() throws {
    let raw = try compilationDocument("""
    proxies: [{name: A, type: http, server: proxy.example.org, port: 8080}]
    rules: ['DOMAIN,removed.example.org,DIRECT','DOMAIN,example.org,REJECT','MATCH,A']
    """)
    var edits = SourceOverrides()
    try edits.apply(.delete(.rules, [0]), to: raw)
    try edits.apply(.rule(nil, "DOMAIN,first.example.org,A", append: false), to: edits.merge(raw))
    try edits.apply(.rule(nil, "DOMAIN,last.example.org,A", append: true), to: edits.merge(raw))
    var doc = try edits.merge(raw)
    doc.revision = 7
    let candidate = try MihomoCompiler.compile(compilationInput(doc))
    let expected: [(RuleLocation.Kind, Int, Bool)] = [
        (.prepend, 0, false), (.prepend, 0, true), (.original, 1, false), (.append, 0, false), (.append, 0, true),
        (.original, 2, false), (.original, 2, true), (.original, 2, false)
    ]
    #expect(candidate.rules.count == expected.count)
    for (index, entry) in expected.enumerated() {
        let issue = failure(candidate, index: index)
        #expect(issue.location == RuleLocation(entry.0, source: doc.id, version: doc.version, revision: 7,
                                               index: entry.1, protection: entry.2))
        #expect(!issue.message.contains("example.org") && issue.resource == nil)
    }
    #expect(failure(candidate, index: Int.max).location == RuleLocation(.rules))
    #expect(failure(candidate, index: -1).location == RuleLocation(.rules))
    #expect(failure(candidate, code: "private-marker", index: 0).code == "invalid_configuration")
    #expect(failure(candidate, section: "private-marker", index: 0).location == nil)
    var personal = PersonalRule()
    personal.name = "示例规则"
    personal.ports = "443"
    personal.exit = .node(source: doc.id, name: "A")
    let library = try PersonalLibrary().replacingRules([personal])
    let other = try MihomoCompiler.compile(compilationInput(doc, library: library, mode: .direct))
    #expect(failure(other, index: 1).location == RuleLocation(.personal(personal.id), version: library.ruleSet.revision, protection: true))
}

private func nestedRuleCandidates() throws -> [(MihomoCompilation, RuleLocation)] {
    let source = try compilationDocument("""
    rule-providers:
      Unused: {type: inline, behavior: domain, payload: [example.org]}
      A: {type: inline, behavior: classical, payload: ['NETWORK,TCP', 'DOMAIN-REGEX,[private-marker']}
      B: {type: inline, behavior: domain, payload: [example.org]}
    """)
    var links = ConfigurationLinks()
    for row in source[.ruleProviders].dropFirst() {
        links.ruleSets[row.key(.ruleProviders)] = ConfigurationCatalog.identity(source, row, .ruleProviders)
    }
    let linked = try compilationDocument("rules: ['RULE-SET,A,DIRECT','RULE-SET,B,REJECT','MATCH,DIRECT']", links: links)
    let provider = try MihomoCompiler.compile(compilationInput(linked, others: [source]))
    #expect(provider.revision.providers.count == 2)
    for row in source[.ruleProviders].dropFirst() {
        let key = ConfigurationCatalog.identity(source, row, .ruleProviders)
        #expect(provider.revision.providers[key] == Data(SHA256.hash(data: Data(row.yaml.utf8))))
    }
    let sub = try compilationDocument("""
    rules: ['SUB-RULE,(NETWORK,TCP),A','SUB-RULE,(NETWORK,UDP),B','MATCH,REJECT']
    sub-rules:
      Unused: ['MATCH,DIRECT']
      A: ['DOMAIN,example.org,REJECT','DOMAIN-REGEX,[private-marker,DIRECT']
      B: ['MATCH,DIRECT']
    """)
    let nested = try MihomoCompiler.compile(compilationInput(sub))
    let raw = try compilationDocument("rules: ['MATCH,DIRECT']")
    var edits = SourceOverrides()
    try edits.apply(.rule(nil, "DOMAIN-REGEX,[private-marker,REJECT", append: true), to: raw)
    let override = try edits.merge(raw)
    return [
        (provider, .init(.ruleProvider, source: source.id, version: source.version, revision: source.revision, group: 1, index: 1)),
        (nested, .init(.subRule, source: sub.id, version: sub.version, revision: sub.revision, group: 1, index: 1)),
        (try MihomoCompiler.compile(compilationInput(override)),
            .init(.append, source: raw.id, version: raw.version, revision: override.revision, index: 0))
    ]
}

@Test func ruleLocationOrdinalsAreBoundToTheEmittedGraph() throws {
    for (candidate, expected) in try nestedRuleCandidates().prefix(2) {
        let provider = expected.kind == .ruleProvider
        let groups = provider ? candidate.providerPositions : candidate.subrulePositions
        let group = try #require(groups.firstIndex { $0.index == 1 })
        let section = provider ? "rule-providers" : "sub-rules"
        let code = provider ? "provider_content" : "invalid_rule"
        let issue = failure(candidate, section: section, code: code, group: group, index: 1)
        #expect(issue.location == expected)
        #expect(!issue.message.contains("private-marker"))
        #expect(failure(candidate, section: section, code: code, index: 1).location == RuleLocation(expected.kind))
        #expect(failure(candidate, section: section, code: code, group: group, index: -1).location?.index == nil)
        #expect(failure(candidate, section: section, code: code, group: Int.max, index: 1).location?.source == nil)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"] != nil))
func ruleLocationsFromIsolatedCore() async throws {
    let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["WAYLINE_CHECK_BUILD"]))
    let core = dir.appendingPathComponent("WaylineCore")
    let digest = Data(SHA256.hash(data: try Data(contentsOf: core, options: .mappedIfSafe)))
    let checker = CoreChecker(executable: core, expectedSHA256: digest)
    // Only inline declarations require every row to survive native insertion.
    var doc = try compilationDocument("""
    rule-providers:
      A: {type: http, behavior: classical, url: https://example.org/rules.yaml, payload: ['DOMAIN,example.org','DOMAIN-REGEX,[private-marker']}
    rules: ['RULE-SET,A,REJECT','MATCH,DIRECT']
    """)
    doc.providerDirectory = "/tmp/\(doc.id)"
    let external = try MihomoCompiler.compile(compilationInput(doc))
    let externalReport = try await checker.check(external)
    #expect(externalReport.valid)
    for (candidate, expected) in try nestedRuleCandidates() {
        let report = try await checker.check(candidate)
        #expect(!report.valid)
        let diagnostic = report.failure(for: candidate)
        #expect(diagnostic.location == expected)
        #expect(!diagnostic.message.contains("private-marker"))
    }
}

@Test func ruleSourceFinalCompilesToProtectedMatchAndKeepsReferences() throws {
    let original = """
    proxies: [{name: A, type: http, server: proxy.example.org, port: 8080}]
    rules: ['DOMAIN,example.org,REJECT', ' final , A ', 'MATCH,DIRECT']
    """
    let doc = try compilationDocument(original)
    var overrides = SourceOverrides()
    try overrides.apply(.rule(nil, "NETWORK,TCP,DIRECT", append: true), to: doc)
    let merged = try overrides.merge(doc)
    let candidate = try MihomoCompiler.compile(compilationInput(merged))
    let output = try YAML.parse(String(decoding: candidate.yaml, as: UTF8.self))
    let name = try candidate.names.resolve(ConfigurationCatalog.identity(doc, doc[.nodes][0], .nodes))
    #expect(output["rules"]?.array(of: String.self) == [
        "DOMAIN,example.org,REJECT", "NETWORK,TCP,DIRECT", "NETWORK,UDP," + name, "NETWORK,UDP,REJECT", "MATCH," + name
    ])
    #expect(candidate.sourcePositions.map(\.origin) == [.original, .append, .fallback])
    #expect(candidate.warnings.contains { $0.code == "truncated_rules" })
    let renamed = original.replacingOccurrences(of: "name: A", with: "name: B")
    let result = try SourceReferences(SourceYAML.parse(original)).reconcile(.raw(renamed), draft: renamed)
    #expect(try compilationDocument(result)[.rules][1].yaml == " final , B ")
    #expect(throws: SourceIssue.self) { try overrides.apply(.rule(nil, "FINAL,REJECT", append: false), to: doc) }
    for raw in [
        "rules: ['FINAL,missing']",
        "rules: ['FINAL,DIRECT,src']",
        "rules: ['MATCH,REJECT', 'FINAL,DIRECT']",
        "rules: ['SUB-RULE,(NETWORK,TCP),A', 'MATCH,DIRECT']\nsub-rules: {A: ['FINAL,REJECT']}"
    ] {
        #expect(try SourceYAML.document(raw, id: UUID(), version: UUID()).mergeBlocked)
    }
}

@Test func indexedRulesFollowTheCurrentRows() throws {
    var doc = try SourceYAML.document("rules: ['DOMAIN,example.org,DIRECT','FINAL,REJECT']",
                                      id: UUID(), version: UUID(), retainRules: true)
    let original = try MihomoCompiler.compile(compilationInput(doc))
    let changed = try compilationDocument("rules: ['DOMAIN,login.example.org,REJECT','FINAL,REJECT']")
    doc.resources[.rules] = changed[.rules]
    let output = try MihomoCompiler.compile(compilationInput(doc))
    #expect(output.yaml != original.yaml)
    #expect(output.yaml == (try MihomoCompiler.compile(compilationInput(changed))).yaml)
    doc.resources[.rules]?[1].origin = .append
    #expect(throws: SourceIssue.self) { try ConfigurationRules(doc) }
}

@Test func localEditableRowsKeepTheirFilePositions() throws {
    var doc = try compilationDocument("rules: ['NETWORK,UDP,REJECT','DOMAIN,example.org,REJECT','FINAL,DIRECT']")
    doc.local = true
    doc.parsedRules = []
    for i in doc[.rules].indices { doc.resources[.rules]?[i].origin = .added }
    let output = try MihomoCompiler.compile(compilationInput(doc))
    #expect(output.sourcePositions.map(\.origin) == [.original, .original, .original])
    #expect(failure(output, index: 1).location == RuleLocation(.original, source: doc.id,
        version: doc.version, revision: doc.revision, index: 1))
    #expect(try YAML.parse(String(decoding: output.yaml, as: UTF8.self))["rules"]?.sequence?.last?.string == "MATCH,DIRECT")
}

@Test func ruleParametersAndNestedCapabilitiesStayGuarded() throws {
    let typo = "IP-CIDR,192.0.2.0/24,REJECT,no-resolv"
    for raw in [typo, "AND,((IP-CIDR,192.0.2.0/24,no-resolv),(NETWORK,TCP)),REJECT",
                "UNKNOWN,example.org,REJECT", "RULE-SET,A,REJECT,no-resolve,no-resolve"] {
        #expect(ParsedRule(raw).issue != nil)
    }
    #expect(ParsedRule("IP-CIDR,192.0.2.0/24,no-resolv", context: .classical).issue != nil)
    for row in ["AND,((NETWORK,TCP),(PROCESS-NAME,Example))", "GEOSITE,example", "REMATCH-NAME,example"] {
        let doc = try compilationDocument("""
        rule-providers:
          A: {type: inline, behavior: classical, payload: ['DOMAIN,example.org','\(row)']}
        rules: ['RULE-SET,A,REJECT','MATCH,DIRECT']
        """)
        var settings = AppSettings()
        settings.kernel.processMode = .off
        let input = try compilationInput(doc, settings: settings)
        if row.hasPrefix("REMATCH-") {
            #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(input) }
        } else {
            #expect(try String(decoding: MihomoCompiler.compile(input).yaml, as: UTF8.self).contains(row))
        }
    }
}

@Test func externalClassicalDeclarationKeepsLocationAndFallback() throws {
    for row in ["NETWORK,icmp", "IP-CIDR,192.0.2.0/33", "IP-SUFFIX,192.0.2.0/33",
                "DST-PORT,80//443", "DSCP,*", "DOMAIN,https://example.org", "IP-CIDR,192.0.2.0/24,no-resolv"] {
        #expect(ParsedRule(row, context: .classical).issue != nil)
    }
    var source = try compilationDocument("""
    rule-providers:
      A: {type: http, behavior: classical, url: https://example.org/rules.yaml, payload: ['DOMAIN,example.org']}
    rules: ['RULE-SET,A,REJECT','MATCH,DIRECT']
    """)
    source.providerDirectory = "/tmp/\(source.id)"
    let output = try MihomoCompiler.compile(compilationInput(source))
    #expect(output.providerPositions.first?.count == 1)
    #expect(output.providerPositions.first?.source == source.id)
    #expect(output.providerPositions.first?.remote == true)
}

@Test func externalRuleDownloadBindsOwnerAndFailure() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "example.yaml")
    try Data("""
    proxies: [{name: Relay, type: socks5, server: 192.0.2.12, port: 1080}]
    rule-providers:
      Unused: {type: inline, behavior: domain, payload: [example.org]}
      Sites: {type: http, url: 'https://example.org/rules', proxy: Relay, behavior: domain, format: mrs, path: cache, interval: 60, size-limit: 2048}
    rules: ['RULE-SET,Sites,Relay','MATCH,DIRECT']
    """.utf8).write(to: file)
    let files = SubscriptionFiles(data: folder, subscriptions: folder)
    var item = Subscription(localFile: file)
    let imported = try await files.prepareImport(file, for: item)
    let version = UUID()
    try files.registerLocal(item.id)
    try files.writeCache(try #require(imported.content), for: item.id, version: version)
    item.cacheID = version
    try files.save([item])
    let source = try await files.document(item)
    var links = ConfigurationLinks()
    links.ruleSets["Remote"] = ConfigurationCatalog.identity(source, source[.ruleProviders][1], .ruleProviders)
    let linked = try compilationDocument("""
    proxies: [{name: Relay, type: socks5, server: 192.0.2.13, port: 1080}]
    rules: ['RULE-SET,Remote,Relay','MATCH,DIRECT']
    """, links: links)
    let plan = try compilationInput(linked, others: [source]).configuration
    let staged = try await files.runtimeDocument(source, plan: plan)
    let output = try MihomoCompiler.compile(compilationInput(linked, others: [staged]))
    let root = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
    let rules = try #require(root["rule-providers"]?.mapping?.first?.value)
    let proxy = try #require(root["proxies"]?.sequence?.first { $0["server"]?.string == "192.0.2.12" })
    #expect(rules["proxy"]?.string == proxy["name"]?.string)
    #expect(rules["format"]?.string == "mrs" && rules["path"]?.string == "cache")
    #expect(rules["size-limit"]?.int == 2048 && rules["interval"]?.int == 60)
    let failure = output.loadFailure(.init(group: 0, reason: "503"))
    #expect(failure.message.contains("HTTP 503"))
    let fallback = try #require(output.ruleEvent(.init(id: 3, code: "rule_fallback", message: "0:503")))
    #expect(fallback.kind == .warning && fallback.message?.contains("#2") == true && fallback.message?.contains("HTTP 503") == true)
    let empty = try #require(output.ruleEvent(.init(id: 4, code: "rule_http", message: "0:0")))
    #expect(empty.kind == .info && empty.message?.contains("0") == true)
    #expect(output.ruleEvent(.init(id: 5, code: "rule_cache", message: "9:1")) == nil)
    #expect(output.ruleEvent(.init(id: 6, code: "rule_http", message: "0:private-marker")) == nil)
    #expect(!output.loadFailure(.init(group: 0, reason: "private-marker")).message.contains("private-marker"))
    #expect(failure.location == RuleLocation(.ruleProvider, source: item.id, version: version,
                                             revision: source.revision, group: 1))
    #expect(output.loadFailure(.init(group: 9, reason: "0")).location == RuleLocation(.ruleProvider))
}

@Test func nativeRuleSpellingPreservesReferencesAndEditing() throws {
    for predicate in ["IN-TYPE,HTTP / SOCKS", "DST-PORT,[80-443]/[8080]"] {
        let text = predicate + ",DIRECT"
        var draft = RuleDraft(text)
        #expect(draft.fieldIssue == nil)
        draft.target = "REJECT"
        #expect(draft.text == predicate + ",REJECT")
        #expect(ParsedRule(predicate, context: .classical).issue == nil)
    }
    for predicate in ["IN-TYPE,HTTP / unknown", "IN-TYPE,HTTP / ", "DST-PORT,[1-65536]"] {
        #expect(ParsedRule(predicate + ",DIRECT").issue != nil)
        #expect(ParsedRule(predicate, context: .classical).issue != nil)
    }
    var personal = PersonalRule()
    personal.name = "Example"
    personal.ports = "[80-443]"
    personal.exit = .reject
    #expect(personal.issue != nil)

    let doc = try compilationDocument("""
    rule-providers:
      Sites: {type: inline, behavior: classical, payload: ['SRC-GEOIP,LAN', 'IN-TYPE,HTTP / SOCKS']}
    rules: ['SUB-RULE,(GEOIP,lan),Local', 'MATCH,DIRECT']
    sub-rules:
      Local: ['AND,((RULE-SET,Sites),(DST-PORT,[80-443])),REJECT']
    """)
    let output = try MihomoCompiler.compile(compilationInput(doc))
    let root = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
    let key = ConfigurationCatalog.identity(doc, doc[.ruleProviders][0], .ruleProviders)
    let set = try output.names.resolve(key)
    let sub = try output.names.resolve("sub:Local")
    #expect(root["rules"]?.sequence?.first?.string == "SUB-RULE,(GEOIP,lan)," + sub)
    #expect(root["sub-rules"]?[sub]?.sequence?.first?.string == "AND,((RULE-SET," + set + "),(DST-PORT,[80-443])),REJECT")
}

@Test func nativeRangeWhitespaceIsLimitedToSegmentEdges() {
    for predicate in ["DST-PORT,[1-2]/\t[3-65535]", "DST-PORT,1-2/\t3-65535", "DSCP,[0]/\t[1-63]",
                      "SRC-PORT,1-2\t/\u{2003}3-4", "IN-PORT,\t[1-2]\t/3"] {
        var draft = RuleDraft(predicate + ",DIRECT")
        #expect(draft.fieldIssue == nil)
        draft.target = "REJECT"
        #expect(draft.text == predicate + ",REJECT")
        let classical = ParsedRule(predicate, context: .classical)
        #expect(classical.issue == nil)
        #expect(classical.raw == predicate)
    }
    for predicate in ["DST-PORT,1-\t2", "DSCP,[0]/[1-\t63]", "IN-PORT,[\t1-2]", "DST-PORT,1/\t65536",
                      "DSCP,0/\t64", "SRC-PORT,1/\t/2", "DST-PORT,1/\t3-2"] {
        #expect(ParsedRule(predicate + ",DIRECT").issue != nil)
        #expect(ParsedRule(predicate, context: .classical).issue != nil)
    }
    var personal = PersonalRule()
    personal.name = "Example"
    personal.exit = .reject
    personal.ports = "1-2/\t3-65535"
    #expect(personal.issue != nil)
    personal.ports = "1-2/3-65535"
    #expect(personal.issue == nil)
}

@Test func localSubruleAndRematchKeepTheirDiagnostics() throws {
    var doc = try compilationDocument("""
    proxies: [{name: Example, type: http, server: 127.0.0.1, port: 8080}]
    rules: ['SUB-RULE,(NETWORK,TCP),Local','MATCH,DIRECT']
    sub-rules: {Local: ['NETWORK,TCP,Example', 'MATCH,Example']}
    """)
    _ = try MihomoCompiler.compile(compilationInput(doc))
    doc.local = true
    let rematch = try compilationDocument("rules: ['NETWORK,UDP,REJECT','NOT,((REMATCH-NAME,Example)),DIRECT','MATCH,DIRECT']")
    for (source, code) in [(doc, "subrule_udp"), (rematch, "unsafe_rule")] {
        do {
            _ = try MihomoCompiler.compile(compilationInput(source))
            Issue.record("Expected \(code)")
        } catch let diagnostic as CompilationDiagnostic {
            #expect(diagnostic.code == code)
            #expect(diagnostic.index == 1)
        }
    }
}
