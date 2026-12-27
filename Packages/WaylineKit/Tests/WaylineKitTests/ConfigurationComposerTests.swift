import Foundation
import Testing
import WaylineDomain
import WaylineApplication
@testable import WaylinePersistence

func compilationDocument(_ yaml: String, links: ConfigurationLinks = .init()) throws -> SourceDocument {
    let raw = try SourceYAML.document(yaml, id: UUID(), version: UUID(), bindings: links)
    let doc = try SourceOverrides().merge(raw)
    try #require(!doc.mergeBlocked)
    return doc
}

func combine(_ doc: SourceDocument? = nil, others: [ConfigurationCatalog] = [],
                     library: PersonalLibrary = .init(), mode: RoutingMode = .rule,
                     pin: String? = nil, paused: Bool = false, selections: [String:String] = [:]) throws -> EffectiveConfiguration {
    let current = doc.map { ConfigurationCatalog($0, label: "A") }
    let sources = (current.map { [$0] } ?? []) + others
    let personal = try PersonalCatalog(library, document: PersonalEditor.document(library),
        external: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.personalEndpoints) }))
    let preview = current?.preview(in: sources, personal: personal)
    var state = SessionState()
    state.mockProfile = current?.key ?? ""
    state.mockSelections[state.mockProfile] = selections
    let selected = ProxySelection(profile: state.mockProfile, groups: (preview?.groups ?? []) + personal.groups, state: state)
    let route = GlobalRoute(selection: selected, sources: sources, library: personal, primary: current?.defaultOutlet, pin: pin)
    return try ConfigurationComposer.compose(route: route, preview: preview, rules: mode == .rule ? try doc.map(ConfigurationRules.init) : nil,
        library: library, personal: personal, paused: paused, mode: mode)
}

private let nodes = """
proxies:
  - {name: US, type: http, server: example.invalid, port: 80}
  - {name: JP, type: http, server: example.invalid, port: 80}
"""

@Test func combinedRuleOrderAndReachability() throws {
    let doc = try compilationDocument(nodes + """

    rule-providers:
      Local: {type: inline, behavior: domain, payload: [example.invalid]}
    rules:
      - 'SUB-RULE,(RULE-SET,Local),Work'
      - 'AND,((NETWORK,TCP),(DST-PORT,443)),US'
      - 'MATCH,REJECT'
      - 'MATCH,DIRECT'
    sub-rules:
      Work: ['SUB-RULE,(NETWORK,TCP),Other']
      Other: ['MATCH,JP']
      Unused: ['MATCH,DIRECT']
    """)
    let catalog = ConfigurationCatalog(doc, label: "A")
    let result = try combine(doc)
    let rules = try #require(result.rules)
    #expect(rules.rows.map(\.index) == [0,1])
    #expect(rules.rows[0].sets == Array(catalog.ruleSets.keys))
    #expect(rules.rows[1].target == catalog.nodes[0].id)
    #expect(rules.subrules["Other"]?.first?.target == catalog.nodes[1].id)
    #expect(rules.subrules["Unused"] == nil)
    #expect(rules.truncated && result.fallback == ProxyMember.reject.id)
    var changed = doc
    changed.revision += 1
    #expect(!rules.matches(ConfigurationCatalog(changed, label: "A")))
}

