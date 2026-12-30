import Foundation
import Testing
import WaylineDomain
import WaylineApplication
@testable import WaylinePersistence

private let sample = "{name: A, type: http, server: example.invalid, port: 80}"
private let remote = "P: {type: http, url: 'https://example.invalid/feed'}"

private func original(_ yaml: String = "rules: ['MATCH,DIRECT']") throws -> SourceDocument {
    try SourceYAML.document(yaml, id: UUID(), version: UUID(), retainRules: true)
}

private func pool(_ yaml: String, source: String = "rules: ['MATCH,DIRECT']") throws -> SourceDocument {
    let raw = try original(source)
    var changes = SourceOverrides()
    try changes.apply(.fragment(.proxyProviders, nil, yaml), to: raw)
    return try changes.merge(raw)
}

@Test func proxyProviderKindsAndDeclaredCounts() throws {
    for (type, extra) in [("inline",""), ("file","path: pools/list.yaml,"), ("http","url: https://example.invalid,")] {
        let result = try pool("P: {type: \(type), \(extra) payload: [\(sample)]}")
        #expect(result[.nodes].isEmpty && result.proxyProviderNames == ["P"])
        let row = try #require(result[.proxyProviders].first)
        #expect(row.payloadCount == 1 && row.origin == .added)
        #expect(row.detail.contains(type == "inline" ? "已声明" : "未知"))
        #expect(row.values["payload"] == nil)
        #expect(!result.mergeBlocked && result.text == "rules: ['MATCH,DIRECT']")
    }
    let empty = try pool(remote)
    #expect(empty[.proxyProviders][0].payloadCount == 0)
}

@Test func proxyProviderSchemaRejections() throws {
    for input in ["type: inline", "type: inline, payload: []", "type: bundle", "type: file",
                  "type: http", "type: file, path: ../out", "type: file, path: /outside",
                  "type: file, path: a, proxy: DIRECT", "type: inline, payload: [uri]",
                  "type: inline, payload: [{type: http, name: A}]",
                  "type: inline, payload: [\(sample)], exclude-type: HTTP",
                  "type: inline, payload: [\(sample)], filter: '^B'",
                  "type: inline, payload: [\(sample)], exclude-filter: A"] {
        #expect(throws: SourceIssue.self) { try pool("P: {\(input)}") }
    }
    for field in ["interval: -1", "interval: '42'", "size-limit: 0.5", "size-limit: -1",
                  "header: {X: value}", "header: {X: [false]}", "header: {'Bad Header': [test]}",
                  "header: {X: [a], x: [b]}", "proxy: Missing", "dialer-proxy: Missing",
                  "health-check: {enable: true}", "health-check: {lazy: true}",
                  "health-check: {enable: false, expected-status: 600}",
                  "health-check: {enable: true, url: 'file:///check'}",
                  "health-check: {enable: false, timeout: -1}", "override: {tfo: 'true'}",
                  "override: {ip-version: nope}", "override: {proxy-name: [{pattern: x}]}",
                  "override: {override-expr: [true]}", "override: {dialer-proxy: Missing}",
                  "payload: [{name: A, type: http, server: example.invalid, port: '80'}]",
                  "payload: [{name: A, type: http, server: example.invalid, port: 80, dialer-proxy: Missing}]",
                  "filter: '['", "exclude-type: [ss]", "age-secret-key: true"] {
        #expect(throws: SourceIssue.self) { try pool("P: {type: http, url: https://example.invalid, \(field)}") }
    }
    #expect(throws: SourceIssue.self) { try pool("default: {type: file, path: pools/a}") }
}

