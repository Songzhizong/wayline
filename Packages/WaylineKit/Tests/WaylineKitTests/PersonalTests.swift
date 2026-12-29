import Foundation
import Synchronization
import Testing
@testable import WaylineBridgeMihomo
import WaylineApplication
import WaylineDomain
@testable import WaylinePersistence

private final class LibrarySecrets: SubscriptionSecrets {
    let entries = Mutex([UUID: Data]())
    func insert(_ data: Data, id: UUID) { entries.withLock { $0[id] = data } }
    func read(_ id: UUID) throws -> Data {
        guard let value = entries.withLock({ $0[id] }) else { throw Subscription.Failure.credentials }
        return value
    }
    func delete(_ id: UUID) { entries.withLock { $0[id] = nil } }
}

private func server(_ name: String, index: Int? = nil) -> PersonalLibrary.Change {
    .resource(.fragment(.nodes, index, "{name: \(name), type: socks5, server: test.example, port: 1080, password: mockSecret}"))
}

@Test func personalReferencesAndChoices() throws {
    var lib = try PersonalEditor.applying(server("One"), to: PersonalLibrary())
    lib = try PersonalEditor.applying(server("Two"), to: lib)
    let ids = lib.endpoints
    var chain = PersonalLibrary.Chain(name: "Path", relay: ids[0], exit: ids[1])
    lib = try PersonalEditor.applying(.chain(chain), to: lib)
    lib = try PersonalEditor.applying(.resource(.fragment(.groups, nil,
        "{name: Group, type: select, proxies: [Path, One]}")), to: lib)
    #expect(throws: (any Error).self) { try PersonalEditor.applying(.remove(ids[1]), to: lib) }
    #expect(throws: (any Error).self) { try PersonalEditor.applying(.remove(chain.id), to: lib) }
    lib = try PersonalEditor.applying(server("Updated", index: 0), to: lib)
    chain.name = "NewPath"
    lib = try PersonalEditor.applying(.chain(chain), to: lib)
    let catalog = try PersonalCatalog(lib, document: PersonalEditor.document(lib))
    let group = try #require(catalog.groups.first)
    #expect(group.members.map(\.name) == ["NewPath", "Updated"])
    #expect(lib.endpoints == ids)
    var state = SessionState()
    let a = ProxySelection(profile: state.mockProfile, groups: [group], state: state)
    a.choose(group.members[1].id, in: group.id, state: &state)
    state.mockProfile = "Other"
    let b = ProxySelection(profile: state.mockProfile, groups: [group], state: state)
    #expect(b.selected(group)?.name == "Updated")
    #expect(b.recentChoices(in: group.id).map(\.id) == [group.members[1].id])
    lib = try PersonalEditor.applying(.remove(lib.groups[0].id), to: lib)
    lib = try PersonalEditor.applying(.remove(chain.id), to: lib)
    lib = try PersonalEditor.applying(.remove(ids[0]), to: lib)
    #expect(lib.servers.count == 1)
}

@Test func personalConflictsAndLinks() throws {
    var lib = try PersonalEditor.applying(server("One"), to: PersonalLibrary())
    let id = lib.endpoints[0]
    #expect(throws: (any Error).self) { try PersonalEditor.applying(server("One"), to: lib) }
    #expect(throws: (any Error).self) { try PersonalEditor.applying(.chain(.init(name: "Bad", relay: id, exit: id)), to: lib) }
    let link = PersonalLibrary.Link(source: UUID(), original: "One", name: "Other")
    lib = try PersonalEditor.applying(.link(link), to: lib)
    #expect(throws: (any Error).self) { try PersonalEditor.applying(.link(link), to: lib) }
    lib = try PersonalEditor.applying(.chain(.init(name: "Path", relay: link.id, exit: id)), to: lib)
    #expect(lib.chains.count == 1)
}

