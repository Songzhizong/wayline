import Foundation
import Testing
import WaylineApplication
import WaylineDomain
@testable import WaylineBridgeMihomo
import WaylineRuntimeAPI
import Yams
@testable import WaylinePersistence

private func root(_ input: RuntimeConfiguration) throws -> Node {
    let candidate = try MihomoCompiler.compile(input)
    return try YAML.parse(String(decoding: candidate.yaml, as: UTF8.self))
}

@Test func measurementSkipsInvalidNodeWithoutRelaxingRuntimeCompilation() throws {
    let doc = try compilationDocument("""
    proxies:
      - {name: Good, type: http, server: good.example.org, port: 443, ca: ignored}
      - {name: Bad, type: ssh, server: bad.example.org, port: 22, private-key: example.pem}
    """)
    let catalog = ConfigurationCatalog(doc, label: "A")
    let good = try #require(catalog.node(named: "Good")?.id)
    let bad = try #require(catalog.node(named: "Bad")?.id)
    let selection = ProxySelection(profile: "", groups: [], state: .init())
    let route = GlobalRoute(selection: selection, sources: [catalog], library: nil, primary: nil, pin: nil)
    let library = PersonalLibrary()
    let plan = try ConfigurationComposer.compose(route: route, preview: nil, rules: nil, library: library,
                                                 personal: nil, paused: true, mode: .direct, measurementNodes: [good, bad])
    let input = RuntimeConfiguration(configuration: plan, documents: [doc.id: doc], library: library,
                                     settings: .init(), target: .localOnly)
    #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(input) }
    let output = try MihomoBridge.measurementPlan(input)
    let adapters = try MeasurementAdapters(output)
    #expect(adapters.independent(good)?.contains("good.example.org") == true)
    #expect(output.names.forward[bad] == nil)
    #expect(!String(decoding: output.yaml, as: UTF8.self).contains("bad.example.org"))
}

@Test func compiledAliasAndChainKeepStandaloneExit() throws {
    let source = try compilationDocument("proxies: [{name: Relay, type: socks5, server: relay.invalid, port: 1080}]")
    var library = PersonalLibrary()
    let link = PersonalLibrary.Link(source: source.id, original: "Relay", name: "Alias")
    let server = PersonalLibrary.Entry(yaml: "{name: Exit, type: socks5, server: exit.invalid, port: 1080}")
    let chain = PersonalLibrary.Chain(name: "Chain", relay: link.id, exit: server.id)
    let group = PersonalLibrary.Entry(yaml: "{name: Work, type: select, proxies: [Exit, Chain], default-selected: Chain}")
    library.links = [link]
    library.servers = [server]
    library.chains = [chain]
    library.groups = [group]
    let input = try compilationInput(others: [source], library: library, mode: .global,
                                     pin: "group:" + PersonalLibrary.key(group.id))
    let result = try MihomoCompiler.compile(input)
    let node = try YAML.parse(String(decoding: result.yaml, as: UTF8.self))
    let relay = try result.names.resolve(PersonalLibrary.key(link.id))
    let exit = try result.names.resolve(PersonalLibrary.key(server.id))
    let route = try result.names.resolve(PersonalLibrary.key(chain.id))
    #expect(result.names.reverse[relay]?.count == 2)
    let proxies = try #require(node["proxies"]?.sequence)
    #expect(proxies.count == 3)
    #expect(proxies.first { $0["name"]?.string == route }?["dialer-proxy"]?.string == relay)
    #expect(proxies.first { $0["name"]?.string == exit }?["dialer-proxy"] == nil)
    let work = try #require(node["proxy-groups"]?.sequence?.first)
    #expect(work["proxies"]?.array(of: String.self) == [exit, route])
    #expect(work["default-selected"]?.string == route)
    #expect(work["empty-fallback"]?.string == "REJECT")
}

@Test func compiledInlinePoolScopedFilteringAndRules() throws {
    let source = try compilationDocument("""
    proxy-providers:
      All:
        type: inline
        override: {additional-prefix: "Prefix-", udp: true, proxy-name: [{pattern: US, target: USA}]}
        payload:
          - {name: US, type: socks5, server: us.invalid, port: 1080}
          - {name: HK, type: socks5, server: hk.invalid, port: 1080}
    proxy-groups:
      - {name: West, type: select, use: [All], filter: "^Prefix-USA$"}
      - {name: Globe, type: select, use: [All]}
    rule-providers:
      Sites: {type: inline, behavior: domain, payload: [example.invalid]}
    rules: ['RULE-SET,Sites,West', 'MATCH,Globe']
    """)
    let node = try root(compilationInput(source))
    let pools = try #require(node["proxy-providers"]?.mapping)
    #expect(pools.count == 2)
    let subset = try #require(pools.first { $0.value["payload"]?.sequence?.count == 1 })
    let member = try #require(subset.value["payload"]?.sequence?.first)
    #expect(member["server"]?.string == "us.invalid")
    #expect(pools.allSatisfy { $0.value["override"]?["udp"]?.bool == true })
    #expect(member["udp"] == nil)
    #expect(member["name"]?.string?.hasPrefix("wl_n_") == true)
    #expect(node["proxy-groups"]?.sequence?.allSatisfy { $0["filter"] == nil } == true)
    let rule = try #require(node["rule-providers"]?.mapping?.first)
    #expect(node["rules"]?.sequence?.first?.string?.contains(rule.key.string ?? "") == true)
}