@Test func proxyProviderStructuredRoundTrip() throws {
    let rules = [ProxyProviderSettings.Replacement(pattern: "^A", target: "B$1"), .init(pattern: "B", target: "")]
    let fields = ["provider":"123", "type":"http", "url":"https://example.invalid",
                  "interval":"0", "size-limit":"1024", "health-check.enable":"true", "health-check.lazy":"false",
                  "health-check.url":"https://example.invalid/test", "health-check.expected-status":"200,204/301-302",
                  "health-check.timeout":"5000", "override.udp":"false", "override.skip-cert-verify":"false",
                  "override.proxy-name":ProxyProviderSettings.Replacement.field(rules),
                  "override.additional-prefix":"A: ", "override.additional-suffix":" #1", "override.ip-version":"ipv6-prefer",
                  "header":NodeHeader.field([.init(name:"X-Test",value:"1"), .init(name:"X-Test",value:"2")])]
    let draft = try SourceYAML.draft(.proxyProviders, yaml:"", fields:fields)
    for (key, val) in fields { #expect(draft.values[key] == val, "field \(key)") }
    #expect(draft.providerIssue == nil, "\(draft.providerIssue ?? "")")
    let merged = try pool(draft.yaml)
    let entry = try #require(try SourceYAML.parse(merged.mergedText)["proxy-providers"]?.mapping?.first?.value)
    #expect(entry["override"]?["udp"]?.bool == false)
    #expect(entry["override"]?["tfo"] == nil)
    #expect(entry["header"]?["X-Test"]?.sequence?.count == 2)
    #expect(entry["override"]?["proxy-name"]?[1]?["target"]?.string == "")
    let reset = try SourceYAML.draft(.proxyProviders, yaml: draft.yaml, fields:["override.udp":"", "clearDialer":"true"])
    #expect(reset.values["override.udp"] == nil && reset.values["override.dialer-proxy"] == "")
    let inherited = try SourceYAML.draft(.proxyProviders, yaml:reset.yaml, fields:["clearDialer":"false"])
    #expect(inherited.values["override.dialer-proxy"] == nil)
    #expect(!GroupYAML.validStatus(Array(repeating:"204", count:29).joined(separator:",")))
}

@Test func proxyProviderPreservesExtensions() throws {
    let yaml = """
    Custom:
      type: inline
      extension: {format: 42}
      payload: [{name: A, type: uncommon, vendor: {nested: [true, "1"]}}]
      override:
        special: [x, y]
        override-expr: ['.udp = true', '.name |= upcase']
    """
    let result = try SourceYAML.draft(.proxyProviders, yaml:yaml, fields:["override.tfo":"false"])
    let before = try SourceYAML.parse(yaml)["Custom"]
    let after = try SourceYAML.parse(result.yaml)["Custom"]
    for key in ["extension","payload"] { #expect(before?[key] == after?[key]) }
    #expect(before?["override"]?["override-expr"] == after?["override"]?["override-expr"])
    #expect(before?["override"]?["special"] == after?["override"]?["special"])
    #expect(try !pool(result.yaml).mergeBlocked)
}

@Test func proxyProviderDraftIsolationAndSwitching() throws {
    var draft = ProxyProviderDraft()
    var fields = ["type":"http", "url":"https://example.invalid", "path":"cache", "payload":"[\(sample)]",
                  "payloadCount":"1", "header":"mock", "override.udp":"false"]
    draft.select("file", fields:&fields)
    #expect(fields["url"] == "" && fields["path"] == "" && fields["header"] == "")
    fields["path"] = "input"
    draft.select("inline", fields:&fields)
    #expect(fields["payload"] == "" && draft.backup?.0 == "[\(sample)]")
    fields["payload"] = draft.backup?.0
    let edits = ProxyProviderDraft.edits(fields, from: ["type":"http", "payload":"[\(sample)]"])
    #expect(edits["payload"] == "[\(sample)]")
    fields["payload"] = "[]"
    draft.select("file", fields:&fields)
    #expect(fields["path"] == "input")
    draft.select("http", fields:&fields)
    #expect(fields["path"] == "cache" && fields["payload"] == "[\(sample)]" && fields["override.udp"] == "false")
    let raw = try original("proxy-providers: {\(remote)}")
    let bytes = raw.text
    let fragment = try SourceYAML.draft(.proxyProviders, yaml:raw[.proxyProviders][0].yaml, fields:["payload":"[\(sample)]"])
    let rows = try ProxyProviderYAML.nodes(fragment.values["payload"] ?? "")
    let copy = try SourceYAML.draft(.nodes, yaml:rows[0].yaml, fields:["name":"B"])
    let updated = ProxyProviderDraft.sequence([copy.yaml, rows[0].yaml])
    #expect(try ProxyProviderYAML.nodes(updated).map(\.title) == ["B", "A"])
    #expect(raw.text == bytes && raw[.proxyProviders][0].payloadCount == 0)
}

@Test func proxyProviderExactNamespaceRename() throws {
    let source = """
    proxies: [{name: A, type: http, server: example.invalid, port: 80}]
    proxy-providers:
      A:
        type: http
        url: https://example.invalid/A
        proxy: A
        dialer-proxy: A
        filter: A
        header: {X: [A]}
        override: {dialer-proxy: A, proxy-name: [{pattern: A, target: A}]}
        payload: [{name: A, type: http, port: 80, server: A, password: A, dialer-proxy: A}]
    proxy-groups: [{name: Select, type: select, use: [A], proxies: [A]}]
    rule-providers: {A: {type: inline, behavior: domain, payload: [example.invalid]}}
    rules: ['RULE-SET,A,A']
    """
    let changed = try SourceYAML.applying(.fields(.nodes,0,["name":"Gateway"]), to:source)
    let root = try SourceYAML.parse(changed)
    let definition = try #require(root["proxy-providers"]?["A"])
    #expect(definition["proxy"]?.string == "Gateway" && definition["dialer-proxy"]?.string == "Gateway")
    #expect(definition["override"]?["dialer-proxy"]?.string == "Gateway")
    #expect(definition["payload"]?[0]?["dialer-proxy"]?.string == "Gateway")
    #expect(definition["payload"]?[0]?["server"]?.string == "A")
    #expect(definition["payload"]?[0]?["password"]?.string == "A")
    #expect(definition["header"]?["X"]?[0]?.string == "A")
    #expect(definition["override"]?["proxy-name"]?[0]?["target"]?.string == "A")
    #expect(root["proxy-groups"]?[0]?["use"]?[0]?.string == "A")
    let renamed = try SourceYAML.applying(.fields(.proxyProviders,0,["provider":"Pool"]), to:changed)
    let parsed = try SourceYAML.parse(renamed)
    #expect(parsed["proxy-groups"]?[0]?["use"]?[0]?.string == "Pool")
    #expect(parsed["rule-providers"]?["A"] != nil && parsed["rules"]?[0]?.string == "RULE-SET,A,Gateway")
    #expect(parsed["proxy-providers"]?["Pool"]?["filter"]?.string == "A")
}

@Test func proxyProviderLifecycleAndSuspendedReferences() throws {
    let raw = try original("proxies: [\(sample)]")
    var changes = SourceOverrides()
    try changes.apply(.fragment(.proxyProviders,nil,"P: {type: file, path: inputs/P, dialer-proxy: A}"),to:raw)
    try changes.apply(.fields(.groups,nil,["name":"Select","type":"select","use":"P"]),to:changes.merge(raw))
    let active = try changes.merge(raw)
    #expect(active[.proxyProviders][0].providerUseCount == 1)
    #expect(throws: SourceIssue.self) { try changes.apply(.delete(.proxyProviders,[0]),to:active) }
    let upstream = try original("proxies: [\(sample)]\nproxy-providers: {\(remote)}")
    let conflict = try changes.merge(upstream)
    #expect(conflict.mergeBlocked && conflict.conflicts[.proxyProviders]?.count == 1)
    #expect(throws: SourceIssue.self) { try changes.apply(.delete(.nodes,[0]),to:conflict) }
    let paused = try #require(conflict.conflicts[.proxyProviders]?.first)
    #expect(throws: SourceIssue.self) { try changes.apply(.delete(.proxyProviders,[paused.id]),to:conflict) }
    try changes.apply(.fields(.proxyProviders,paused.id,["provider":"Q"]),to:conflict)
    let repaired = try changes.merge(upstream)
    #expect(!repaired.mergeBlocked && repaired[.groups][0].values["use"] == "Q")
    try changes.apply(.delete(.proxyProviders,[0]), to:repaired)
    let hidden = try changes.merge(upstream)
    #expect(hidden.proxyProviderNames == ["Q"])
    #expect(throws: SourceIssue.self) { try changes.apply(.fragment(.proxyProviders,nil,remote), to:hidden) }
    try changes.apply(.restore(.proxyProviders,[0]),to:hidden)
    #expect(try changes.merge(upstream).proxyProviderNames == ["P","Q"])
    try changes.apply(.enable(false),to:repaired)
    #expect(try changes.merge(upstream).mergedText == upstream.text)
    try changes.apply(.clear,to:repaired)
    #expect(changes.isEmpty)
}

@Test func proxyProviderDynamicAndImplicitNames() throws {
    let only = try original("proxy-providers: {\(remote)}\nproxy-groups: [{name: P, type: select, include-all-providers: true, use: [Ignored]}]")
    let merged = try SourceOverrides().merge(only)
    #expect(!merged.mergeBlocked)
    var changes = SourceOverrides()
    #expect(throws: SourceIssue.self) { try changes.apply(.delete(.proxyProviders,[0]), to:merged) }
    let staticGroup = try original("proxy-groups: [{name: P, type: select, proxies: [DIRECT]}]")
    #expect(throws: SourceIssue.self) { try changes.apply(.fragment(.proxyProviders,nil,remote), to:staticGroup) }
    try changes.apply(.fragment(.proxyProviders,nil,remote),to:original())
    #expect(try changes.merge(staticGroup).conflicts[.proxyProviders]?.count == 1)
    let combined = try original("proxy-providers: {\(remote)}\nproxy-groups: [{name: P, type: select, include-all: true}]")
    #expect(try !SourceOverrides().merge(combined).mergeBlocked)
}

@Test func proxyProviderDownloadAndDialerCycles() throws {
    func check(_ pool: String, _ group: String) throws -> SourceDocument {
        try SourceOverrides().merge(original("proxy-providers: {P: {\(pool)}}\nproxy-groups: [{name: G, type: select, \(group)}]"))
    }
    let download = try check("type: http, url: https://example.invalid, proxy: G", "use: [P]")
    #expect(!download.mergeBlocked && download[.proxyProviders][0].providerWarning != nil)
    let loop = "type: inline, payload: [\(sample)], override: {dialer-proxy: G}"
    #expect(try check(loop,"use: [P]").mergeBlocked)
    let optional = try check(loop,"use: [P], proxies: [DIRECT]")
    #expect(!optional.mergeBlocked && optional[.proxyProviders][0].providerWarning != nil)
    let all = try check(loop,"include-all-providers: true")
    #expect(!all.mergeBlocked && all[.proxyProviders][0].providerWarning != nil)
    let shadowed = try check("type: inline, payload: [\(sample)], dialer-proxy: Gone, override: {dialer-proxy: ''}", "use: [P]")
    #expect(!shadowed.mergeBlocked)
}

@Test func proxyProviderPathSafetyAndCache() throws {
    let source = "proxy-providers: {\(remote)}"
    let shared = try pool(remote.replacingOccurrences(of:"P:",with:"Other:"), source:source)
    #expect(!shared.mergeBlocked && shared[.proxyProviders][1].providerWarning == nil)
    let separate = try pool("Q: {type: http, url: https://example.invalid/feed, header: {X: [sample]}}", source:source)
    #expect(!separate.mergeBlocked && separate[.proxyProviders].count == 2)
    let rules = "rule-providers: {Rules: {type: file, behavior: domain, path: shared/list}}"
    let isolated = try pool("Q: {type: http, url: https://example.invalid, path: ./shared/x/../list}", source:rules)
    #expect(!isolated.mergeBlocked && isolated[.ruleProviders].first?.values["path"] == "shared/list")
    let local = try pool("Q: {type: file, path: shared/list}", source:rules)
    #expect(!local.mergeBlocked && local[.proxyProviders][0].providerWarning != nil)
}

@Test func sshLegacyProviderWarnsOnReadAndRequiresPinOnEdit() throws {
    let yaml = "P: {type: inline, payload: [{name: A, type: ssh, server: example.org, port: 22, username: example, password: sample}]}"
    let doc = try original("proxy-providers: {\(yaml)}")
    let row = try #require(doc[.proxyProviders].first)
    #expect(row.providerIssue == nil && row.providerWarning != nil)
    let draft = try SourceYAML.draft(.proxyProviders, yaml: yaml, fields: [:])
    #expect(draft.providerIssue != nil)
}

@Test func proxyProviderRedactionAndLargePayload() async throws {
    let list = (0..<2000).map { "{name: N\($0), type: http, server: hidden.invalid, port: 80, password: sentinel}" }.joined(separator:",")
    let yaml = "proxy-providers: {P: {type: http, url: https://hidden.invalid/sentinel, header: {X: [sentinel]}, payload: [\(list)], age-secret-key: sentinel}}"
    let doc = try SourceOverrides().merge(original(yaml))
    #expect(doc[.proxyProviders][0].payloadCount == 2000)
    #expect(!doc.preview.contains("sentinel") && !doc.mergedPreview.contains("hidden.invalid"))
    let results = try await SourceListing.make(doc,kind:.proxyProviders,scope:.all,type:"",query:"sentinel")
    #expect(results.rows.isEmpty && doc.notices.allSatisfy { !$0.contains("sentinel") })
}

@Test func proxyProviderTypeSwitchDropsOnlySourceOptions() throws {
    let yaml = """
    P:
      type: http
      url: https://example.invalid
      header: {X: [test]}
      path: cache
      interval: 12
      proxy: DIRECT
      payload: [\(sample)]
      extension: [a, b]
      override: {udp: false}
    """
    let updated = try SourceYAML.draft(.proxyProviders, yaml:yaml, fields:["type":"file","path":"input"])
    #expect(updated.values["path"] == "input" && updated.values["override.udp"] == "false")
    for key in ["url","interval","proxy","header","payload"] { #expect(updated.values[key] == nil) }
    #expect(try SourceYAML.parse(updated.yaml)["P"]?["extension"]?.sequence?.count == 2)
}

@Test func proxyProviderUpstreamAndOriginalProtection() throws {
    let raw = try original("proxy-providers: {\(remote)}")
    var overrides = SourceOverrides()
    try overrides.apply(.fragment(.groups,nil,"{name: Test, type: select, use: [P]}"),to:raw)
    let gone = try overrides.merge(original())
    #expect(gone.mergeBlocked && gone.mergedText.isEmpty && gone.addedCount == 1)
    #expect(try !overrides.merge(raw).mergeBlocked)
    let user = try original("proxy-groups: [{name: Test, type: select, use: [P]}]")
    var pools = SourceOverrides()
    try pools.apply(.fragment(.proxyProviders,nil,remote),to:user)
    let resolved = try pools.merge(user)
    #expect(!resolved.mergeBlocked && resolved.hasOriginalReference(to:.proxyProviders,index:0))
    #expect(throws: SourceIssue.self) { try pools.apply(.fields(.proxyProviders,0,["provider":"Q"]),to:resolved) }
    #expect(throws: SourceIssue.self) { try pools.apply(.fragment(.proxyProviders,0,remote),to:raw) }
}

@Test func suspendedGroupProtectsProxyProvider() throws {
    let raw = try original()
    var changes = SourceOverrides()
    try changes.apply(.fragment(.proxyProviders,nil,remote),to:raw)
    try changes.apply(.fragment(.groups,nil,"{name: G, type: select, use: [P]}"), to:changes.merge(raw))
    let update = try original("proxy-groups: [{name: G, type: select, proxies: [DIRECT]}]")
    let paused = try changes.merge(update)
    #expect(paused.conflicts[.groups]?.count == 1)
    #expect(throws: SourceIssue.self) { try changes.apply(.delete(.proxyProviders,[0]),to:paused) }
    try changes.apply(.fields(.proxyProviders,0,["provider":"New"]),to:paused)
    #expect(try changes.merge(update).conflicts[.groups]?.first?.values["use"] == "New")
}

@Test func proxyProviderAdditionalTargetRename() throws {
    let raw = try original()
    var changes = SourceOverrides()
    try changes.apply(.fragment(.nodes,nil,sample),to:raw)
    try changes.apply(.fragment(.proxyProviders,nil,"P: {type: http, url: https://example.invalid, proxy: A, dialer-proxy: A}"),to:changes.merge(raw))
    try changes.apply(.fields(.nodes,0,["name":"Next"]),to:changes.merge(raw))
    let result = try changes.merge(raw)
    #expect(!result.mergeBlocked)
    #expect(result[.proxyProviders][0].values["dialer-proxy"] == "Next")
    #expect(result[.proxyProviders][0].values["proxy"] == "Next")
}

@Test func proxyProviderHealthDraftAndNames() throws {
    var fields = ["type":"file", "provider":"P", "path":"p.yml", "health-check.enable":"true",
                  "health-check.url":"https://example.invalid/check", "health-check.lazy":"false"]
    let original = fields
    var draft = ProxyProviderDraft()
    draft.checkHealth(false, fields:&fields)
    let item = try SourceYAML.draft(.proxyProviders, yaml:"", fields:fields)
    #expect(item.values["health-check.enable"] == "false" && item.values["health-check.url"] == nil)
    draft.checkHealth(true, fields:&fields)
    #expect(fields == original)
    let different = try pool("P: {type: inline, payload: [\(sample), \(sample)]}", source:"proxies: [\(sample)]")
    #expect(different[.proxyProviders][0].payloadCount == 2)
    #expect(!different.mergeBlocked && different[.proxyProviders][0].providerWarning != nil)
    let upstream = try SourceOverrides().merge(try selfContainedPools())
    #expect(upstream[.proxyProviders][0].dynamicUseCount == 1)
    #expect(upstream[.proxyProviders][0].providerUseCount == 0)
}

private func selfContainedPools() throws -> SourceDocument {
    try original("proxy-providers: {\(remote)}\nproxy-groups: [{name: Dynamic, type: select, include-all: true, use: [P]}]")
}

@Test func proxyProviderLargeMixedMerge() throws {
    let rules = (0..<50_000).map { "  - DOMAIN-SUFFIX,site\($0).example,DIRECT" }.joined(separator:"\n")
    let providers = (0..<100).map { "  Remote\($0): {type: http, url: https://site\($0).invalid/}" }.joined(separator:"\n")
    let content = "proxy-providers:\n\(providers)\nrules:\n\(rules)\n  - MATCH,DIRECT"
    let start = ContinuousClock.now
    let raw = try original(content)
    let read = ContinuousClock.now
    var overrides = SourceOverrides()
    try overrides.apply(.fragment(.proxyProviders,nil,"Local: {type: inline, payload: [\(sample)]}"),to:raw)
    let first = try overrides.merge(raw)
    let saved = ContinuousClock.now
    try overrides.apply(.fields(.proxyProviders,100,["override.udp":"false"]),to:first)
    let second = try overrides.merge(raw)
    let edited = ContinuousClock.now
    print("Mixed source · parse \(start.duration(to:read)) · merge \(read.duration(to:saved)) · edit \(saved.duration(to:edited))")
    #expect(second[.rules].count == 50_001 && second[.proxyProviders].count == 101)
    #expect(second[.proxyProviders].last?.values["override.udp"] == "false")
    #expect(!second.mergeBlocked && second.text == content)
}

@Test func poolEffectiveDialerAndFilters() throws {
    let payload = "{name: Visible, type: http, server: example.invalid, port: 80, dialer-proxy: Missing}"
    for field in ["dialer-proxy: ''", "override: {override-expr: ['.name |= upcase']}"] {
        let raw = try original("proxy-providers: {P: {type: inline, \(field), payload: [\(payload)]}}")
        #expect(try SourceOverrides().merge(raw).mergeBlocked)
    }
    let excluded = """
    proxies: [\(sample)]
    proxy-providers:
      P:
        type: inline
        filter: '^A$'
        payload:
          - \(sample)
          - {name: Hidden, type: http, server: example.invalid, port: 80, dialer-proxy: A}
    """
    let doc = try SourceOverrides().merge(original(excluded))
    #expect(!doc.mergeBlocked)
    #expect(doc.usages(of: .nodes, indices: [0], deleting: true).isEmpty)
}

@Test func poolNonDialerExpressionDoesNotBypassValidation() throws {
    let invalid = "P: {type: inline, payload: [{name: N, type: http}], override: {override-expr: ['.udp = true']}}"
    #expect(throws: SourceIssue.self) { try pool(invalid) }
    let conditional = "P: {type: inline, payload: [\(sample)], override: {override-expr: ['.name |= upcase']}, dialer-proxy: Gone}"
    #expect(throws: SourceIssue.self) { try pool(conditional) }
}

@Test func poolReplacementPatternIsOneRegex() throws {
    let yaml = "P: {type: file, path: providers/a, override: {proxy-name: [{pattern: '(a`b)', target: 'x'}]}}"
    #expect(try !pool(yaml).mergeBlocked)
}

@Test func poolUpstreamCompatibleScalarTypes() throws {
    let yaml = """
    proxy-providers:
      P:
        type: http
        url: https://example.invalid
        interval: "3600"
        health-check: {enable: true, url: https://example.invalid/test, timeout: "5000"}
        override: {up: 20, down: 40}
    """
    let merged = try SourceOverrides().merge(original(yaml))
    #expect(!merged.mergeBlocked)
    #expect(merged.mergedText == yaml)
    #expect(merged[.proxyProviders][0].values["interval"] == "3600")
}

@Test func poolDuplicateSectionsCannotShadowDefinitions() throws {
    let text = "proxy-providers: {\(remote)}\nproxy-providers: {Q: {type: file, path: q}}"
    #expect(throws: Subscription.Failure.invalid) { try SubscriptionPayload(data: Data(text.utf8)).validate() }
}

@Test func poolDuplicateNamesAndInvalidBulkTypes() throws {
    #expect(throws: SourceIssue.self) { try ProxyProviderYAML.nodes("[{name: N, type: http, port: '80', server: example.invalid}]") }
    #expect(throws: SourceIssue.self) { try ProxyProviderYAML.nodes("[{name: '', type: http}]") }
    #expect(throws: SourceIssue.self) { try ProxyProviderYAML.nodes("[{name: N, type: ''}]") }
    let list = try ProxyProviderYAML.nodes("[\(sample),\(sample)]")
    #expect(list.count == 2)
}

@Test func poolNestedScalarPreservation() throws {
    let yaml = """
    - name: First
      type: unknown
      vendor:
        block: |
          line 1
          line 2
    - name: Last
      type: unknown
      vendor:
        block: |
          last line

    """
    let rows = try ProxyProviderYAML.nodes(yaml)
    let moved = ProxyProviderDraft.sequence(rows.reversed().map(\.yaml))
    let before = try SourceYAML.parse(yaml)
    let after = try SourceYAML.parse(moved)
    #expect(before[0] == after[1])
    #expect(before[1] == after[0])
}

@Test func poolPausedCopyCanBeEditedUntilRename() throws {
    let raw = try original()
    var edits = SourceOverrides()
    try edits.apply(.fragment(.proxyProviders,nil,remote),to:raw)
    let later = try original("proxy-providers: {P: {type: file, path: from-source}}")
    let doc = try edits.merge(later)
    let id = try #require(doc.conflicts[.proxyProviders]?.first?.id)
    try edits.apply(.fields(.proxyProviders,id,["interval":"60"]),to:doc)
    let after = try edits.merge(later)
    #expect(after.mergeBlocked && after.conflicts[.proxyProviders]?.first?.values["interval"] == "60")
    #expect(after[.proxyProviders][0].values["path"] == "from-source")
}

@Test func poolAmbiguityCannotBeActivatedByTurningOffDynamicUse() throws {
    var edits = SourceOverrides()
    let raw = try original()
    try edits.apply(.fragment(.proxyProviders,nil,remote),to:raw)
    try edits.apply(.fragment(.groups,nil,"{name: G, type: select, use: [P], include-all-providers: true}"), to:edits.merge(raw))
    let conflict = try edits.merge(original("proxy-providers: {\(remote)}"))
    #expect(throws: SourceIssue.self) {
        try edits.apply(.fields(.groups,0,["include-all-providers":"false"]),to:conflict)
    }
}

@Test func poolDialerDraftRestoresAndClearsIndependently() throws {
    let text = "P: {type: file, path: source, override: {dialer-proxy: DIRECT, udp: false}}"
    let original = try SourceYAML.draft(.proxyProviders,yaml:text,fields:[:])
    var fields = original.values
    var draft = ProxyProviderDraft()
    draft.clearDialer(true, fields:&fields)
    let cleared = try SourceYAML.draft(.proxyProviders,yaml:text,fields:ProxyProviderDraft.edits(fields,from:original.values))
    #expect(cleared.values["override.dialer-proxy"] == "")
    draft.clearDialer(false, fields:&fields)
    let restored = try SourceYAML.draft(.proxyProviders,yaml:text,fields:ProxyProviderDraft.edits(fields,from:original.values))
    #expect(restored.values["override.dialer-proxy"] == "DIRECT")
    #expect(restored.values["override.udp"] == "false")
    var reopened = ProxyProviderDraft()
    fields = cleared.values
    reopened.clearDialer(false,fields:&fields)
    let inherited = try SourceYAML.draft(.proxyProviders,yaml:cleared.yaml,fields:ProxyProviderDraft.edits(fields,from:cleared.values))
    #expect(inherited.values["override.dialer-proxy"] == nil)
}

@Test func poolIdentifiersAndTypedBooleans() throws {
    let vmess = "name: V, type: vmess, server: example.invalid, port: 443, cipher: auto, uuid: personal-id"
    #expect(throws: SourceIssue.self) { try pool("P: {type: inline, payload: [{\(vmess)}]}") }
    let valid = try pool("P: {type: inline, payload: [{\(vmess), alterId: 0}]}")
    #expect(!valid.mergeBlocked)
    let vless = "{name: V, type: vless, server: example.invalid, port: 443, uuid: personal-id}"
    #expect(try ProxyProviderYAML.nodes("[\(vless)]").count == 1)
    #expect(throws: SourceIssue.self) { try pool("P: {type: file, path: list, override: {udp: yes}}") }
    let raw = try original("proxy-providers: {P: {type: inline, payload: [{name: A, type: http, server: example.invalid, port: '80'}]}}")
    #expect(try !SourceOverrides().merge(raw).mergeBlocked)
}

@Test func poolFormCannotReplaceUnknownNestedStructure() throws {
    for fields in [["override.udp":"false"], ["clearDialer":"true"]] {
        #expect(throws: SourceIssue.self) {
            try SourceYAML.draft(.proxyProviders, yaml:"P: {type: file, path: list, override: [extension]}", fields:fields)
        }
    }
    let extended = "P: {type: file, path: list, override: {proxy-name: [{pattern: A, target: B, extra: keep}]}}"
    let replacement = ProxyProviderSettings.Replacement.field([.init(pattern:"A",target:"C")])
    #expect(throws: SourceIssue.self) {
        try SourceYAML.draft(.proxyProviders,yaml:extended,fields:["override.proxy-name":replacement])
    }
    let edited = try SourceYAML.draft(.proxyProviders,yaml:extended,fields:["override.udp":"true"])
    #expect(try SourceYAML.parse(edited.yaml)["P"]?["override"]?["proxy-name"]?[0]?["extra"]?.string == "keep")
}

