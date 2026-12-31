import Foundation
import Testing
import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI
@testable import WaylineBridgeMihomo
@testable import WaylinePersistence
import Yams

private let pair = """
proxy-providers:
  Z:
    type: inline
    filter: '^raw'
    exclude-type: socks5
    dialer-proxy: Obsolete
    override: {dialer-proxy: "", proxy-name: [{pattern: '^raw', target: ''}], additional-prefix: 'N-'}
    payload:
      - {name: rawB1, type: http, server: 127.0.0.1, port: 81}
      - {name: rawA1, type: http, server: 127.0.0.1, port: 82}
      - {name: rawA3, type: socks5, server: 127.0.0.1, port: 84}
      - {name: ignored, type: http, server: 127.0.0.1, port: 85}
  A:
    type: inline
    payload:
      - {name: N-B2, type: http, server: 127.0.0.1, port: 86}
      - {name: N-A2, type: http, server: 127.0.0.1, port: 87}
"""

private func poolOutput(_ doc: SourceDocument) throws -> Node {
    let output = try MihomoCompiler.compile(compilationInput(doc))
    return try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
}

// Compare with TestServiceProviderNativeOrdering in WaylineCore.
@Test func providerIntegrationGlobalOrder() throws {
    for (options, ports, selected) in [
        ("use: [Z,A], filter: '^N-A\u{60}^N-B', default-selected: N-A2", [82,87,81,86], 87),
        ("include-all-providers: true", [86,87,81,82], 86),
        ("use: [A,Z], filter: '^N-B\u{60}^N-A'", [86,81,87,82], 86),
        ("use: [Z,A], exclude-filter: '1$', filter: '^N-B'", [86], 86)
    ] {
        let doc = try compilationDocument(pair + "\nproxy-groups: [{name: Both, type: select, \(options)}]")
        let catalog = ConfigurationCatalog(doc, label: "A")
        let preview = try #require(catalog.preview(in: [catalog], personal: nil).groups.first)
        #expect(preview.pendingProviders && preview.currentID == nil)
        let yaml = try poolOutput(doc)
        let group = try #require(yaml["proxy-groups"]?[0])
        let use = try #require(group["use"]?.array(of: String.self))
        let providers = try #require(yaml["proxy-providers"])
        #expect(providers.mapping?.count == use.count)
        let nodes = use.flatMap { Array(providers[$0]?["payload"]?.sequence ?? []) }
        let ordered: [Node]
        if let manifest = group["filter"]?.string {
            let parts = manifest.split { $0 == "|" || $0 == "\u{60}" }
            ordered = try parts.map { literal in
                try #require(nodes.first { "^" + ($0["name"]?.string ?? "") + "$" == literal })
            }
        } else { ordered = nodes }
        #expect(ordered.count == nodes.count)
        #expect(ordered.compactMap { $0["port"]?.int } == ports)
        #expect(nodes.allSatisfy { $0["dialer-proxy"] == nil })
        #expect(nodes.first { $0["name"]?.string == group["default-selected"]?.string }?["port"]?.int == selected)
    }
}

@Test func providerIntegrationHealthIsolation() throws {
    let doc = try compilationDocument(pair + """

    proxy-groups:
      - {name: One, type: url-test, use: [A], expected-status: 204, url: https://example.org/test, interval: 60}
      - {name: Two, type: url-test, use: [A], expected-status: 403, url: https://example.org/test, interval: 61}
    rules: ['MATCH,One']
    """)
    let yaml = try poolOutput(doc)
    let groups = try #require(yaml["proxy-groups"]?.sequence)
    let use = groups.compactMap { $0["use"]?[0]?.string }
    #expect(Set(use).count == 2)
    #expect(yaml["proxy-providers"]?.mapping?.count == 2)
    #expect(Set(use.compactMap { yaml["proxy-providers"]?[$0]?["payload"]?[0]?["name"]?.string }).count == 2)
}

@Test func providerIntegrationMixedAndMissingDefault() throws {
    let base = pair + "\nproxies: [{name: Local, type: http, server: 127.0.0.1, port: 8080}]"
    let group = "\nproxy-groups: [{name: Mixed, type: select, proxies: [Local], use: [Z,A], "
    let mixed = try compilationDocument(base + group + "filter: '^N-A\u{60}^N-B'}]")
    #expect(throws: CompilationDiagnostic.self) { _ = try poolOutput(mixed) }
    for filter in ["", ", filter: '^Local\u{60}^N'", ", filter: '^none'"] {
        let doc = try compilationDocument(base + group + "default-selected: Gone\(filter)}]")
        let yaml = try poolOutput(doc)
        #expect(yaml["proxy-groups"]?[0]?["default-selected"]?.string == yaml["proxies"]?[0]?["name"]?.string)
    }
}

@Test func providerIntegrationLimitsAndEmptyGroup() throws {
    let oversized = String(repeating: "a\u{60}", count: 2049)
    #expect(GroupSettings.matches(oversized, "a") == nil)
    #expect(GroupSettings.ordered(["a"], by: oversized, name: { $0 }) == nil)
    #expect(NameExpression("a")?.replacing(String(repeating: "a", count: 3000), with: "xx") == nil)
    for suffix in ["", ", empty-fallback: DIRECT"] {
        let doc = try compilationDocument(pair + "\nproxy-groups: [{name: Empty, type: select, use: [A], filter: '^none'\(suffix)}]")
        let yaml = try poolOutput(doc)
        #expect(yaml["proxy-groups"]?[0]?["default-selected"] == nil)
        #expect(yaml["proxy-groups"]?[0]?["empty-fallback"]?.string == (suffix.isEmpty ? nil : "DIRECT"))
        #expect(yaml["proxy-providers"] == nil)
    }
}