@Test func compiledDialerAndFingerprint() throws {
    let source = try compilationDocument("""
    proxies:
      - {name: Middle, type: http, server: relay.invalid, port: 80}
      - {name: Terminal, type: trojan, server: end.invalid, port: 443, password: dummy, dialer-proxy: Middle}
    rules: ['MATCH,Terminal']
    """)
    var settings = AppSettings()
    settings.kernel.fingerprint = .safari
    let node = try root(compilationInput(source, settings: settings))
    let proxies = try #require(node["proxies"]?.sequence)
    let end = try #require(proxies.first { $0["type"]?.string == "trojan" })
    let middle = try #require(proxies.first { $0["type"]?.string == "http" })
    #expect(end["client-fingerprint"]?.string == "safari")
    #expect(middle["client-fingerprint"] == nil)
    #expect(end["dialer-proxy"]?.string == middle["name"]?.string)
}

@Test func compiledStaticFingerprintOptions() throws {
    func proxy(_ type: String, _ options: String, automatic: Bool = false) throws -> Node {
        let source = try compilationDocument("""
        proxies:
          - {name: A, type: \(type), server: example.org, port: 443, \(options)}
        rules: ['MATCH,A']
        """)
        var settings = AppSettings()
        settings.kernel.fingerprint = automatic ? .automatic : .safari
        let node = try root(compilationInput(source, settings: settings))
        return try #require(node["proxies"]?.sequence?.first)
    }
    for key in ["CLIENT-FINGERPRINT", "client_fingerprint"] {
        let node = try proxy("trojan", "password: dummy, \(key): chrome")
        #expect(node[key]?.string == "chrome")
        #expect(node["client-fingerprint"] == nil)
    }
    let explicit = try proxy("trojan", "password: dummy, client_fingerprint: safari, client-fingerprint: chrome")
    #expect(explicit["client-fingerprint"]?.string == "chrome")
    let uuid = "uuid: 00000000-0000-4000-8000-000000000001"
    for options in ["TLS: true", "tls: 1", "tls: -2", "tls: 18446744073709551615", "TLS: false, tls: true"] {
        let node = try proxy("vless", "\(uuid), \(options)")
        #expect(node["client-fingerprint"]?.string == "safari", "\(options)")
    }
    for options in ["TLS: false", "tls: 0", "TLS: true, tls: false", "tls: 'true'", "tls: '1'", "tls: yes", "tls: on"] {
        let node = try proxy("vmess", "\(uuid), cipher: auto, alterId: 0, \(options)")
        #expect(node["client-fingerprint"] == nil, "\(options)")
    }
    let automatic = try proxy("vless", "\(uuid), TLS: 1", automatic: true)
    #expect(automatic["client-fingerprint"] == nil)
}

@Test func compiledProxyRejectsExternalDependencies() throws {
    let file = try compilationDocument("proxy-providers: {Remote: {type: file, path: providers/demo.yaml}}")
    let input = try compilationInput(file)
    #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(input) }
}

@Test func compiledProxyRejectsAmbiguousPoolAndUnsafeGroup() throws {
    let pool = try compilationDocument("""
    proxy-providers:
      Pool:
        type: inline
        override: {proxy-name: [{pattern: US, target: HK}]}
        payload:
          - {name: US, type: http, server: us.invalid, port: 80}
          - {name: HK, type: http, server: hk.invalid, port: 80}
    """)
    let unsafe = try compilationDocument("""
    proxies: [{name: Node, type: socks5, server: node.invalid, port: 1080}]
    proxy-groups: [{name: Auto, type: url-test, proxies: [Node], url: https://user@example.org/}]
    """)
    let explicitFallback = try compilationDocument("""
    proxies: [{name: Node, type: socks5, server: node.invalid, port: 1080}]
    proxy-groups: [{name: Group, type: select, proxies: [Node], empty-fallback: DIRECT}]
    """)
    _ = try root(compilationInput(explicitFallback))
    for (source, code) in [(pool, "duplicate_pool_member"), (unsafe, "invalid_group")] {
        let input = try compilationInput(source)
        do {
            _ = try MihomoCompiler.compile(input)
            Issue.record("应阻止不安全的策略组或集合")
        } catch let issue as CompilationDiagnostic {
            #expect(issue.code == code)
        }
    }
}

@Test func compiledInlinePoolAppliesEffectiveDialer() throws {
    let source = try compilationDocument("""
    proxies: [{name: Relay, type: http, server: relay.invalid, port: 8080}]
    proxy-providers:
      Routes:
        type: inline
        override: {dialer-proxy: Relay}
        payload: [{name: Server, type: socks5, server: node.invalid, port: 1080}]
    proxy-groups: [{name: Group, type: select, use: [Routes]}]
    """)
    let node = try root(compilationInput(source))
    let relay = try #require(node["proxies"]?.sequence?.first?["name"]?.string)
    let member = try #require(node["proxy-providers"]?.mapping?.first?.value["payload"]?.sequence?.first)
    #expect(member["dialer-proxy"]?.string == relay)
}