@Test func poolAliasNamesAreMasked() throws {
    let raw = try original("""
    extra: &alias isolated-alias
    proxy-providers:
      P:
        type: inline
        payload:
          - {name: *alias, type: http, server: example.invalid, port: 80}
    """)
    #expect(raw.hidesName("isolated-alias"))
    let doc = try pool(remote.replacingOccurrences(of: "P:", with: "Added:"),source:raw.text)
    #expect(doc.hidesName("isolated-alias") && !doc.mergedPreview.contains("isolated-alias"))
}

@Test func implicitGroupCollisionKeepsPoolEditableUntilRecovery() throws {
    let base = try original()
    var changes = SourceOverrides()
    try changes.apply(.fragment(.proxyProviders, nil, remote), to: base)
    let update = try original("proxy-groups: [{name: P, type: select, proxies: [DIRECT]}]")
    let blocked = try changes.merge(update)
    let row = try #require(blocked.conflicts[.proxyProviders]?.first)
    try changes.apply(.fields(.proxyProviders, row.id, ["interval":"3600"]), to: blocked)
    let paused = try changes.merge(update)
    #expect(paused.conflicts[.proxyProviders]?.first?.values["interval"] == "3600")
    let recovered = try changes.merge(base)
    #expect(recovered[.proxyProviders].first?.values["interval"] == "3600")
    #expect(!recovered.mergeBlocked)
}

@Test func quotedIntervalDoesNotTruncateFollowingFormFields() throws {
    let yaml = "P: {interval: '3600', type: http, url: https://example.invalid, override: {udp: false}}"
    let form = try SourceYAML.draft(.proxyProviders, yaml: yaml, fields: [:])
    #expect(form.providerIssue != nil)
    #expect(form.values["override.udp"] == "false" && form.type == "http")
    let copy = try SourceYAML.draft(.proxyProviders, yaml: yaml, fields: ["provider":"Q", "interval":"3600"])
    #expect(copy.providerIssue == nil)
    #expect(copy.values["override.udp"] == "false")
}