@Test func plainPersonalLibrary() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let store = PersonalFiles(directory: url)
    let lib = try PersonalEditor.applying(server("One"), to: PersonalLibrary())
    let digest = try store.save(lib, expected: nil)
    let file = url.appending(path: "personal.json")
    #expect(try Data(contentsOf: file).range(of: Data("mockSecret".utf8)) != nil)
    #expect(try store.load().0.servers.first?.yaml == lib.servers[0].yaml)
    #expect(throws: (any Error).self) { try store.save(lib, expected: nil) }
    _ = try store.save(PersonalLibrary(), expected: digest)
    #expect(throws: (any Error).self) { try store.save(lib, expected: digest) }
    try Data([1,2]).write(to: file)
    #expect(throws: (any Error).self) { try store.load() }
}

@Test func personalDynamicScopeAndDuplicateNames() throws {
    let a = UUID(), b = UUID()
    var lib = try PersonalEditor.applying(server("US-Personal"), to: PersonalLibrary())
    let group = "{name: Auto, type: select, include-all-proxies: true, filter: ^US}"
    lib = try PersonalEditor.applying(.resource(.fragment(.groups, nil, group), sources: [a,b]), to: lib)
    let node = try PersonalEditor.draft(.nodes, yaml: "{name: US-1, type: socks5}", fields: [:])
    let other = try PersonalEditor.draft(.nodes, yaml: "{name: UK-1, type: socks5}", fields: [:])
    let catalog = try PersonalCatalog(lib, document: PersonalEditor.document(lib),
                                      sources: [a:"A", b:"B"], external: [a:[node,other], b:[node]])
    let members = try #require(catalog.groups.first?.members)
    #expect(members.map(\.name) == ["US-1","US-1"])
    #expect(Set(members.map(\.id)).count == 2)
    #expect(members.compactMap { $0.node?.source } == ["A","B"])
    #expect(members.compactMap { catalog.dynamicOwners[$0.id] } == [a,b])
    let missing = try PersonalCatalog(lib, document: PersonalEditor.document(lib))
    #expect(missing.groups.first?.members.isEmpty == true)
}

@Test func personalChainFailureAndInvalidDraft() throws {
    var lib = try PersonalEditor.applying(server("One"), to: PersonalLibrary())
    let linked = PersonalLibrary.Link(source: UUID(), original: "A", name: "Alias")
    lib = try PersonalEditor.applying(.link(linked), to: lib)
    let chain = PersonalLibrary.Chain(name: "TwoHop", relay: linked.id, exit: lib.servers[0].id)
    lib = try PersonalEditor.applying(.chain(chain), to: lib)
    lib = try PersonalEditor.applying(.resource(.fragment(.groups, nil,
        "{name: Select, type: select, proxies: [TwoHop, Alias, One], default-selected: Alias}")), to: lib)
    let doc = try PersonalEditor.document(lib)
    let valid = PersonalCatalog(lib, document: doc, sources: [linked.source:"A"], external: [linked.source:[try PersonalEditor.draft(.nodes, yaml: "{name: A, type: http}", fields: [:])]])
    #expect(valid.groups.first?.currentID == PersonalLibrary.key(linked.id))
    let broken = PersonalCatalog(lib, document: doc, unavailable: [linked.id, chain.id])
    #expect(broken.groups.first?.members.map(\.name) == ["One"])
    #expect(throws: (any Error).self) {
        try PersonalEditor.applying(.resource(.fragment(.nodes, nil, "{name: Test, type: socks5, port: 99999}")), to: lib)
    }
    #expect(throws: (any Error).self) {
        try PersonalEditor.applying(.resource(.fragment(.groups, nil, "{name: Nested, type: select, proxies: [Nested]}")), to: lib)
    }
}