@Test func compiledChainAcrossSourcesKeepsOrderAndIdentity() throws {
    let a = try compilationDocument("proxies: [{name: Same, type: socks5, server: first.invalid, port: 1080}]")
    let b = try compilationDocument("proxies: [{name: Same, type: socks5, server: last.invalid, port: 1080}]")
    var library = PersonalLibrary()
    let chain = PersonalLibrary.Chain(name: "Path", relay: .node(a.id, "Same"), exit: .node(b.id, "Same"))
    library.chains = [chain]
    let key = PersonalLibrary.key(chain.id)
    let result = try MihomoCompiler.compile(compilationInput(others: [a, b], library: library, mode: .global, pin: key))
    let node = try YAML.parse(String(decoding: result.yaml, as: UTF8.self))
    let proxies = try #require(node["proxies"]?.sequence)
    let route = try result.names.resolve(key)
    let path = try #require(proxies.first { $0["name"]?.string == route })
    #expect(path["server"]?.string == "last.invalid")
    #expect(path["dialer-proxy"]?.string == proxies.first { $0["server"]?.string == "first.invalid" }?["name"]?.string)
}

@Test func internalDialAttributionRequiresTheInstalledRelayAndDestination() throws {
    let middle = PersonalLibrary.Entry(yaml: "{name: Relay, type: socks5, server: relay.invalid, port: 1080}")
    let server = PersonalLibrary.Entry(yaml: "{name: Exit, type: socks5, server: exit.invalid, port: 1080}")
    let first = PersonalLibrary.Chain(name: "First", relay: middle.id, exit: server.id)
    let second = PersonalLibrary.Chain(name: "Second", relay: middle.id, exit: server.id)
    let key = PersonalLibrary.key
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    func active(_ chains: [PersonalLibrary.Chain]) throws -> MihomoBridge.Active {
        var library = PersonalLibrary()
        library.servers = [middle, server]
        library.chains = chains
        let group = PersonalLibrary.Entry(yaml: "{name: Work, type: select, proxies: [" +
            chains.map(\.name).joined(separator: ", ") + "]}")
        library.groups = [group]
        let input = try compilationInput(library: library, mode: .global, pin: "group:" + key(group.id))
        let regions = RuntimeConfiguration(configuration: input.configuration, documents: input.documents,
            library: library, settings: input.settings, target: input.target,
            outletRegions: [key(middle.id): .country("HK"), key(server.id): .country("US")])
        let candidate = try MihomoBridge.Candidate(regions, profile: "test",
            labels: [key(middle.id): "Relay", key(server.id): "Exit"])
        return .init(candidate: candidate, controller: .init(socketPath: "", pid: 0),
            status: .init(session: UUID(), revision: UUID(), mode: .global, listeners: .init(),
                          udp: false, profile: "test", since: date, sessionStarted: date),
            grantTermination: nil, generation: 1, dnsVersion: nil, rules: [:], mixedCounters: [])
    }
    let live = try active([first])
    let relay = try live.candidate.output.names.resolve(key(middle.id))
    func observe(_ state: MihomoBridge.Active, type: String = "Inner", host: String = "EXIT.invalid.",
                 port: String = "1080", path: [String]? = nil, rule: String = "", inbound: String = "",
                 age: TimeInterval = 1) -> Connection {
        let metadata = MihomoController.Metadata(network: "tcp", type: type, sourceIP: "", destinationIP: "",
            sourcePort: "0", destinationPort: port, inboundPort: "0", inboundName: inbound, host: host,
            process: "", processPath: "", sniffHost: "")
        let item = MihomoController.Connection(id: UUID(), start: date.addingTimeInterval(age).ISO8601Format(),
            rule: rule, rulePayload: "", chains: path ?? [relay], upload: 0, download: 0, metadata: metadata)
        return MihomoBridge.observe(item, state, date: date, processes: .init())
    }
    let row = observe(live)
    #expect(row.process.label == "Wayline 内核" && row.process.name == nil && row.isInternal)
    #expect(row.origin == .kernel && row.rule == "代理链中转" && row.ruleID == nil)
    #expect(row.exit.name == "Relay" && row.exit.region == .country("HK"))
    #expect(row.relayPaths == [.init(chain: "First", finalNode: "Exit", region: .country("US"))])
    let external = observe(live, type: "HTTP")
    #expect(!external.isInternal && external.relayPaths.isEmpty && external.rule == "未知")
    #expect(external.process.key != row.process.key)
    for unknown in [observe(live, host: "other.invalid"), observe(live, port: "443"),
                    observe(live, path: ["other"]), observe(live, age: -1), observe(live, inbound: "Wayline")] {
        #expect(unknown.isInternal && unknown.relayPaths.isEmpty && unknown.rule == "内部连接")
    }
    let probe = observe(live, rule: "Match")
    #expect(probe.rule == "Match" && probe.relayPaths.isEmpty && probe.isInternal)
    let ambiguous = observe(try active([first, second]))
    #expect(Set(ambiguous.relayPaths.compactMap(\.chain)) == ["First", "Second"])
}

