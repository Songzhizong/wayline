import Foundation
import Testing
import WaylineDomain
import WaylineApplication
@testable import WaylinePersistence

private func snapshot(_ text: String = "rules: ['MATCH,DIRECT']", indexed: Bool = true) throws -> SourceDocument {
    try SourceYAML.document(text, id: UUID(), version: UUID(), indexReferences: indexed, retainRules: true)
}

@Test func pausedResourcesCanBeEditedWithoutRebinding() throws {
    let base = try snapshot()
    for (kind, fragment, upstream, field, value) in [
        (ResourceKind.nodes, "{name: X, type: http, server: n.invalid, port: 80}", "proxy-groups: [{name: X, type: select, proxies: [DIRECT]}]", "port","8080"),
        (.groups, "{name: X, type: select, proxies: [DIRECT]}", "proxies: [{name: X, type: http}]", "hidden","true"),
        (.ruleProviders, "X: {type: file, path: old, behavior: domain}", "rule-providers: {X: {type: file, path: other, behavior: domain}}", "path","new")
    ] {
        var overrides = SourceOverrides()
        try overrides.apply(.fragment(kind,nil,fragment),to:base)
        let update = try snapshot(upstream)
        let conflict = try overrides.merge(update)
        let paused = try #require(conflict.conflicts[kind]?.first)
        try overrides.apply(.fields(kind,paused.id,[field:value]),to:conflict)
        #expect(try overrides.merge(update).conflicts[kind]?.first?.values[field] == value)
        #expect(try overrides.merge(base)[kind].first?.values[field] == value)
    }
}

@Test func downloadProxyCannotBindToSuspendedGroupAndNewNode() throws {
    var overrides = SourceOverrides()
    try overrides.apply(.fragment(.groups,nil,"{name: X, type: select, proxies: [DIRECT]}"),to:snapshot())
    let conflict = try overrides.merge(snapshot("proxies: [{name: X, type: http}]"))
    let ruleSet = "R: {type: http, behavior: domain, url: https://example.invalid/list, proxy: X}"
    #expect(throws: SourceIssue.self) { try overrides.apply(.fragment(.ruleProviders,nil,ruleSet),to:conflict) }
}

@Test func sensitiveNamesAndRemovedRulesStayHiddenWithoutRawIndex() async throws {
    let text = """
    private: &pw syntheticAlias
    proxies: [{name: *pw, type: http}, {name: 'token=demo', type: http}]
    proxy-groups: [{name: 'Bearer example', type: select, proxies: ['password=absent']}]
    rule-providers: {'token=set': {type: file, path: list, behavior: domain}}
    rules: ['MATCH,syntheticAlias','MATCH,token=demo']
    """
    var overrides = SourceOverrides()
    let doc = try snapshot(text)
    for kind in [ResourceKind.nodes,.groups,.ruleProviders,.rules] {
        #expect(doc[kind].allSatisfy { $0.title == "••••" })
        let result = try await SourceListing.make(doc,kind:kind,scope:.all,type:"",query:"token=")
        #expect(result.rows.isEmpty)
    }
    try overrides.apply(.delete(.rules,[0,1]),to:doc)
    let merged = try overrides.merge(snapshot(text,indexed:false))
    #expect(merged.removed[.rules]?.allSatisfy { $0.title == "••••" } == true)
    #expect(!merged.notices.joined().contains("absent"))
}

@Test func ambiguousResourceMappingsAreRejectedBeforeMerging() throws {
    for text in [
        "rules: ['MATCH,DIRECT']\nrules: ['MATCH,REJECT']",
        "proxies: [{name: A, name: B, type: http}]",
        "proxy-groups: [{name: G, type: select, proxies: [DIRECT], proxies: [REJECT]}]",
        "rule-providers: {R: {type: file, behavior: domain, path: a, path: b}}"
    ] {
        #expect(throws: (any Error).self) { try snapshot(text) }
        #expect(throws: (any Error).self) { try SubscriptionPayload(data: Data(text.utf8)).validate() }
    }
}

@Test func sourceTitlesRejectEncodedAndUnlabelledCredentials() throws {
    let address = try #require(subscriptionURL("https://example.invalid/sub?syntheticBareKey&key=mock%2Bencoded"))
    for value in ["syntheticBareKey","mock%2Bencoded","mock+encoded","Authorization: Basic dummy","token=synthetic","Cookie: dummy"] {
        #expect(!safeSourceName(value,address:address))
    }
    #expect(safeSourceName("Example Feed",address:address))
}