@Test @MainActor func personalSourceLifecycle() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let payload = Mutex("proxies: [{name: One, type: http, server: host.invalid, port: 8080}]")
    let repository = SubscriptionFiles(data: root, subscriptions: root, secrets: LibrarySecrets()) { _ in
        SubscriptionPayload(data: payload.withLock { Data($0.utf8) })
    }
    let store = SubscriptionStore(repository: repository)
    let item = Subscription(name: "Demo", host: "mock.invalid")
    let url = try #require(URL(string: "https://mock.invalid/example"))
    #expect(store.add(item, url: url))
    func document() async throws -> SourceDocument {
        for _ in 0..<200 where !store.busy.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        return try await store.document(for: #require(store.selected))
    }
    var first = try await document()
    #expect(first.personalEndpoints.map(\.title) == ["One"])
    #expect(first.personalEndpoints[0].yaml.isEmpty)
    #expect(first.personalEndpoints[0].values["server"] == nil)
    let link = PersonalLibrary.Link(source: item.id, original: "One", name: "Alias")
    var lib = try PersonalEditor.applying(.link(link), to: PersonalLibrary())
    lib = try PersonalEditor.applying(server("Relay"), to: lib)
    let chain = PersonalLibrary.Chain(name: "Path", relay: lib.servers[0].id, exit: link.id)
    lib = try PersonalEditor.applying(.chain(chain), to: lib)
    lib = try PersonalEditor.applying(.resource(.fragment(.groups, nil,
        "{name: Test, type: select, proxies: [DIRECT, Path, Alias]}")), to: lib)
    func catalog(_ doc: SourceDocument) throws -> PersonalCatalog {
        try PersonalCatalog(lib, document: PersonalEditor.document(lib), sources: [item.id:"Demo"],
                            external: [item.id:doc.personalEndpoints, UUID(): first.personalEndpoints])
    }
    let start = try catalog(first)
    var state = SessionState()
    let selection = ProxySelection(profile: state.mockProfile, groups: start.groups, state: state)
    selection.choose(PersonalLibrary.key(chain.id), in: start.groups[0].id, state: &state)
    let saved = state
    func label(_ doc: SourceDocument) throws -> String {
        let next = try catalog(doc)
        let snapshot = ProxySelection(profile: saved.mockProfile, groups: next.groups, state: saved)
        return snapshot.selectionLabel(next.groups[0])
    }
    #expect(try label(first) == "Path")
    try #require(store.beginEditing(first))
    try await store.save(.delete(.nodes,[0]), document: first)
    store.endEditing(item.id)
    let hidden = try await document()
    #expect(try label(hidden) == "请重新选择")
    try #require(store.beginEditing(hidden))
    try await store.save(.enable(false), document: hidden)
    store.endEditing(item.id)
    first = try await document()
    #expect(try label(first) == "Path")
    payload.withLock { $0 = "proxies: [{name: One, type: socks5, server: updated.invalid, port: 1080}]" }
    store.refresh(item.id)
    let updated = try await document()
    #expect(try catalog(updated).byID[link.id]?.transport == "SOCKS5")
    payload.withLock { $0 = "proxies: [{name: Renamed, type: http, server: mock.invalid, port: 81}]" }
    store.refresh(item.id)
    let removed = try await document()
    #expect(try catalog(removed).missing == [link.id, chain.id])
    #expect(try label(removed) == "请重新选择")
    lib = try PersonalEditor.applying(.rebind(.init(id: link.id, source: item.id, original: "Renamed", name: link.name)), to: lib)
    #expect(try label(removed) == "Path")
    payload.withLock { $0 = "invalid: [bad" }
    store.refresh(item.id)
    let recovered = try await document()
    #expect(store.selected?.failed == true)
    #expect(try label(recovered) == "Path")
}

@Test func personalFileRejectsStaleWriteAfterDamage() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PersonalFiles(directory: root)
    let lib = try PersonalEditor.applying(server("Local"), to: PersonalLibrary())
    let digest = try store.save(lib, expected: nil)
    let url = root.appending(path: "personal.json")
    let original = try Data(contentsOf: url)
    try Data("broken".utf8).write(to: url)
    #expect(throws: (any Error).self) { try store.load() }
    #expect(throws: (any Error).self) { try store.save(PersonalLibrary(), expected: digest) }
    try original.write(to: url)
    #expect(try store.load().1 == digest)
}