@Test func providerIntegrationVersionedOriginsAndPins() throws {
    let source = UUID()
    func revision(_ prefix: String, _ payload: String, local: String) throws -> SourceDocument {
        let text = """
        proxies: [{name: \(local), type: http, server: 127.0.0.1, port: 88}]
        proxy-providers:
          First: {type: inline, override: {additional-prefix: '\(prefix)'}, payload: [\(payload)]}
          Second: {type: inline, payload: [{name: A, type: http, server: 127.0.0.1, port: 83}]}
        proxy-groups: [{name: Main, type: select, proxies: [\(local)], use: [First,Second]}]
        """
        return try SourceOverrides().merge(SourceYAML.document(text, id: source, version: UUID()))
    }
    let a = "{name: A, type: http, server: 127.0.0.1, port: 81}"
    let b = "{name: B, type: http, server: 127.0.0.1, port: 82}"
    let before = try revision("", "\(a),\(b),\(a)", local: "Local")
    let after = try revision("New-", "\(b),\(a)", local: "NewLocal")
    let first = try compilationInput(before)
    let last = try compilationInput(after)
    let old = try MihomoCompiler.compile(first)
    let new = try MihomoCompiler.compile(last)
    #expect(old.names.poolMembers.count == 3)
    #expect(old.names.poolMembers == new.names.poolMembers)
    #expect(Set(old.names.poolMembers.values.map(\.pool)).count == 2)
    #expect(old.names.poolMembers.values.allSatisfy { $0.source == source && $0.group == first.configuration.fallback })
    #expect(old.revision.sources[source]?.version != new.revision.sources[source]?.version)
    #expect(old.revision.contentDigest != new.revision.contentDigest)
    #expect(throws: SourceIssue.stale) { try first.configuration.resources(in: after) }
    let group = ConfigurationCatalog.identity(before, before[.groups][0], .groups)
    let local = ConfigurationCatalog.identity(before, before[.nodes][0], .nodes)
    let replacement = try combine(after, selections: [group: local])
    #expect(replacement.removedChoices == [group: local])
    #expect(replacement.selections["group:" + group] == ConfigurationCatalog.identity(after, after[.nodes][0], .nodes))

    let name = try #require(old.names.poolTitles.first { $0.value == "B" }?.key)
    let saved = try #require(old.names.reverse[name]?.first)
    let deleted = try revision("", a, local: "Local")
    let reset = try MihomoCompiler.compile(compilationInput(deleted, selections: [group: saved]))
    #expect(reset.names.removedChoices == [group: saved])
    #expect(reset.yaml == (try MihomoCompiler.compile(compilationInput(deleted))).yaml)

    let preferred = try SourceOverrides().merge(SourceYAML.document("""
    proxies: [{name: Local, type: http, server: 127.0.0.1, port: 88}]
    proxy-providers: {First: {type: inline, payload: [\(a)]}}
    proxy-groups: [{name: Main, type: select, proxies: [DIRECT, Local], use: [First], default-selected: Local}]
    """, id: source, version: UUID()))
    let restored = try MihomoCompiler.compile(compilationInput(preferred, selections: [group: saved]))
    #expect(restored.names.removedChoices == [group: saved])
    #expect(restored.yaml == (try MihomoCompiler.compile(compilationInput(preferred))).yaml)

    let conflict = try revision("", "\(a),\(a.replacingOccurrences(of: "81", with: "89"))", local: "Local")
    #expect(throws: CompilationDiagnostic.self) { _ = try poolOutput(conflict) }
}

@Test(arguments: ["inline", "file", "fallback", "http"])
func providerIntegrationCrossSourceNamesAndDependencies(kind: String) throws {
    let external = kind != "inline"
    func makeSource(_ port: Int) throws -> SourceDocument {
        let member = "name: Same, type: http, server: 127.0.0.1, port: 80"
        let definition = switch kind {
        case "http": "type: http, url: 'https://example.org/pool', proxy: Relay, dialer-proxy: DIRECT"
        case "file": "type: file, path: pool.yaml, override: {dialer-proxy: Relay}"
        case "fallback": "type: file, path: pool.yaml, payload: [{\(member), dialer-proxy: Relay}]"
        default: "type: inline, payload: [{\(member)}], override: {dialer-proxy: Relay}"
        }
        var source = try compilationDocument("""
        proxies: [{name: Relay, type: http, server: 127.0.0.1, port: \(port)}]
        proxy-providers:
          Pool: {\(definition)}
        """)
        if external { source.providerDirectory = "/tmp/\(source.id)" }
        return source
    }
    let sources = try [makeSource(81), makeSource(82)]
    var links = ConfigurationLinks()
    for doc in sources {
        links.defaults.providers[doc.id] = [ConfigurationCatalog.identity(doc, doc[.proxyProviders][0], .proxyProviders)]
    }
    var options = MemberSettings(type: "select")
    options.followDefaults = true
    links.groups["Main"] = options
    let doc = try compilationDocument("proxy-groups: [{name: Main, type: select}]", links: links)
    let output = try MihomoCompiler.compile(compilationInput(doc, others: sources))
    let yaml = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
    let pools = try #require(yaml["proxy-providers"]?.mapping)
    #expect(pools.count == 2)
    if external {
        let group = ConfigurationCatalog.identity(doc, doc[.groups][0], .groups)
        let id = "wl_pick_" + String(repeating: "a", count: 64) + "." + (try #require(pools.first?.key.string))
        var pinned = try MihomoCompiler.compile(compilationInput(doc, others: sources, selections: [group: id]))
        let name = try pinned.names.resolve("group:" + group)
        #expect(try pinned.retire([name: id]) == [group: id])
        #expect(pinned.yaml == output.yaml)
        #expect(pinned.revision.contentDigest == output.revision.contentDigest)
        for owner in sources {
            let id = ConfigurationCatalog.identity(owner, owner[.proxyProviders][0], .proxyProviders)
            let relay = ConfigurationCatalog.identity(owner, owner[.nodes][0], .nodes)
            let name = try output.names.resolve(id)
            let pool = try #require(yaml["proxy-providers"]?[YAML.string(name)])
            let target = try output.names.resolve(relay)
            if kind == "http" {
                #expect(pool["proxy"]?.string == target)
                #expect(pool["dialer-proxy"]?.string == "DIRECT")
            } else if kind == "fallback" {
                #expect(pool["payload"]?[0]?["dialer-proxy"]?.string == target)
                #expect(pool["dialer-proxy"] == nil)
            } else {
                #expect(pool["dialer-proxy"]?.string == target)
                #expect(pool["override"]?["dialer-proxy"]?.string == target)
            }
        }
    }
    for (_, pool) in pools where !external {
        let node = try #require(pool["payload"]?[0])
        let name = try #require(node["name"]?.string)
        let origin = try #require(output.names.poolMembers[name])
        let owner = try #require(sources.first { $0.id == origin.source })
        let relay = ConfigurationCatalog.identity(owner, owner[.nodes][0], .nodes)
        #expect(try output.names.resolve(relay) == node["dialer-proxy"]?.string)
    }
    #expect(throws: ConfigurationComposer.Issue.self) {
        try combine(doc, others: [ConfigurationCatalog(sources[0], label: "A")])
    }
}