@Test func templateAndTransportOptionsReachMihomo() throws {
    let text = """
    template: &base {type: vless, server: server.example.org, port: 443, uuid: sample, smux: {enabled: true}}
    override: &override {port: 8443, tls: true}
    proxies:
      - {<<: [*base, *override], name: NodeA, client-fingerprint: randomized}
      - {<<: *base, name: NodeB, port: 9443, network: ws, ws-opts: {headers: {Host: example.org}}}
    proxy-groups:
      - {name: Test, type: select, include-all-proxies: true, filter: '(?i)^nodeB$\u{60}^Node[A-Z]$', default-selected: Missing}
    rules: ['MATCH,Test']
    """
    _ = try SubscriptionPayload(data: Data(text.utf8)).validate()
    let source = try compilationDocument(text)
    let yaml = try root(compilationInput(source))
    let nodes = try #require(yaml["proxies"]?.sequence)
    let first = try #require(nodes.first { $0["port"]?.string == "443" })
    let second = try #require(nodes.first { $0["port"]?.string == "9443" })
    #expect(first["tls"]?.bool == true)
    #expect(first["client-fingerprint"]?.string == "randomized")
    #expect(second["smux"]?["enabled"]?.bool == true)
    #expect(yaml["proxy-groups"]?[0]?["default-selected"]?.string == first["name"]?.string)
    let order = try [first, second, second].map { try #require($0["name"]?.string) }
    #expect(yaml["proxy-groups"]?[0]?["proxies"]?.array(of: String.self) == order)
    #expect(try #require(NameExpression("^Node([A-Z])")).replacing("NodeB", with: "Group-$1") == "Group-B")
}

@Test func stagedProviderDependenciesAreIsolated() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let profile = try compilationDocument("""
    proxy-providers:
      Pool: {type: http, url: https://example.org/pool, interval: 3600, filter: '^Node.*', health-check: {enable: true, url: http://cp.cloudflare.com/generate_204}}
    proxy-groups: [{name: Use, type: select, use: [Pool]}]
    rule-providers:
      Sites: {type: file, format: text, path: ./rules.txt, behavior: domain}
    rules: ['RULE-SET,Sites,Use', 'MATCH,REJECT']
    """)
    let plan = try compilationInput(profile).configuration
    let directory = folder.appending(path: profile.id.uuidString + "/Providers")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appending(path: "rules.txt")
    try Data("# test\nexample.org\n".utf8).write(to: file)
    let doc = try RuntimeProviders.stage(profile, plan: plan, root: folder)
    let runtime = try root(compilationInput(doc))
    let pool = try #require(runtime["proxy-providers"]?.mapping?.first?.value)
    #expect(pool["type"]?.string == "http")
    #expect(pool["health-check"]?["url"]?.string == "http://cp.cloudflare.com/generate_204")
    #expect(pool["url"]?.string == "https://example.org/pool" && pool["path"] == nil)
    let rules = try #require(runtime["rule-providers"]?.mapping?.first?.value)
    #expect(rules["type"]?.string == "file" && rules["path"]?.string == "rules.txt")
    #expect(rules["wayline-directory"]?.string == doc.providerDirectory.map { $0 + "/Providers" })
    #expect(rules["payload"] == nil)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: folder)
    #expect(throws: Subscription.Failure.self) { try RuntimeProviders.read(root: folder, id: profile.id, path: "rules.txt") }
}

@Test func personalGroupsCanReferenceOtherGroupsWithoutCycles() throws {
    var library = PersonalLibrary()
    for (kind, yaml) in [
        (ResourceKind.nodes, "{name: Sample, type: snell, server: example.org, port: 443, psk: sample}"),
        (.groups, "{name: First, type: select, proxies: [Sample]}"),
        (.groups, "{name: Second, type: select, proxies: [First, REJECT]}")
    ] {
        library = try PersonalEditor.applying(.resource(.fragment(kind, nil, yaml)), to: library)
    }
    let pin = "group:" + PersonalLibrary.key(library.groups[1].id)
    let yaml = try root(compilationInput(library: library, mode: .global, pin: pin))
    #expect(yaml["proxy-groups"]?.sequence?.count == 2)
    #expect(yaml["proxies"]?[0]?["type"]?.string == "snell")
    #expect(throws: (any Error).self) {
        try PersonalEditor.applying(.resource(.fragment(.groups, 0, "{name: First, type: select, proxies: [Second]}")), to: library)
    }
}