@Test func personalOverlappingMembers() throws {
    let source = UUID()
    let link = PersonalLibrary.Link(source: source, original: "A", name: "Alias")
    let item = try PersonalEditor.draft(.nodes, yaml: "{name: A, type: http}", fields: [:])
    var lib = try PersonalEditor.applying(.link(link), to: PersonalLibrary())
    lib = try PersonalEditor.applying(.resource(.fragment(.groups, nil,
        "{name: Test, type: select, proxies: [Alias], include-all-proxies: true}"), sources:[source]), to: lib)
    let catalog = try PersonalCatalog(lib, document: PersonalEditor.document(lib),
        sources:[source:"引用失效"], external:[source:[item]])
    #expect(catalog.groups.first?.members.map(\.name) == ["Alias"])
    let ref = PersonalLibrary.GroupNode(source: source, original: "A")
    let direct = "{name: Test, type: select, proxies: ['\(ref.key)'], include-all-proxies: true}"
    let updated = try PersonalEditor.applying(.resource(.fragment(.groups, 0, direct), nodes: [ref]), to: lib)
    let preview = try PersonalCatalog(updated, document: PersonalEditor.document(updated), external: [source:[item]])
    #expect(preview.groups.first?.members.map(\.name) == ["A"])
    #expect(catalog.missing.isEmpty)
    #expect(throws: (any Error).self) { try PersonalEditor.applying(.rebind(.init(source: source, original:"B", name:"Alias")), to: lib) }
}

@Test func personalServerInsertAfterChainAndReload() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var lib = try PersonalEditor.applying(server("Relay"), to: PersonalLibrary())
    let link = PersonalLibrary.Link(source: UUID(), original: "US", name: "External")
    lib = try PersonalEditor.applying(.link(link), to: lib)
    let path = PersonalLibrary.Chain(name: "Path", relay: lib.servers[0].id, exit: link.id)
    lib = try PersonalEditor.applying(.chain(path), to: lib)
    lib = try PersonalEditor.applying(server("New"), to: lib)
    lib = try PersonalEditor.applying(.resource(.fragment(.groups, nil,
        "{name: Favorite, type: select, proxies: [New, Path]}")), to: lib)
    _ = try PersonalFiles(directory: root).save(lib, expected: nil)
    let reopened = try PersonalFiles(directory: root).load().0
    let rows = try PersonalEditor.document(reopened)[.nodes]
    #expect(rows.map(\.title) == ["Relay", "New", "External", "Path"])
    #expect(reopened.servers.map(\.id) == lib.servers.map(\.id))
    #expect(reopened.groups.first?.id == lib.groups.first?.id)
    #expect(reopened.chains.first?.exit == .personal(link.id))
    #expect(reopened.chains.first?.relay == .personal(lib.servers[0].id))
    #expect(reopened.servers.allSatisfy { $0.yaml.contains("mockSecret") })
    let original = try Data(contentsOf: root.appending(path: "personal.json"))
    let tampered = original.dropLast()
    try tampered.write(to: root.appending(path: "personal.json"))
    #expect(throws: (any Error).self) { try PersonalFiles(directory: root).load() }
}

@Test func personalChoiceAcrossAmbiguousDefaults() throws {
    let a = UUID(), b = UUID()
    let group = "{name: Personal, type: select, include-all-proxies: true, default-selected: Same}"
    let lib = try PersonalEditor.applying(.resource(.fragment(.groups, nil, group), sources:[a,b]), to: PersonalLibrary())
    let node = try PersonalEditor.draft(.nodes, yaml: "{name: Same, type: http}", fields: [:])
    let catalog = try PersonalCatalog(lib, document: PersonalEditor.document(lib),
        sources:[a:"Alpha",b:"Beta"], external:[a:[node],b:[node]])
    let personal = try #require(catalog.groups.first)
    #expect(personal.currentID == nil)
    var state = SessionState()
    let selection = ProxySelection(profile: state.mockProfile, groups: catalog.groups, state: state)
    selection.choose(personal.members[0].id, in: personal.id, state: &state)
    let after = try PersonalCatalog(lib, document: PersonalEditor.document(lib),
        sources:[a:"Alpha",b:"Beta"], external:[b:[node]])
    let refreshed = ProxySelection(profile: state.mockProfile, groups: after.groups, state: state)
    #expect(refreshed.selected(after.groups[0]) == nil)
    #expect(refreshed.selectionLabel(after.groups[0]) == "请重新选择")
}