@Test(arguments: RuleChoices.builtins)
func providerBuiltinDownloadExit(_ exit: String) throws {
    var doc = try compilationDocument("""
    proxy-providers:
      Pool: {type: http, url: 'http://localhost/feed', proxy: \(exit)}
    proxy-groups: [{name: Main, type: select, use: [Pool]}]
    rules: ['MATCH,Main']
    """)
    doc.providerDirectory = "/tmp/\(doc.id)"
    let output = try poolOutput(doc)
    let ref = try #require(output["proxy-groups"]?[0]?["use"]?[0]?.string)
    #expect(output["proxy-providers"]?[ref]?["proxy"]?.string == exit)
}

@Test func providerIntegrationFullConfiguration() async throws {
    let yaml = """
    common: &http
      type: http
      interval: 3600
      health-check: {enable: false, tolerance: 50}
    proxy-providers:
      Remote:
        <<: *http
        url: https://cdn.example.org/pool
        override: {additional-prefix: 'N-', client-fingerprint: chrome}
    proxy-groups:
      - {name: Main, type: select, include-all: true, filter: '^N-'}
    rules: ['MATCH,Main']
    """
    for local in [true, false] {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var source = try compilationDocument(yaml)
        source.local = local
        let plan = try combine(source)
        let staged = try RuntimeProviders.stage(source, plan: plan, root: root)
        let output = try poolOutput(staged)
        let ref = try #require(output["proxy-groups"]?[0]?["use"]?[0]?.string)
        #expect(output["proxy-providers"]?[ref]?["url"]?.string == "https://cdn.example.org/pool")
        #expect(output["proxy-providers"]?[ref]?["interval"]?.int == 3600)
        #expect(output["proxy-providers"]?[ref]?["health-check"]?["tolerance"]?.int == 50)
        #expect(output["proxy-providers"]?[ref]?["override"]?["client-fingerprint"]?.string == "chrome")
        #expect(output["proxy-groups"]?[0]?["filter"]?.string == "^N-")
        #expect(output["proxy-groups"]?[0]?["empty-fallback"] == nil)
        #expect(try combine(source, mode: .direct).pools.isEmpty)
        #expect(source.text == staged.text)
    }
}

@Test func providerOriginalAndAddedShareSourceCache() async throws {
    let raw = try SourceYAML.document("""
    proxy-providers:
      Original: {type: http, url: 'http://localhost:8181/first'}
    proxy-groups: [{name: Main, type: select, include-all: true}]
    rules: ['MATCH,Main']
    """, id: UUID(), version: UUID())
    var changes = SourceOverrides()
    try changes.apply(.fragment(.proxyProviders, nil, "Added: {type: http, url: 'http://localhost:8181/second'}"), to: raw)
    let doc = try changes.merge(raw)
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let staged = try RuntimeProviders.stage(doc, plan: combine(doc), root: root)
    let output = try poolOutput(staged)
    let pools = try #require(output["proxy-providers"]?.mapping)
    #expect(pools.count == 2)
    for (_, pool) in pools {
        #expect(pool["wayline-directory"]?.string == staged.providerDirectory.map { $0 + "/ProviderCache" })
    }
}

@Test func providerIntegrationGroupModesAreIndependentOfDisplayLanguage() throws {
    let expected: [ProxyGroup.Mode] = [.select, .automatic, .fallback, .balance]
    let entries = GroupSettings.types.map { "{name: G-\($0), type: \($0), proxies: [Node]}" }
    let node = "{name: Node, type: http, server: 127.0.0.1, port: 80}"
    let doc = try compilationDocument("proxies: [\(node)]\nproxy-groups: [\(entries.joined(separator: ","))]")
    let catalog = ConfigurationCatalog(doc, label: "A")
    #expect(catalog.preview(in: [catalog], personal: nil).groups.map(\.mode) == expected)
    var library = PersonalLibrary()
    library.servers = [.init(yaml: node)]
    library.groups = entries.map { .init(yaml: $0) }
    let personal = try PersonalCatalog(library, document: PersonalEditor.document(library))
    #expect(personal.groups.map(\.mode) == expected)
    #expect(ProxyGroup.Mode(mihomoType: "unknown") == nil)
}