@Test(arguments: [PersonalLibrary.Chain.Mode.fallback, .automatic])
func multiRelayCompilesFullPaths(_ mode: PersonalLibrary.Chain.Mode) async throws {
    let a = try compilationDocument("proxies: [{name: Same, type: http, server: first.invalid, port: 8080}]")
    let b = try compilationDocument("proxies: [{name: Same, type: http, server: second.invalid, port: 8080}]")
    let exit = PersonalLibrary.Entry(yaml: "{name: Exit, type: socks5, server: exit.invalid, port: 1080}")
    var library = PersonalLibrary()
    library.servers = [exit]
    var chain = PersonalLibrary.Chain(name: "Path", relay: .node(b.id, "Same"), exit: .personal(exit.id))
    chain.configure(mode, additional: [.node(a.id, "Same")])
    if mode == .automatic { chain.testAddress = "https://example.org/check" }
    library.chains = [chain]
    let restored = try JSONDecoder().decode(PersonalLibrary.self, from: JSONEncoder().encode(library))
    #expect(restored.chains.first?.relays == chain.relays)
    #expect(restored.chains.first?.mode == mode)
    let key = PersonalLibrary.key(chain.id)
    let input = try compilationInput(others: [a,b], library: restored, mode: .global, pin: key)
    let result = try MihomoCompiler.compile(input)
    let root = try YAML.parse(String(decoding: result.yaml, as: UTF8.self))
    let group = try #require(root["proxy-groups"]?.sequence?.first)
    let paths = try #require(group["proxies"]?.array(of: String.self))
    #expect(group["type"]?.string == mode.rawValue)
    #expect(group["url"]?.string == (chain.testAddress ?? KernelSettings.SpeedTest.defaultURL))
    #expect(group["empty-fallback"]?.string == "REJECT")
    #expect(group["lazy"]?.bool == false)
    #expect(paths.count == 2)
    #expect(paths == result.names.chains[key]?.paths.map(\.name))
    let proxies = try #require(root["proxies"]?.sequence)
    for (path, host) in zip(paths, ["second.invalid", "first.invalid"]) {
        let node = try #require(proxies.first { $0["name"]?.string == path })
        #expect(node["server"]?.string == "exit.invalid")
        #expect(node["dialer-proxy"]?.string == proxies.first { $0["server"]?.string == host }?["name"]?.string)
        #expect(result.names.reverse[path] == [key])
        #expect(!result.names.forward.values.contains(path))
    }
    #expect(result.dialerEndpoints.map(\.id) == [key,key])
    let manual = try MihomoCompiler.compile(input, measurement: true)
    let manualRoot = try YAML.parse(String(decoding: manual.yaml, as: UTF8.self))
    #expect(manualRoot["proxy-groups"]?.sequence?.first?["type"]?.string == "select")
    #expect(manual.names.chains == result.names.chains)
    let adapters = try MeasurementAdapters(manual)
    for (path, host) in zip(paths, ["second.invalid", "first.invalid"]) {
        let request = try YAML.parse(adapters.path(path))
        #expect(request.sequence?.count == 2)
        #expect(request[0]?["name"]?.string == path)
        #expect(request[0]?["dialer-proxy"]?.string == request[1]?["name"]?.string)
        #expect(request[1]?["server"]?.string == host)
    }
    #expect(adapters.independent(key) == nil)
    let relays = try #require(input.configuration.dependencies[key]).dropLast()
    let target = "https://example.org/test?source=manual"
    var sampled = [String]()
    let response = try await result.names.measureChain(key, address: target) { path in
        sampled.append(path)
        return ChainMeasurement(relayMS: nil, exitMS: nil, responseMS: path == paths[0] ? 50 : 10)
    }
    #expect(sampled == paths)
    #expect(response.responses == Dictionary(uniqueKeysWithValues: zip(relays, [50, 10])))
    #expect(response.responseMS == (mode == .fallback ? 50 : 10))
    let recovered = try await result.names.measureChain(key, address: target) { path in
        ChainMeasurement(relayMS: nil, exitMS: nil, responseMS: path == paths[1] ? 15 : nil)
    }
    #expect(recovered.responseMS == 15)
    let timeout = try await result.names.measureChain(key, address: target) { path in
        ChainMeasurement(relayMS: path == paths[0] ? 32 : 90, exitMS: nil, responseMS: nil, timedOut: path == paths[0])
    }
    #expect(timeout.responseMS == nil && timeout.timedOut && timeout.relayMS == 32)
    var hidden = result.names
    hidden.hideHealthDependencies([key])
    await #expect(throws: RuntimeFailure.unavailable) {
        try await hidden.measureChain(key, address: target) { _ in
            Issue.record("Hidden health dependencies must not be probed")
            throw RuntimeFailure.invalid
        }
    }

    let partial = try compilationInput(others: [a], library: library, mode: .global, pin: key)
    #expect(try MihomoCompiler.compile(partial).names.chains[key]?.paths.map(\.name) == [paths[1]])
    #expect(throws: (any Error).self) { try compilationInput(library: library, mode: .global, pin: key) }
}

@Test func multiRelayRejectsAliasesAndProtectsBackups() throws {
    var library = PersonalLibrary()
    let source = UUID()
    let alias = PersonalLibrary.Link(source: source, original: "Relay", name: "Alias")
    library.links = [alias]
    let exit = PersonalLibrary.Entry(yaml: "{name: Exit, type: http, server: exit.invalid, port: 80}")
    library.servers = [exit]
    var path = PersonalLibrary.Chain(name: "Path", relay: .node(source, "Relay"), exit: .personal(exit.id))
    path.configure(.fallback, additional: [.personal(alias.id)])
    #expect(throws: SourceIssue.self) { try PersonalEditor.applying(.chain(path), to: library) }
    path.relay = .node(source, "Other")
    library = try PersonalEditor.applying(.chain(path), to: library)
    #expect(throws: SourceIssue.self) { try PersonalEditor.applying(.remove(alias.id), to: library) }
    path.exit = .node(source, "Relay")
    #expect(throws: SourceIssue.self) { try PersonalEditor.applying(.chain(path), to: library) }
}