@Test func composedModesOnlyUseRequiredResources() throws {
    let doc = try compilationDocument(nodes)
    let other = ConfigurationCatalog(try compilationDocument(nodes), label: "B")
    var one = PersonalRule()
    one.name = "Office"
    one.exit = .node(source: other.id, name: "US")
    one.addresses = ["db.example"]
    var two = one.copy()
    two.exit = .reject
    var off = one.copy()
    off.enabled = false
    off.exit = .node(source: UUID(), name: "Absent")
    let library = try PersonalLibrary().replacingRules([one,off,two])
    for mode in RoutingMode.allCases {
        let plan = try combine(doc, others: [other], library: library, mode: mode, pin: other.nodes[1].id)
        #expect(plan.personal.map(\.id) == [one.id,two.id])
        #expect(plan.personal.first?.target == other.nodes[0].id)
        #expect(plan.dependencies[other.nodes[0].id] != nil)
        #expect((plan.dependencies[other.nodes[1].id] != nil) == (mode == .global))
        #expect((plan.rules != nil) == (mode == .rule))
        if mode == .rule {
            #expect(plan.members[plan.fallback]?.count == 2)
            #expect(plan.members[plan.fallback]?.contains(other.nodes[0].id) == false)
        } else { #expect(plan.versions[doc.id] == nil) }
    }
    #expect(throws: ConfigurationComposer.Issue.personal(1)) { try combine(library: library, mode: .direct) }
    var preset = PersonalRule.blocklist(named: "示例名单")
    preset.addresses = ["login.example.org"]
    let withPreset = try library.replacingRules([off, preset, one, two])
    #expect(throws: ConfigurationComposer.Issue.personal(2)) { try combine(library: withPreset, mode: .direct) }
    let paused = try combine(library: library, mode: .direct, paused: true)
    #expect(paused.personal.isEmpty && paused.dependencies.isEmpty && paused.fallback == "builtin:DIRECT")
    #expect(throws: ConfigurationComposer.Issue.global) { try combine(doc, mode: .global, pin: "missing") }
}

@Test func ownedDialersAndChainsStayOutOfForeignGroups() throws {
    let doc = try compilationDocument("""
    proxies:
      - {name: Relay, type: http, server: example.invalid, port: 80}
      - {name: End, type: http, server: example.invalid, port: 80, dialer-proxy: Relay}
    proxy-groups: [{name: Test, type: select, proxies: [End]}]
    rules: ['MATCH,Test']
    """)
    let catalog = ConfigurationCatalog(doc, label: "A")
    #expect(catalog.nodes.map(\.name) == ["Relay"])
    let result = try combine(doc)
    let end = try #require(result.members[result.fallback]?.first)
    #expect(result.dependencies[end] == [catalog.nodes[0].id])
    #expect(result.selections[result.fallback] == end)
    var library = PersonalLibrary()
    for name in ["Middle","Exit"] {
        library = try PersonalEditor.applying(.resource(.fragment(.nodes, nil,
            "{name: \(name), type: socks5, server: example.invalid, port: 1080}")), to: library)
    }
    let chain = PersonalLibrary.Chain(name: "Route", relay: library.endpoints[0], exit: library.endpoints[1])
    library = try PersonalEditor.applying(.chain(chain), to: library)
    let global = try combine(library: library, mode: .global, pin: PersonalLibrary.key(chain.id))
    #expect(global.dependencies[global.fallback] == library.endpoints.map(PersonalLibrary.key))
    #expect(global.members.isEmpty)
}

@Test func scopedProvidersAndMissingFallback() throws {
    let pools = try compilationDocument("""
    proxy-providers:
      One: {type: inline, payload: [{name: US, type: http, server: example.invalid, port: 80}]}
    """)
    let source = ConfigurationCatalog(pools, label: "B")
    let pool = try #require(source.providers.keys.first)
    let pending = try combine(pools)
    #expect(pending.pending.contains(pool) && pending.pools[pending.fallback] == [pool])
    var links = ConfigurationLinks()
    links.defaults.providers[source.id] = [pool]
    var settings = MemberSettings(type: "select")
    settings.followDefaults = true
    links.groups["One"] = settings
    let local = try compilationDocument("proxy-groups: [{name: One, type: select}]", links: links)
    let imported = try combine(local, others: [source])
    #expect(imported.pools[imported.fallback] == [pool])
    #expect(throws: ConfigurationComposer.Issue.self) { try combine(local) }
    let ambiguous = try compilationDocument(nodes + """

    proxy-groups:
      - {name: First, type: select, proxies: [US]}
      - {name: Second, type: select, proxies: [JP]}
    """)
    #expect(throws: ConfigurationComposer.Issue.fallback) { try combine(ambiguous) }
    #expect(try combine(ambiguous, mode: .direct).fallback == "builtin:DIRECT")
}

@Test func selectedGroupWithMissingChoiceCannotFallThrough() throws {
    let doc = try compilationDocument(nodes)
    let id = doc.id.uuidString + ":auto"
    #expect(throws: ConfigurationComposer.Issue.group("节点选择")) { try combine(doc, selections: [id:"removed"]) }
    #expect(try combine(doc, mode: .direct, selections: [id:"removed"]).dependencies.isEmpty)
}

@Test func composedSharedScopesAndPinnedMembers() throws {
    let a = try compilationDocument(nodes), b = try compilationDocument(nodes)
    let first = ConfigurationCatalog(a, label: "A"), second = ConfigurationCatalog(b, label: "B")
    var links = ConfigurationLinks()
    links.defaults.nodes = [first.id, second.id]
    var option = MemberSettings(type: "select")
    option.followDefaults = true
    option.additions = [second.nodes[0].id]
    for i in 0..<12 { links.groups["Region\(i)"] = option }
    let groups = (0..<12).map { "  - {name: Region\($0), type: select, filter: US}" }.joined(separator: "\n")
    let yaml = "proxy-groups:\n" + groups + "\nrules: ['MATCH,Region0']"
    let local = try compilationDocument(yaml, links: links)
    let result = try combine(local, others: [first,second])
    #expect(result.members.count == 12)
    #expect(result.members.values.allSatisfy { $0 == [second.nodes[0].id, first.nodes[0].id] })
    #expect(try result.resources(in: a)[.nodes]?.map(\.title) == ["US"])
    var stale = a
    stale.overrideDigest = Data([1])
    #expect(throws: SourceIssue.stale) { try result.resources(in: stale) }
    links.defaults.nodes.remove(first.id)
    let updated = try combine(compilationDocument(yaml, links: links), others: [first, second])
    #expect(updated.versions[first.id] == nil && updated.members.values.allSatisfy { $0.count == 1 })
}

@Test func externalRuleSetAndProviderDownloadDependencies() throws {
    let doc = try compilationDocument(nodes + """

    rule-providers:
      Remote: {type: http, behavior: domain, url: https://example.invalid/rules, interval: 3600, proxy: US}
    """)
    let source = ConfigurationCatalog(doc, label: "Shared")
    let id = try #require(source.ruleSets.keys.first)
    var links = ConfigurationLinks()
    links.ruleSets["Shared / Remote"] = id
    links.ruleTargets["Shared / JP"] = source.nodes[1].id
    let local = try compilationDocument("rules: ['RULE-SET,Shared / Remote,Shared / JP','MATCH,DIRECT']", links: links)
    let plan = try combine(local, others: [source])
    #expect(plan.rules?.rows.first?.sets == [id])
    #expect(plan.rules?.rows.first?.target == source.nodes[1].id)
    #expect(plan.dependencies[id] == [source.nodes[0].id])
    #expect(plan.pending.contains(id))
    #expect(throws: ConfigurationComposer.Issue.missing) { try combine(local) }
    #expect(try combine(local, mode: .direct).dependencies.isEmpty)
}

@Test func subscriptionOrderAndMemberReplacement() throws {
    let other = ConfigurationCatalog(try compilationDocument(nodes), label: "B")
    let raw = try compilationDocument(nodes + """

    proxy-groups: [{name: Select, type: select, include-all: true, proxies: [US]}]
    rules: ['DOMAIN,main.example,Select','MATCH,DIRECT']
    """)
    var edits = SourceOverrides()
    var links = ConfigurationLinks()
    var option = MemberSettings(type: "select")
    option.keepOriginal = false
    option.additions = [other.nodes[1].id]
    links.groups["Select"] = option
    try edits.apply(.links(links), to: raw)
    try edits.apply(.rule(nil, "DOMAIN,first.example,REJECT", append: false), to: raw)
    try edits.apply(.rule(nil, "DOMAIN,last.example,DIRECT", append: true), to: raw)
    let doc = try edits.merge(raw)
    let plan = try combine(doc, others: [other])
    #expect(plan.members.values.first == [other.nodes[1].id])
    #expect(try plan.resources(in: doc)[.rules]?.map(\.origin) == [.prepend, .original, .append])
    #expect(plan.fallback == ProxyMember.direct.id)
    #expect(try combine(doc, mode: .direct).dependencies.isEmpty)
}

@Test func groupProviderCycleIsBlockedAfterCombination() throws {
    let yaml = """
    proxy-providers:
      Remote: {type: http, url: https://example.invalid/nodes, interval: 3600, proxy: Main}
    proxy-groups: [{name: Main, type: select, proxies: [DIRECT]}]
    rules: ['MATCH,Main']
    """
    var doc = try compilationDocument(yaml)
    let catalog = ConfigurationCatalog(doc, label: "A")
    var scope = NodeScope()
    scope.providers[doc.id] = Set(catalog.providers.keys)
    var settings = MemberSettings(type: "select")
    settings.custom = scope
    doc.links.groups["Main"] = settings
    #expect(throws: ConfigurationComposer.Issue.cycle) { try combine(doc) }
}

@Test func unrelatedBrokenPersonalGroupDoesNotBlockOtherModes() throws {
    let owner = UUID()
    let lib = try PersonalEditor.applying(.resource(.fragment(.groups, nil,
        "{name: Regions, type: select, include-all-proxies: true, filter: US}"), sources: [owner]), to: PersonalLibrary())
    let good = try combine(library: lib, mode: .direct)
    #expect(good.members.isEmpty)
    var rule = PersonalRule()
    rule.name = "Internal"
    rule.addresses = ["test.example"]
    rule.exit = .personal(lib.groups[0].id)
    let active = try lib.replacingRules([rule])
    #expect(throws: ConfigurationComposer.Issue.personal(1)) { try combine(library: active, mode: .direct) }
    #expect(try combine(library: active, mode: .direct, paused: true).personal.isEmpty)
}

@Test func inactiveDamagedConfigurationDoesNotOverrideDirectOrForeignPin() throws {
    var damaged = try compilationDocument(nodes)
    damaged.mergeFailed = true
    let foreign = ConfigurationCatalog(try compilationDocument(nodes), label: "Other")
    let selected = foreign.nodes[0].id
    let direct = try combine(damaged, mode: .direct)
    #expect(direct.fallback == ProxyMember.direct.id && direct.versions.isEmpty)
    let global = try combine(damaged, others: [foreign], mode: .global, pin: selected)
    #expect(global.fallback == selected && global.versions[damaged.id] == nil)
    #expect(throws: SourceIssue.stale) { try combine(damaged) }
}