@Test func cachedRuleMustLoseOldSummaryAndRecheckTargets() throws {
    let text = "proxies: [{name: X, type: http}]\nrules: ['MATCH,X']"
    let raw = try snapshot(text)
    var changes = SourceOverrides()
    try changes.apply(.delete(.nodes,[0]),to:snapshot("proxies: [{name: X, type: http}]"))
    let blocked = try changes.merge(raw)
    #expect(blocked.mergeBlocked && blocked[.rules][0].ruleIssue != nil)
    try changes.apply(.restore(.nodes,[0]),to:blocked)
    #expect(try !changes.merge(raw).mergeBlocked)
}

@Test func removedAliasRemainsPrivateWhenUpstreamDropsItsAnchor() throws {
    let raw = try snapshot("private: &credential syntheticAlias\nproxies: [{name: *credential, type: http}]\nrules: ['MATCH,syntheticAlias']")
    var changes = SourceOverrides()
    try changes.apply(.delete(.rules,[0]),to:raw)
    try changes.apply(.delete(.nodes,[0]),to:changes.merge(raw))
    var decoded = try JSONDecoder().decode(SourceOverrides.self, from: JSONEncoder().encode(changes))
    let updated = try snapshot()
    let missing = try decoded.merge(updated)
    for kind in [ResourceKind.nodes,.rules] {
        #expect(missing.removed[kind]?.first?.title == "••••")
        try decoded.apply(.restore(kind,[0]),to:missing)
    }
    #expect(decoded.isEmpty)
}

@Test func simultaneousCollisionsKeepFiveResourceKindsSeparate() throws {
    var edits = SourceOverrides()
    let base = try snapshot()
    let additions: [SourceChange] = [
        .fragment(.nodes,nil,"{name: A, type: http, server: local.invalid, port: 80}"),
        .fragment(.proxyProviders,nil,"A: {type: http, url: https://example.invalid/p, proxy: A}"),
        .fragment(.groups,nil,"{name: G, type: select, proxies: [A], use: [A]}"),
        .fragment(.ruleProviders,nil,"A: {type: http, behavior: domain, url: https://example.invalid/r, proxy: G}"),
        .rule(nil,"RULE-SET,A,G",append:false)
    ]
    for addition in additions { try edits.apply(addition,to:edits.merge(base)) }
    let upstream = try snapshot("""
    proxies: [{name: A, type: http, server: upstream.invalid, port: 80}]
    proxy-providers: {A: {type: file, path: upstream-pool}}
    proxy-groups: [{name: G, type: select, proxies: [A], use: [A]}]
    rule-providers: {A: {type: file, path: upstream-rules, behavior: domain}}
    rules: ['RULE-SET,A,G']
    """)
    let renames: [(ResourceKind,String)] = [(.nodes,"Exit"),(.groups,"Select"),(.proxyProviders,"Pool"),(.ruleProviders,"Set")]
    for (kind,name) in renames {
        let current = try edits.merge(upstream)
        let paused = try #require(current.conflicts[kind]?.first)
        #expect(throws: SourceIssue.self) { try edits.apply(.delete(kind,[paused.id]),to:current) }
        try edits.apply(.fields(kind,paused.id,[kind.isProvider ? "provider" : "name": name]),to:current)
    }
    let repaired = try edits.merge(upstream)
    #expect(!repaired.mergeBlocked && repaired.text == upstream.text)
    #expect(repaired[.rules].map(\.yaml) == ["RULE-SET,Set,Select","RULE-SET,A,G"])
    #expect(repaired[.groups].map { $0.values["use"] } == ["A","Pool"])
    #expect(repaired[.groups].map { $0.values["proxies"] } == ["A","Exit"])
    #expect(repaired[.proxyProviders].last?.values["proxy"] == "Exit")
    #expect(repaired[.ruleProviders].last?.values["proxy"] == "Select")
}

@Test func sourceNodeSearchUsesOnlyDisplayedEndpoints() async throws {
    let document = try snapshot("""
    proxies:
      - {name: A, type: http, server: login.example.org, port: 8443}
      - {name: B, type: http, server: 'user@hidden.example.org', port: 8080}
    """)
    #expect(document.displayServer(document[.nodes][0]) == "login.example.org")
    #expect(document.displayServer(document[.nodes][1]) == "••••")
    for query in ["LOGIN.example", "8443", "hidden.example"] {
        let result = try await SourceListing.make(document, kind: .nodes, scope: .all, type: "", query: query)
        #expect(result.rows.map(\.title) == (query == "hidden.example" ? [] : ["A"]))
    }
}