@Test func providerIntegrationRawTypesAndInterruptedFilters() async throws {
    let byAdapter = GroupSettings.Filter(["exclude-type": "Shadowsocks|Http"])
    #expect(byAdapter.accepts("A", type: "ss") == true)
    #expect(byAdapter.accepts("A", type: "ss", group: true) == false)
    #expect(byAdapter.accepts("B", type: "http") == false)
    #expect(GroupSettings.Filter(["exclude-filter": "("]).accepts("A", type: "http") == nil)
    #expect(GroupSettings.matches("^X", String(repeating: "x", count: 4097)) == nil)
    // Exhausting the progress budget is indeterminate, not a negative match.
    #expect(GroupSettings.matches("^(a+)+$", String(repeating: "a", count: 40) + "!") == nil)
    let canceled = await Task.detached {
        withUnsafeCurrentTask { $0?.cancel() }
        return GroupSettings.Filter(["filter": "^X"]).accepts("A", type: "http", group: true)
    }.value
    #expect(canceled == nil)
}

@Test func providerIntegrationManualAliasKeepsIdentityInMixedGroup() throws {
    let other = try compilationDocument("proxies: [{name: Original, type: http, server: 127.0.0.1, port: 88}]")
    let alias = PersonalLibrary.Link(source: other.id, original: "Original", name: "Preferred")
    let token = PersonalLibrary.key(alias.id)
    var library = PersonalLibrary()
    library.links = [alias]
    var links = ConfigurationLinks()
    var options = MemberSettings(type: "select")
    options.additions = [token]
    links.groups["Main"] = options
    let doc = try compilationDocument(pair + """

    proxy-groups: [{name: Main, type: select, use: [A], filter: '^Preferred\u{60}^N-'}]
    """, links: links)
    let output = try MihomoCompiler.compile(compilationInput(doc, others: [other], library: library))
    let runtime = try output.names.resolve(token)
    #expect(try output.names.resolve(ConfigurationCatalog.identity(other, other[.nodes][0], .nodes)) == runtime)
    #expect(output.pins.values.first == runtime)
}