@Test func personalRuleCompositionAndFallback() throws {
    var rule = PersonalRule()
    rule.name = "Development"
    rule.exit = .node(source: UUID(), name: "Office")
    #expect(rule.issue != nil)
    rule.processes = ["Editor", "/Applications/Test App/bin"]
    rule.addresses = ["dev.example", "*.test.example", "192.0.2.1", "2001:db8::1"]
    rule.ports = "22/443/8000-8010"
    rule.transport = .tcp
    #expect(rule.issue == nil)
    var disabled = rule.copy()
    disabled.enabled = false
    for mode in RoutingMode.allCases {
        let plan = RulePlan([disabled, rule], paused: false, mode: mode)
        #expect(plan.personal == [rule])
        #expect(plan.tail == (mode == .rule ? .configuration : mode == .global ? .global : .direct))
        #expect(throws: SourceIssue.self) { try plan.prefix { _ in nil } }
        let entry = try #require(plan.prefix { _ in "Office A" }.first)
        #expect(entry.id == rule.id)
        #expect(entry.text == "AND,((OR,((PROCESS-NAME,Editor),(PROCESS-PATH,/Applications/Test App/bin))),(OR,((DOMAIN,dev.example),(DOMAIN-WILDCARD,*.test.example),(IP-CIDR,192.0.2.1/32),(IP-CIDR,2001:db8::1/128))),(DST-PORT,22/443/8000-8010),(NETWORK,TCP)),Office A")
        #expect(RulePlan([rule], paused: true, mode: mode).personal.isEmpty)
    }
    for item in ["https://test.example","192.0.2.999","*.","a,b","foo),DIRECT","192.0.2.1/33"] {
        rule.addresses = [item]
        #expect(rule.issue != nil)
    }
    rule.addresses = []
    rule.ports = "443-80"
    #expect(rule.issue != nil)
    #expect(PersonalRule.values("one； two\n three;") == ["one","two","three"])
}

@Test func personalRuleCoverageAndProtection() throws {
    let lib = try PersonalEditor.applying(server("Office"), to: PersonalLibrary())
    let id = lib.endpoints[0]
    var a = PersonalRule()
    a.name = "First"
    a.exit = .personal(id)
    a.processes = ["Safari"]
    var b = a.copy()
    b.addresses = ["dev.example"]
    b.exit = .reject
    #expect(RuleCoverage.warnings([a,b])[b.id]?.complete == true)
    #expect(RuleCoverage.warnings([b,a])[a.id]?.complete == false)
    var partial = b.copy()
    partial.ports = "443"
    let earlier = RuleCoverage.warnings([partial, a, b], only: b.id)
    #expect(earlier.count == 1 && earlier[b.id]?.earlier == a.id && earlier[b.id]?.complete == true)
    #expect(RuleCoverage.warnings([partial, a, b], only: partial.id).isEmpty)
    var group = PersonalRule()
    group.members = [partial, b]
    #expect(RuleCoverage.warnings([group], only: b.id)[b.id]?.complete == false)
    group.enabled = false
    #expect(RuleCoverage.warnings([group], only: b.id).isEmpty)
    a.ports = "80-90"
    b.ports = "443"
    #expect(RuleCoverage.warnings([a,b]).isEmpty)
    a.enabled = false
    a.ports = ""
    #expect(RuleCoverage.warnings([a,b]).isEmpty)
    #expect(throws: SourceIssue.self) { try lib.replacingRules([a,a]) }
    let next = try lib.replacingRules([b,a])
    #expect(throws: SourceIssue.self) { try PersonalEditor.applying(.remove(id), to: next) }
    let renamed = try PersonalEditor.applying(server("Renamed", index: 0), to: next)
    #expect(renamed.rules == [b,a])
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let store = PersonalFiles(directory: url)
    let digest = try store.save(lib, expected: nil)
    #expect(try store.load().0.rules.isEmpty)
    _ = try store.save(renamed, expected: digest)
    #expect(try store.load().0.rules == [b,a])
    #expect(throws: SourceIssue.self) { try store.save(next, expected: digest) }
}