@Test func sshPersonalRuleCompilesFixedChainAndGuardsUDP() throws {
    let a = PersonalLibrary.Entry(yaml: """
    name: A
    type: ssh
    server: relay.example.org
    port: 22
    username: example
    password: example
    host-key: ["\(sshHost)"]
    """)
    let b = PersonalLibrary.Entry(yaml: """
    name: B
    type: ssh
    server: exit.example.org
    port: 22
    username: example
    host-key: ["\(sshHost)"]
    private-key: |
      -----BEGIN OPENSSH PRIVATE KEY-----
      synthetic
      -----END OPENSSH PRIVATE KEY-----
    """)
    let chain = PersonalLibrary.Chain(name: "SSH", relay: a.id, exit: b.id)
    var library = PersonalLibrary()
    library.servers = [a, b]
    library.chains = [chain]
    var rule = PersonalRule()
    rule.name = "Example"
    rule.addresses = ["192.0.2.0/24"]
    rule.exit = .personal(chain.id)
    library = try library.replacingRules([rule])
    let result = try MihomoCompiler.compile(compilationInput(library: library, mode: .direct))
    let node = try YAML.parse(String(decoding: result.yaml, as: UTF8.self))
    let proxies = try #require(node["proxies"]?.sequence)
    let relay = try result.names.resolve(PersonalLibrary.key(a.id))
    let exit = try result.names.resolve(PersonalLibrary.key(b.id))
    let name = try result.names.resolve(PersonalLibrary.key(chain.id))
    let chained = try #require(proxies.first { $0["name"]?.string == name })
    #expect(chained["dialer-proxy"]?.string == relay)
    #expect(chained["private-key"]?.string?.contains("synthetic") == true)
    #expect(chained["host-key"]?.sequence?.count == 1)
    #expect(proxies.first { $0["name"]?.string == exit }?["dialer-proxy"] == nil)
    let rules = try #require(node["rules"]?.array(of: String.self))
    #expect(rules.first?.contains("192.0.2.0/24") == true && rules.first?.contains(name) == true)
    #expect(rules.contains { $0.contains("NETWORK,UDP") && $0.contains("REJECT") })
    #expect(rules.last == "MATCH,DIRECT")
}

@Test func personalGroupPicksIndividualNodesAcrossSources() throws {
    let a = try compilationDocument("proxies: [{name: Same, type: http, server: first.invalid, port: 8080}]")
    let b = try compilationDocument("proxies: [{name: Same, type: http, server: second.invalid, port: 8080}]")
    let first = PersonalLibrary.GroupNode(source: a.id, original: "Same")
    let second = PersonalLibrary.GroupNode(source: b.id, original: "Same")
    let yaml = "{name: Sample, type: select, proxies: ['\(second.key)', DIRECT, '\(first.key)'], default-selected: '\(first.key)'}"
    var library = try PersonalEditor.applying(.resource(.fragment(.groups, nil, yaml), nodes: [first, second]), to: PersonalLibrary())
    library = try JSONDecoder().decode(PersonalLibrary.self, from: JSONEncoder().encode(library))
    #expect(library.outlets.isEmpty)
    #expect(try PersonalEditor.document(library)[.nodes].isEmpty)
    let pin = "group:" + PersonalLibrary.key(library.groups[0].id)
    func verify(_ value: PersonalLibrary) throws {
        let input = try compilationInput(others: [a,b], library: value, mode: .global, pin: pin)
        let result = try root(input)
        let group = try #require(result["proxy-groups"]?.sequence?.first)
        let names = try #require(group["proxies"]?.array(of: String.self))
        let nodes = try #require(result["proxies"]?.sequence)
        #expect(names.count == 3)
        #expect(names[1] == "DIRECT")
        #expect(nodes.first { $0["name"]?.string == names.first }?["server"]?.string == "second.invalid")
        #expect(nodes.first { $0["name"]?.string == names.last }?["server"]?.string == "first.invalid")
        #expect(group["default-selected"]?.string == names.last)
        #expect(throws: (any Error).self) {
            try compilationInput(others: [b], library: value, mode: .global, pin: pin)
        }
    }
    try verify(library)
    let copy = yaml.replacingOccurrences(of: "name: Sample", with: "name: Copy")
    var extended = try PersonalEditor.applying(.resource(.fragment(.groups, nil, copy), nodes: [first, second]), to: library)
    extended = try PersonalEditor.applying(.remove(extended.groups[0].id), to: extended)
    let server = "{name: Example, type: http, server: example.org, port: 8080}"
    extended = try PersonalEditor.applying(.resource(.fragment(.nodes, nil, server)), to: extended)
    let renamed = server.replacingOccurrences(of: "Example", with: "Renamed")
    extended = try PersonalEditor.applying(.resource(.fragment(.nodes, 0, renamed)), to: extended)
    let document = try PersonalEditor.document(extended)
    #expect(document[.nodes].map(\.title) == ["Renamed"])
    #expect(document[.groups].map(\.title) == ["Copy"])
    #expect(Set(extended.groupNodes) == [first, second])
    #expect(throws: (any Error).self) {
        try PersonalEditor.applying(.resource(.fragment(.groups, nil, copy)), to: library)
    }
    let dynamic = yaml.replacingOccurrences(of: "name: Sample", with: "name: Edited, include-all-proxies: true")
    library = try PersonalEditor.applying(.resource(.fragment(.groups, 0, dynamic),
        sources: [a.id,b.id], nodes: [first, second]), to: library)
    try verify(library)
    library = try PersonalEditor.applying(.resource(.fragment(.groups, 0, "{name: Edited, type: select, proxies: [DIRECT]}")), to: library)
    #expect(library.groupNodes.isEmpty)
    #expect(try PersonalEditor.document(library)[.groups].first?.values["proxies"] == "DIRECT")
}