@Test func explicitGroupKeepsPriorityAndExcludesNestedAdapters() throws {
    for options in ["proxies: [Local, DIRECT], filter: '^DIRECT$\u{60}^Local$'",
                    "proxies: [Child, Local], exclude-type: Selector"] {
        let doc = try compilationDocument("""
        proxies: [{name: Local, type: http, server: 127.0.0.1, port: 8080}]
        proxy-groups:
          - {name: Parent, type: select, \(options)}
          - {name: Child, type: select, proxies: [DIRECT]}
        rules: ['MATCH,Parent']
        """)
        let catalog = ConfigurationCatalog(doc, label: "A")
        let preview = try #require(catalog.preview(in: [catalog], personal: nil).groups.first)
        #expect(preview.currentID == catalog.nodes.first?.id)
        let output = try MihomoCompiler.compile(compilationInput(doc))
        let name = try output.names.resolve("group:" + preview.id)
        let expected = try output.names.resolve(try #require(catalog.nodes.first).id)
        let yaml = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
        let parent = try #require(yaml["proxy-groups"]?.sequence?.first { $0["name"]?.string == name })
        #expect(parent["default-selected"]?.string == expected)
        #expect(parent["proxies"]?.array(of: String.self) == (options.contains("Child") ? [expected] : [expected, "DIRECT"]))
    }
}

@Test func personalGroupAppliesExclusionsToAllExplicitMembers() throws {
    var library = PersonalLibrary()
    library.servers = [.init(yaml: "{name: Local, type: http, server: 127.0.0.1, port: 8080}")]
    library.groups = [
        .init(yaml: "{name: Child, type: select, proxies: [DIRECT]}"),
        .init(yaml: "{name: Parent, type: select, proxies: [DIRECT, Child, REJECT, Local], exclude-type: 'Direct|Selector', exclude-filter: '^REJECT$'}")
    ]
    let catalog = try PersonalCatalog(library, document: PersonalEditor.document(library))
    let parent = try #require(catalog.groups.last)
    #expect(parent.members.map(\.name) == ["Local"])
    #expect(parent.currentID == catalog.servers.first?.id)
}

@Test func ambiguousRenameCannotSelectDirectInsteadOfProvider() throws {
    let cases = ["N-${1}", "$&", "$$", "$2", "$10", #"\$1"#].map { ("^raw(.*)$", $0) }
    for (pattern, target) in cases + [("^(?<prefix>raw)(.*)$", "N-$1")] {
        let doc = try compilationDocument("""
        proxy-providers:
          A:
            type: inline
            override: {proxy-name: [{pattern: '\(pattern)', target: '\(target)'}]}
            payload: [{name: rawLocal, type: http, server: 127.0.0.1, port: 8080}]
        proxy-groups: [{name: Parent, type: select, proxies: [DIRECT], use: [A], default-selected: N-Local}]
        rules: ['MATCH,Parent']
        """)
        #expect(throws: CompilationDiagnostic.self) { _ = try poolOutput(doc) }
    }
}

@Test func providerIntegrationDuplicateBeforeExclusion() throws {
    for (order, type, selected) in [("P,Q", "direct", "socks5"), ("Q,P", "direct", "direct"), ("P,Q", "http", "socks5")] {
        let doc = try compilationDocument("""
        proxy-providers:
          P: {type: inline, payload: [{name: Alpha, type: http, server: 127.0.0.1, port: 81}, {name: Beta, type: socks5, server: 127.0.0.1, port: 82}]}
          Q: {type: inline, payload: [{name: Alpha, type: \(type), server: 127.0.0.1, port: 83}]}
        proxy-groups: [{name: Both, type: select, use: [\(order)], filter: '^A\u{60}^B', exclude-type: Http, default-selected: Alpha}]
        """)
        let yaml = try poolOutput(doc)
        let group = try #require(yaml["proxy-groups"]?[0])
        let members = try #require(yaml["proxy-providers"]?.mapping).flatMap { Array($0.value["payload"]?.sequence ?? []) }
        #expect(members.first { $0["name"]?.string == group["default-selected"]?.string }?["type"]?.string == selected)
    }
}

@Test func providerIntegrationExpressionDialects() throws {
    for (pattern, title) in [(#"^(?<x>A)(B)\1$"#, "ABB"), ("(?i)^strasse$", "Straße"),
                             (#"^\w$"#, "Ⅳ"), (#"^\W$"#, "Ⅳ")] {
        let doc = try compilationDocument("""
        proxy-providers:
          Pool:
            type: inline
            override: {proxy-name: [{pattern: '\(pattern)', target: 'Preferred'}]}
            payload: [{name: \(title), type: http, server: 127.0.0.1, port: 81}]
        proxy-groups: [{name: Main, type: select, proxies: [DIRECT], use: [Pool], default-selected: Preferred}]
        """)
        #expect(throws: CompilationDiagnostic.self) { _ = try poolOutput(doc) }
        #expect(GroupSettings.Filter(["exclude-filter": pattern]).accepts(title, type: "http", group: true) == nil)
    }
}

@Test func providerIntegrationInheritedHealthOrderAndCount() throws {
    func pool(_ index: Int) -> String {
        let nodes = (0..<24).map { "{name: N\($0)-\(index), type: http, server: 127.0.0.1, port: \(8080 + index)}" }
        return "  P\(index): {type: inline, health-check: {enable: true, url: https://example.org/\(index), expected-status: \(index == 1 ? 204 : 403)}, payload: [\(nodes.joined(separator: ","))]}"
    }
    let pattern = (0..<24).map { "^N\($0)-" }.joined(separator: "\u{60}")
    let doc = try compilationDocument("""
    proxy-providers:
    \(pool(1))
    \(pool(2))
    proxy-groups: [{name: Both, type: url-test, use: [P1,P2], filter: '^N0-2$\u{60}\(pattern)'}]
    """)
    let yaml = try poolOutput(doc)
    let group = try #require(yaml["proxy-groups"]?[0])
    let use = try #require(group["use"]?.array(of: String.self))
    #expect(use.count == 2)
    #expect(group["url"] == nil)
    #expect(yaml["proxy-providers"]?[use[0]]?["health-check"]?["url"]?.string == "https://example.org/1")
    #expect(yaml["proxy-providers"]?[use[0]]?["health-check"]?["expected-status"]?.int == 204)
}

@Test func providerIntegrationExcludedCompatibleMemberStillShadowsDuplicate() throws {
    let doc = try compilationDocument("""
    proxies: [{name: Alpha, type: http, server: 127.0.0.1, port: 81}]
    proxy-providers:
      Pool: {type: inline, payload: [{name: Alpha, type: direct}, {name: Beta, type: socks5, server: 127.0.0.1, port: 82}]}
    proxy-groups: [{name: Main, type: select, proxies: [Alpha], use: [Pool], filter: '^A\u{60}^B', exclude-type: Http}]
    """)
    let yaml = try poolOutput(doc)
    let pool = try #require(yaml["proxy-providers"]?.mapping?.first?.value)
    #expect(pool["payload"]?.sequence?.count == 1)
    #expect(pool["payload"]?[0]?["port"]?.int == 82)
    #expect(pool["payload"]?[0]?["name"]?.string == yaml["proxy-groups"]?[0]?["default-selected"]?.string)
}

@Test func providerIntegrationRetainsFilteredHealthTargets() throws {
    for (filter, selected) in [("^none", "REJECT"), ("^A", "DIRECT")] {
        let doc = try compilationDocument("""
        proxy-providers:
          Pool:
            type: inline
            health-check: {enable: true, url: https://example.org/first}
            payload: [{name: Alpha, type: http, server: 127.0.0.1, port: 81}, {name: Beta, type: direct}]
        proxy-groups: [{name: Main, type: select, use: [Pool], filter: '\(filter)', exclude-filter: '^Alpha', empty-fallback: \(selected)}]
        """)
        let yaml = try poolOutput(doc)
        let group = try #require(yaml["proxy-groups"]?[0])
        let pool = try #require(yaml["proxy-providers"]?.mapping?.first?.value)
        #expect(pool["payload"]?.sequence?.count == 2)
        #expect(group["default-selected"] == nil)
        #expect(group["empty-fallback"]?.string == selected)
        #expect(group["proxies"] == nil)
        if filter == "^none" {
            #expect(group["filter"]?.string == "^$")
        } else {
            #expect(group["filter"]?.string == group["exclude-filter"]?.string)
        }
    }
}

@Test func providerIntegrationPortablePatterns() throws {
    let label = "🇨🇳 示例节点 01"
    #expect(GroupSettings.matches(#"(?i)示例节点\s+\d+$"#, label) == true)
    #expect(GroupSettings.matches(#"(?i)^node-\d+$"#, "NODE-12") == true)
    #expect(GroupSettings.matches(#"^\w+\s+\d+$"#, "示例节点 02") == true)
    #expect(GroupSettings.matches(#"^A\Q.\E$"#, "A.") == nil)
    #expect(GroupSettings.matches(#"^(?<x>A)(B)\1$"#, "ABB") == nil)
    #expect(NameExpression("^raw(.*)$")?.replacing("raw示例", with: "N-$1") == "N-示例")
}

@Test func providerIntegrationPrivateUseWordSemantics() throws {
    let word = try NSRegularExpression(pattern: #"\w"#)
    for scalar in ["\u{f870}", "\u{f871}", "\u{f884}", "\u{f88a}", "\u{f89f}", "\u{f86f}", "\u{e000}", "\u{f8ff}"] {
        let name = "A" + scalar + "A"
        // Apple ICU can classify private characters as words. regexp2 never does.
        let differs = word.firstMatch(in: scalar, range: NSRange(location: 0, length: 1)) != nil
        for (pattern, native) in [(#"^A\b.A$"#, true), (#"^A\B.A$"#, false), (#"^A\WA$"#, true), (#"^A\wA$"#, false)] {
            #expect(GroupSettings.matches(pattern, name) == (differs ? nil : native))
        }
        #expect(GroupSettings.matches("^A.A$", name) == true)
        #expect(NameExpression("^A.A$")?.replacing(name, with: "Chosen") == "Chosen")
    }
    // Halfwidth voiced sound marks can be word characters in both engines
    // while only Foundation skips a boundary before them.
    for scalar in ["\u{ff9e}", "\u{ff9f}"] {
        let name = "-" + scalar + "A"
        let native = #"^-\b.A$"#
        let equivalent = try NSRegularExpression(pattern: native).firstMatch(in: name, range: NSRange(location: 0, length: 3)) != nil
        #expect(GroupSettings.matches(native, name) == (equivalent ? true : nil))
        #expect(GroupSettings.matches(#"^-\B.A$"#, name) == (equivalent ? false : nil))
        #expect(GroupSettings.matches(#"^-\wA$"#, name) == true)
    }
}

@Test func providerIntegrationWordBoundaryAndFormatCharacters() throws {
    let word = try NSRegularExpression(pattern: #"\w"#)
    let privateWords = ["\u{f870}", "\u{f871}", "\u{f884}", "\u{f89f}"].filter {
        word.firstMatch(in: $0, range: NSRange(location: 0, length: 1)) != nil
    }
    for name in ["A\u{200b}A", "A\u{2060}A", "A\u{24b6}A", "A\u{1f170}A", "A-A"] + privateWords.map({ "A" + $0 + "A" }) {
        let pattern = #"^A\b.A$"#
        for (provider, group, preferred) in [
            ("override: {proxy-name: [{pattern: '\(pattern)', target: Chosen}]}", "", "Chosen"),
            ("filter: '\(pattern)\u{60}^Other'", "", name),
            ("exclude-filter: '\(pattern)'", "", name),
            ("", "filter: '\(pattern)', ", name),
            ("", "exclude-filter: '\(pattern)', ", name)
        ] {
            let doc = try compilationDocument("""
            proxy-providers:
              Pool:
                type: inline
                \(provider)
                payload: [{name: '\(name)', type: http, server: 127.0.0.1, port: 81}, {name: Other, type: http, server: 127.0.0.1, port: 82}]
            proxy-groups: [{name: Main, type: select, proxies: [DIRECT], use: [Pool], \(group)default-selected: '\(preferred)'}]
            """)
            if name != "A-A" {
                #expect(throws: CompilationDiagnostic.self) { _ = try poolOutput(doc) }
            } else {
                let yaml = try poolOutput(doc)
                let selected = try #require(yaml["proxy-groups"]?[0]?["default-selected"]?.string)
                let excluded = (group + provider).contains("exclude-filter")
                #expect((selected == "DIRECT") == excluded)
            }
        }
    }
    for label in ["US-Example", "US-示例", "US-Montréal", "US-Straße"] {
        #expect(GroupSettings.matches("(?i)^us", label) == true)
    }
    #expect(GroupSettings.matches("(?i)^us", "UK-Montréal") == false)
}

@Test func providerIntegrationOverrideRematchesLaterSegment() throws {
    let source = UUID()
    var stable = Set<String>()
    for (pattern, preferred, count) in [("^A", "XA", 1), ("^A\u{60}^Z", "XA", 1), ("^A\u{60}^X", "XXA", 2),
                                        ("^A\u{60}.*", "XXA", 2), ("^A\u{60}^X\u{60}^XX", "XXXA", 3)] {
        let text = """
        proxy-providers:
          Pool:
            type: inline
            filter: '\(pattern)'
            override: {additional-prefix: X}
            health-check: {enable: true, url: https://example.org/first}
            payload: [{name: A, type: http, server: 127.0.0.1, port: 81}]
        proxy-groups: [{name: Main, type: select, proxies: [DIRECT], use: [Pool], default-selected: \(preferred)}]
        """
        let doc = try SourceOverrides().merge(SourceYAML.document(text, id: source, version: UUID()))
        let result = try MihomoCompiler.compile(compilationInput(doc))
        let yaml = try YAML.parse(String(decoding: result.yaml, as: UTF8.self))
        let payload = try #require(yaml["proxy-providers"]?.mapping?.first?.value["payload"]?.sequence)
        let names = payload.compactMap { $0["name"]?.string }
        #expect(payload.count == count)
        #expect(Set(names).count == count)
        #expect(result.names.poolMembers.count == count)
        #expect(yaml["proxy-groups"]?[0]?["default-selected"]?.string == names.last)
        stable.insert(try #require(names.first))
    }
    #expect(stable.count == 1)
}

@Test func providerIntegrationByteExactDefault() throws {
    let composed = "\u{e9}", decomposed = "e\u{301}"
    for (preferred, direct) in [(decomposed, false), (composed, true), ("Missing", false)] {
        let doc = try compilationDocument("""
        proxies: [{name: A, type: http, server: 127.0.0.1, port: 81}]
        proxy-providers:
          Pool: {type: inline, payload: [{name: '\(composed)', type: direct}]}
        proxy-groups: [{name: Main, type: select, proxies: [A], use: [Pool], default-selected: '\(preferred)'}]
        """)
        let yaml = try poolOutput(doc)
        let expected = direct ? yaml["proxy-providers"]?.mapping?.first?.value["payload"]?[0] : yaml["proxies"]?[0]
        #expect(yaml["proxy-groups"]?[0]?["default-selected"]?.string == expected?["name"]?.string)
    }
    let doc = try compilationDocument("""
    proxies: [{name: A, type: http, server: 127.0.0.1, port: 81}, {name: '\(composed)', type: http, server: 127.0.0.1, port: 82}]
    proxy-groups: [{name: Main, type: select, proxies: [A, '\(composed)'], default-selected: '\(decomposed)'}]
    """)
    let source = ConfigurationCatalog(doc, label: "A")
    let group = try #require(source.preview(in: [source], personal: nil).groups.first)
    #expect(group.currentID == group.members.first?.id)
}

@Test func providerIntegrationExcludedCompatibleHealth() throws {
    for exclude in [true, false] {
        let doc = try compilationDocument("""
        proxy-providers:
          Pool:
            type: inline
            health-check: {enable: true, url: https://example.org/first}
            payload: [{name: A, type: http, server: 127.0.0.1, port: 81}]
        proxy-groups: [{name: Main, type: url-test, proxies: [DIRECT], use: [Pool]\(exclude ? ", exclude-filter: '^DIRECT$'" : "")}]
        """)
        let plan = try combine(doc)
        #expect(plan.members.values.first?.isEmpty == exclude)
        let yaml = try poolOutput(doc)
        let group = try #require(yaml["proxy-groups"]?[0])
        #expect(group["proxies"]?.array(of: String.self) == ["DIRECT"])
        #expect(group["exclude-filter"]?.string == (exclude ? "^DIRECT$" : nil))
        #expect(group["url"] == nil)
    }
}

@Test func providerIntegrationByteExactMembership() throws {
    let composed = "\u{e9}", decomposed = "e\u{301}"
    let doc = try compilationDocument("""
    proxy-providers:
      Pool:
        type: inline
        payload: [{name: '\(composed)', type: http, server: 127.0.0.1, port: 81}, {name: '\(decomposed)', type: direct}]
    proxy-groups: [{name: Main, type: select, use: [Pool], default-selected: '\(decomposed)'}]
    """)
    let yaml = try poolOutput(doc)
    let members = try #require(yaml["proxy-providers"]?.mapping?.first?.value["payload"]?.sequence)
    #expect(members.count == 2)
    #expect(yaml["proxy-groups"]?[0]?["default-selected"]?.string == members.last?["name"]?.string)
    for title in [composed, decomposed] {
        let doc = try compilationDocument("""
        proxies: [{name: '\(composed)', type: http, server: 127.0.0.1, port: 81}]
        proxy-providers:
          Pool: {type: inline, payload: [{name: '\(title)', type: direct}]}
        proxy-groups: [{name: Main, type: select, proxies: ['\(composed)'], use: [Pool], filter: '.*\u{60}^Z', exclude-type: Http}]
        """)
        let yaml = try poolOutput(doc)
        let group = try #require(yaml["proxy-groups"]?[0])
        if title.utf8.elementsEqual(composed.utf8) {
            #expect(group["default-selected"] == nil)
            #expect(group["empty-fallback"] == nil)
        } else {
            let member = try #require(yaml["proxy-providers"]?.mapping?.first?.value["payload"]?[0]?["name"]?.string)
            #expect(group["default-selected"]?.string == member)
        }
    }
}

@Test func providerIntegrationRepeatedHiddenCompatibleHealth() throws {
    let doc = try compilationDocument("""
    proxies: [{name: A, type: http, server: 127.0.0.1, port: 81}, {name: B, type: http, server: 127.0.0.1, port: 82}]
    proxy-groups: [{name: Main, type: url-test, proxies: [A], include-all-proxies: true, exclude-filter: '^A$'}]
    """)
    let plan = try combine(doc)
    let hidden = ConfigurationCatalog.identity(doc, doc[.nodes][0], .nodes)
    #expect(plan.members.values.first?.contains(hidden) == false)
    #expect(plan.dependencies[plan.fallback]?.contains(hidden) == true)
    let yaml = try poolOutput(doc)
    let proxy = try #require(yaml["proxies"]?.sequence?.first { $0["port"]?.int == 81 }?["name"]?.string)
    let group = try #require(yaml["proxy-groups"]?[0])
    #expect(group["proxies"]?.array(of: String.self).filter { $0 == proxy }.count == 2)
    #expect(group["exclude-filter"]?.string == "^" + proxy + "$")
}

@Test func providerIntegrationHiddenHealthReachability() throws {
    let doc = try compilationDocument("""
    proxies: [{name: A, type: http, server: 127.0.0.1, port: 81}, {name: B, type: http, server: 127.0.0.1, port: 82}]
    proxy-groups: [{name: Main, type: url-test, proxies: [A, B], exclude-filter: '^A$'}]
    rules: ['MATCH,Main']
    """)
    let hidden = ConfigurationCatalog.identity(doc, doc[.nodes][0], .nodes)
    let visible = ConfigurationCatalog.identity(doc, doc[.nodes][1], .nodes)
    for mode in [RoutingMode.rule, .global] {
        let output = try MihomoCompiler.compile(compilationInput(doc, mode: mode))
        #expect((output.names.forward[hidden] == nil) == (mode == .global))
        #expect(output.names.forward[visible] != nil)
    }
    let fallback = try compilationDocument("""
    proxies: [{name: A, type: http, server: 127.0.0.1, port: 81}]
    proxy-groups: [{name: Main, type: url-test, include-all-proxies: true, exclude-filter: '^A$', empty-fallback: A}]
    """)
    let yaml = try poolOutput(fallback)
    let group = try #require(yaml["proxy-groups"]?[0])
    let target = try #require(group["empty-fallback"]?.string)
    #expect(group["exclude-filter"]?.string == "^" + target + "$")
    #expect(group["proxies"]?.array(of: String.self) == [target])
}

@Test func providerIntegrationAlphabeticSymbols() {
    for symbol in ["\u{24b6}", "\u{1f170}", "\u{24d0}", "\u{2163}"] {
        for pattern in [#"^\w$"#, #"^\W$"#, #"^\b."#, #"^\B."#] {
            #expect(GroupSettings.matches(pattern, symbol) == nil)
        }
        #expect(GroupSettings.matches("^.$", symbol) == true)
    }
    for name in ["A-A", "A⭐A"] { #expect(GroupSettings.matches(#"^A\b.A$"#, name) == true) }
    #expect(GroupSettings.matches(#"^\w+$"#, "示例") == true)
    #expect(GroupSettings.matches(#"^\w+$"#, "Montréal") == true)
}

@Test func providerIntegrationPreservesGlobalDeduplication() throws {
    for (mode, excluded, use, withHealth, pattern) in [
        ("load-balance", "DIRECT", true, false, "^A\u{60}^(A|B)$"),
        ("load-balance", "REJECT", true, false, "^A\u{60}^(A|B)$"),
        ("load-balance", "", true, false, "^A\u{60}^(A|B)$"),
        ("url-test", "DIRECT", true, true, "^A\u{60}^(A|B)$"),
        ("fallback", "DIRECT", true, false, "^A\u{60}^(A|B|C)$"),
        ("load-balance", "DIRECT", false, false, "^A\u{60}^(A|B)$"),
        ("load-balance", "DIRECT", true, false, "^(A|B)$"),
    ] {
        let health = withHealth ? ", health-check: {enable: true, url: https://example.org/first}" : ""
        let exclusion = excluded.isEmpty ? "" : "proxies: [\(excluded)]\n    exclude-filter: '^\(excluded)$'"
        let doc = try compilationDocument("""
        proxies: [{name: A, type: http, server: 127.0.0.1, port: 81}, {name: B, type: direct}]
        proxy-providers:
          P: {type: inline, payload: [{name: C, type: direct}, {name: D, type: direct}]\(health)}
        proxy-groups:
          - name: Pick
            type: \(mode)
            \(mode == "load-balance" ? "strategy: round-robin" : "")
            \(exclusion)
            include-all-proxies: true
            \(use ? "use: [P]" : "")
            filter: '\(pattern)'
        rules: ['MATCH,Pick']
        """)
        let preview = ConfigurationCatalog(doc, label: "A")
        #expect(preview.preview(in: [preview], personal: nil).groups.first?.members.map(\.configurationName) == ["A", "B"])
        let yaml = try poolOutput(doc)
        let group = try #require(yaml["proxy-groups"]?[0])
        let a = try #require(yaml["proxies"]?.sequence?.first { $0["port"]?.int == 81 }?["name"]?.string)
        let members = try #require(group["proxies"]?.array(of: String.self))
        let multi = pattern.contains("\u{60}")
        #expect(members.filter { $0 == a }.count == (multi ? 2 : 1))
        #expect(group["exclude-filter"]?.string == (excluded.isEmpty ? nil : "^" + excluded + "$"))
        if multi && use {
            #expect(group["use"]?.sequence?.count == 1)
            #expect(group["filter"]?.string?.contains("\u{60}") == true)
        } else if !use {
            #expect(group["filter"] == nil)
        }
    }
}

@Test func providerIntegrationSingleFilterKeepsRepeatedWeight() throws {
    for hidden in [false, true] {
        for pattern in ["^(A|B)$", "^(A|B|C)$"] {
            let doc = try compilationDocument("""
            proxies: [{name: A, type: http, server: 127.0.0.1, port: 81}, {name: B, type: direct}]
            proxy-providers:
              P: {type: inline, payload: [{name: C, type: direct}]}
            proxy-groups:
              - name: Pick
                type: load-balance
                strategy: round-robin
                proxies: [A\(hidden ? ", DIRECT" : "")]
                \(hidden ? "exclude-filter: '^DIRECT$'" : "")
                include-all-proxies: true
                use: [P]
                filter: '\(pattern)'
            rules: ['MATCH,Pick']
            """)
            let yaml = try poolOutput(doc)
            let group = try #require(yaml["proxy-groups"]?[0])
            let a = try #require(yaml["proxies"]?.sequence?.first { $0["port"]?.int == 81 }?["name"]?.string)
            let members = try #require(group["proxies"]?.array(of: String.self))
            #expect(members.filter { $0 == a }.count == 2)
            #expect(group["use"]?.sequence?.count == 1)
            // Only pool membership needs filtering. Compatible weights live in proxies.
            #expect(group["filter"]?.string == (pattern.contains("C") ? nil : "^$"))
        }
    }
}

@Test func providerIntegrationNativeOverridesAndClearedAlias() throws {
    let doc = try compilationDocument("""
    proxy-providers:
      P:
        type: inline
        override: {dialer-proxy: "", additional-prefix: X, udp: true, tfo: true, routing-mark: 25}
        payload: [{name: A, type: socks5, server: 127.0.0.1, port: 8080, dialer_proxy: Missing, udp: false}]
    proxy-groups: [{name: Pick, type: select, use: [P], filter: ^X, default-selected: XA}]
    rules: ['MATCH,Pick']
    """)
    let yaml = try poolOutput(doc)
    let pool = try #require(yaml["proxy-providers"]?.mapping?.first?.value)
    let node = try #require(pool["payload"]?[0])
    #expect(node["dialer_proxy"] == nil && node["dialer-proxy"] == nil)
    #expect(node["udp"]?.bool == false && node["tfo"] == nil)
    #expect(pool["override"]?.mapping?.count == 3)
    #expect(pool["override"]?["udp"]?.bool == true)
    #expect(pool["override"]?["tfo"]?.bool == true)
    #expect(pool["override"]?["routing-mark"]?.int == 25)
    #expect(yaml["proxy-groups"]?[0]?["default-selected"]?.string == node["name"]?.string)
}