@Test func ruleCoverageAcrossDimensions() throws {
    var first = PersonalRule()
    first.name = "Wide"
    first.exit = .direct
    first.ports = "83-90/80-82/85"
    first.processes = ["Safari"]
    var later = first.copy()
    later.processes = ["safari"]
    later.ports = "80-90"
    later.exit = .reject
    later.transport = .tcp
    func warning() -> Bool? { RuleCoverage.warnings([first, later])[later.id]?.complete }
    for (a,b,expected) in [
        ("*.corp.example", "Git.Dev.Corp.example", true as Bool?),
        ("*.corp.example", "*.dev.corp.example", true),
        ("*.corp.example", "corp.example", nil),
        ("*.corp.example", "badcorp.example", nil),
        ("example.org","*.example.org",nil),
        ("git.example.org","*.example.org",false),
        ("192.0.2.0/25","192.0.2.127",true),
        ("192.0.2.0/25","192.0.2.128",nil),
        ("192.0.2.0/25","192.0.2.0/24",false),
        ("2001:db8::/33","2001:db8:7fff::1",true),
        ("2001:db8::/33","2001:db8:8000::1",nil),
        ("0.0.0.0/0","2001:db8::",nil)
    ] {
        first.addresses = [a]
        later.addresses = [b]
        #expect(warning() == expected)
    }
    first.addresses = ["*.test.example"]
    later.addresses = ["git.test.example", "other.example"]
    #expect(warning() == false)
    later.addresses.removeLast()
    #expect(warning() == true)
    first.transport = .udp
    #expect(warning() == nil)
    first.transport = .tcp
    first.ports = "80-82/84-90"
    #expect(warning() == false)
    first.enabled = false
    #expect(warning() == nil)
}

@Test func ruleExitIdentityAndStaleWrite() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = PersonalFiles(directory: root)
    let a = UUID(), b = UUID()
    var one = PersonalRule()
    one.name = "SensitiveExample"
    one.addresses = ["staff.example"]
    one.exit = .node(source: a, name: "Same")
    var two = one.copy()
    two.exit = .node(source: b, name: "Same")
    let library = try PersonalLibrary().replacingRules([two,one])
    let plan = RulePlan(library.rules, paused: false, mode: .direct)
    let prefix = try plan.prefix { $0 == one.exit ? "Office (A)" : "Office (B)" }
    #expect(prefix.map(\.text) == ["DOMAIN,staff.example,Office (B)", "DOMAIN,staff.example,Office (A)"])
    #expect(throws: SourceIssue.self) { try plan.prefix { _ in "DIRECT" } }
    #expect(throws: SourceIssue.self) { try plan.prefix { _ in "Office,DIRECT" } }
    let digest = try files.save(library, expected: nil)
    let url = root.appending(path: "personal-rules.json")
    let original = try Data(contentsOf: url)
    for value in [one.name,"staff.example",a.uuidString] { #expect(original.range(of: Data(value.utf8)) != nil) }
    let restored = try files.load().0
    #expect(restored.rules == [two,one])
    #expect(throws: (any Error).self) { try files.save(library, expected: Data()) }
    #expect(digest == (try files.load()).1)
    #expect(try Data(contentsOf: url) == original)
}