@Test func personalGroupTestTargetFollowsGlobalOnlyWhenChosen() throws {
    var library = PersonalLibrary()
    library.servers = [.init(yaml: "{name: Sample, type: socks5, server: example.org, port: 1080}")]
    let yaml = "{name: Group, type: url-test, proxies: [Sample]}"
    library = try PersonalEditor.applying(.resource(.fragment(.groups, nil, yaml)), to: library)
    func address(_ value: PersonalLibrary, _ url: String) throws -> String? {
        var settings = AppSettings()
        settings.kernel.speedTest.url = url
        let pin = "group:" + PersonalLibrary.key(value.groups[0].id)
        let input = try compilationInput(library: value, mode: .global, pin: pin, settings: settings)
        return try root(input)["proxy-groups"]?.sequence?.first?["url"]?.string
    }
    let global = "https://example.org/check"
    #expect(try address(library, global) == KernelSettings.SpeedTest.defaultURL)
    library = try PersonalEditor.applying(.resource(.fragment(.groups, 0, yaml), followGlobalTest: true), to: library)
    library = try JSONDecoder().decode(PersonalLibrary.self, from: JSONEncoder().encode(library))
    #expect(try address(library, global) == global)
    #expect(try address(library, "http://127.0.0.1/204") == "http://127.0.0.1/204")
    #expect(try address(library, "") == KernelSettings.SpeedTest.defaultURL)
    #expect(try address(library, global + "2") == global + "2")
    #expect(throws: CompilationDiagnostic.self) { try address(library, "file:///invalid") }
    let custom = yaml.replacingOccurrences(of: "type:", with: "url: 'https://example.org/custom', type:")
    library = try PersonalEditor.applying(.resource(.fragment(.groups, 0, custom)), to: library)
    #expect(try address(library, global) == "https://example.org/custom")
    let invalid = custom.replacingOccurrences(of: "/custom", with: "/custom#fragment")
    #expect(throws: SourceIssue.self) {
        try PersonalEditor.applying(.resource(.fragment(.groups, 0, invalid)), to: library)
    }
    library = try PersonalEditor.applying(.resource(.fragment(.groups, 0, yaml)), to: library)
    #expect(try address(library, global) == global)
}

@Test(arguments: [true, false])
func chainReferencesExistingGroup(_ personal: Bool) throws {
    let source = try compilationDocument("""
    proxies: [{name: Relay, type: http, server: relay.invalid, port: 8080}]
    proxy-groups: [{name: Pick, type: select, proxies: [Relay]}, {name: Unused, type: select, proxies: [DIRECT]}]
    """)
    var library = PersonalLibrary()
    let exit = PersonalLibrary.Entry(yaml: "{name: Exit, type: socks5, server: exit.invalid, port: 1080}")
    library.servers = [exit]
    let id: String
    if personal {
        let group = PersonalLibrary.Entry(yaml: "{name: Pick, type: select, proxies: [Relay]}")
        library.groups = [group]
        library.servers.append(.init(yaml: "{name: Relay, type: http, server: relay.invalid, port: 8080}"))
        id = PersonalLibrary.key(group.id)
    } else {
        id = ConfigurationCatalog.identity(source, source[.groups][0], .groups)
    }
    let chain = PersonalLibrary.Chain(name: "Path", relay: .group(id), exit: .personal(exit.id))
    library = try PersonalEditor.applying(.chain(chain), to: library)
    let restored = try JSONDecoder().decode(PersonalLibrary.self, from: JSONEncoder().encode(library))
    #expect(restored.chains.first?.relay == .group(id))
    let key = PersonalLibrary.key(chain.id)
    let input = try compilationInput(others: [source], library: restored, mode: .global, pin: key)
    let output = try MihomoCompiler.compile(input)
    let name = try output.names.resolve(key)
    let groupName = try output.names.resolve("group:" + id)
    let yaml = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
    #expect(yaml["proxy-groups"]?.sequence?.count == 1)
    #expect(yaml["proxies"]?.sequence?.first { $0["name"]?.string == name }?["dialer-proxy"]?.string == groupName)
    let path = try MeasurementAdapters(output).path(name)
    #expect(try YAML.parse(path).sequence?.last?["name"]?.string == name)
    #expect(path.contains(groupName))
    if personal {
        library.groups[0].yaml = "{name: Pick, type: select, proxies: [Path]}"
        #expect(throws: (any Error).self) { try compilationInput(library: library, mode: .global, pin: key) }
    } else {
        #expect(throws: (any Error).self) { try compilationInput(library: restored, mode: .global, pin: key) }
        #expect(restored.references(to: source.id, document: nil).count == 1)
    }
}