@Test func ruleGroupAndChainKeepIdentity() throws {
    var lib = try PersonalEditor.applying(server("First"), to: PersonalLibrary())
    lib = try PersonalEditor.applying(server("Second"), to: lib)
    let path = PersonalLibrary.Chain(name: "Path", relay: lib.endpoints[0], exit: lib.endpoints[1])
    lib = try PersonalEditor.applying(.chain(path), to: lib)
    lib = try PersonalEditor.applying(.resource(.fragment(.groups, nil,
        "{name: Group, type: select, proxies: [First]}")), to: lib)
    var disabled = PersonalRule()
    disabled.name = "Group"
    disabled.processes = ["App"]
    disabled.exit = .personal(lib.groups[0].id)
    disabled.enabled = false
    var enabled = disabled.copy()
    enabled.enabled = true
    enabled.exit = .personal(path.id)
    lib = try lib.replacingRules([enabled, disabled])
    #expect(throws: SourceIssue.self) { try PersonalEditor.applying(.remove(path.id), to: lib) }
    #expect(throws: SourceIssue.self) { try PersonalEditor.applying(.remove(lib.groups[0].id), to: lib) }
    lib = try lib.replacingRules([])
    lib = try PersonalEditor.applying(.remove(path.id), to: lib)
    #expect(throws: SourceIssue.self) { try lib.replacingRules([enabled]) }
}

@Test func globalPersonalChainWithoutConfiguration() throws {
    var library = try PersonalEditor.applying(server("Relay"), to: PersonalLibrary())
    library = try PersonalEditor.applying(server("Office"), to: library)
    let chain = PersonalLibrary.Chain(name: "Two hops", relay: library.endpoints[0], exit: library.endpoints[1])
    library = try PersonalEditor.applying(.chain(chain), to: library)
    library = try PersonalEditor.applying(.resource(.fragment(.groups, nil,
        "{name: OfficeGroup, type: select, proxies: [Two hops, Office]}")), to: library)
    let catalog = try PersonalCatalog(library, document: PersonalEditor.document(library))
    let group = try #require(catalog.groups.first)
    var state = SessionState()
    let selection = ProxySelection(profile: "", groups: catalog.groups, state: state)
    let id = "group:" + group.id
    let route = GlobalRoute(selection: selection, sources: [], library: catalog, primary: nil, pin: id)
    #expect(route.automatic == nil)
    #expect(route.apply(to: &state))
    #expect(state.mockProfile.isEmpty && state.globalExits?[""] == id)
    #expect(route.result.label == "Two hops")
    #expect(route.protects(PersonalLibrary.key(chain.id)))
    #expect(route.protects(group.id))
    #expect(route.resolve(PersonalLibrary.key(library.endpoints[1])).label == "Office")
    #expect(RulePlan([], paused: true, mode: .global, global: route).globalTarget == id)
}

@Test func directChainReferencesStayPrivateAndRepairable() throws {
    var library = PersonalLibrary()
    let source = UUID()
    let link = PersonalLibrary.Link(source: source, original: "Relay", name: "Alias")
    library.links = [link]
    var chain = PersonalLibrary.Chain(name: "Path", relay: .node(source, "Relay"), exit: .personal(link.id))
    #expect(throws: SourceIssue.self) { try PersonalEditor.applying(.chain(chain), to: library) }
    chain.exit = .node(source, "Exit")
    library = try PersonalEditor.applying(.chain(chain), to: library)
    let restored = try JSONDecoder().decode(PersonalLibrary.self, from: JSONEncoder().encode(library))
    #expect(restored.chains.first?.hops == chain.hops)
    #expect(restored.endpoints == [link.id])
    let catalog = PersonalCatalog(restored, document: try PersonalEditor.document(restored))
    #expect(catalog.missing.contains(chain.id))
    #expect(catalog.endpoint(chain.exit)?.name == "Exit")
    #expect(try JSONDecoder().decode(PersonalLibrary.Hop.self, from: JSONEncoder().encode(link.id)) == .personal(link.id))
}