@Test func draftChainMeasurementsShareExitWithoutPublishingDrafts() throws {
    var library = PersonalLibrary()
    library.servers = ["A", "B", "Exit"].map {
        .init(yaml: "{name: \($0), type: http, server: server.example.org, port: 8080}")
    }
    let group = PersonalLibrary.Entry(yaml: "{name: Pick, type: select, proxies: [A, B]}")
    library.groups = [group]
    let groupID = PersonalLibrary.key(group.id)
    let catalog = try PersonalCatalog(library, document: PersonalEditor.document(library))
    var state = SessionState()
    state.mockSelections["personal"] = [groupID: PersonalLibrary.key(library.servers[1].id)]
    let selection = ProxySelection(profile: "", groups: catalog.groups, state: state)
    let route = GlobalRoute(selection: selection, sources: [], library: catalog, primary: nil, pin: nil)
    let hops: [PersonalLibrary.Hop] = [.personal(library.endpoints[0]), .group(groupID)]
    let exit = library.endpoints[2]
    library.chains = hops.map { .init(name: "Draft", relay: $0, exit: .personal(exit)) }
    let ids = library.chains.map { PersonalLibrary.key($0.id) }
    let plan = try ConfigurationComposer.compose(route: route, preview: nil, rules: nil, library: library,
        personal: catalog, paused: true, mode: .direct, measurementNodes: Set(ids))
    let input = RuntimeConfiguration(configuration: plan, documents: [:], library: library, settings: .init(), target: .localOnly)
    let adapters = try MeasurementAdapters(MihomoBridge.measurementPlan(input))
    #expect(catalog.chains.isEmpty)
    #expect(plan.selections["group:" + groupID] == PersonalLibrary.key(library.endpoints[1]))
    let node = try YAML.parse(adapters.path(adapters.names.resolve(ids[0])))
    #expect(node.sequence?.count == 2)
    let grouped = try YAML.parse(adapters.path(adapters.names.resolve(ids[1])))
    #expect(grouped.sequence?.count == 4)
    #expect(grouped[2]?["default-selected"]?.string == (try adapters.names.resolve(PersonalLibrary.key(library.endpoints[1]))))
    #expect(grouped[3]?["dialer-proxy"]?.string == grouped[2]?["name"]?.string)
}

@Test(arguments: ["file", "http", "inline"])
func draftGroupPathBorrowsLiveOrIncludesOnlyItsPools(_ type: String) throws {
    let fields = ["file": "path: pool.yaml", "http": "url: https://example.org/pool",
                  "inline": "payload: [{name: Sample, type: http, server: relay.example.org, port: 8080}]"]
    let source = try compilationDocument("""
    proxy-providers:
      Pool: {type: \(type), \(try #require(fields[type]))}
    proxy-groups: [{name: Pick, type: select, use: [Pool]}]
    """)
    let group = ConfigurationCatalog.identity(source, source[.groups][0], .groups)
    var library = PersonalLibrary()
    let exit = PersonalLibrary.Entry(yaml: "{name: Exit, type: socks5, server: exit.example.org, port: 1080}")
    library.servers = [exit]
    let catalog = try PersonalCatalog(library, document: PersonalEditor.document(library))
    let draft = PersonalLibrary.Chain(name: "Draft", relay: .group(group), exit: .personal(exit.id))
    library.chains = [draft]
    let id = PersonalLibrary.key(draft.id)
    let route = GlobalRoute(selection: ProxySelection(profile: "", groups: [], state: .init()),
        sources: [ConfigurationCatalog(source, label: "A")], library: catalog, primary: nil, pin: nil)
    let plan = try ConfigurationComposer.compose(route: route, preview: nil, rules: nil, library: library,
        personal: catalog, paused: true, mode: .direct, measurementNodes: [id])
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let staged = try RuntimeProviders.stage(source, plan: plan, root: folder)
    let input = RuntimeConfiguration(configuration: plan, documents: [source.id: staged], library: library,
                                     settings: .init(), target: .localOnly)
    let output = try MihomoBridge.measurementPlan(input)
    let name = try output.names.resolve(id)
    let local = try YAML.parse(MeasurementAdapters(output).path(name))
    #expect(local.sequence?.count == 3)
    let pool = try #require(local[1]?["use"]?[0]?.string)
    #expect(local[0]?["wayline-provider"]?[pool]?["type"]?.string == type)
    let live = try YAML.parse(MeasurementAdapters(output, live: output.names).path(name))
    #expect(live.sequence?.count == 2)
    #expect(live[0]?["wayline-live-group"]?.bool == true)
    #expect(live[0]?["name"]?.string == live[1]?["dialer-proxy"]?.string)
}
