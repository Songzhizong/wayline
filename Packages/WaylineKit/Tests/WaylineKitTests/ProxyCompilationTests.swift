import Foundation
import Testing
import WaylineApplication
import WaylineDomain
@testable import WaylineBridgeMihomo
import WaylineRuntimeAPI
import Yams

private func root(_ input: RuntimeConfiguration) throws -> Node {
    let candidate = try MihomoCompiler.compile(input)
    return try YAML.parse(String(decoding: candidate.yaml, as: UTF8.self))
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
    #expect(member["udp"]?.bool == true)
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

@Test func compiledProxyRejectsExternalDependencies() throws {
    let file = try compilationDocument("proxy-providers: {Remote: {type: file, path: providers/demo.yaml}}")
    let dangerous = try compilationDocument("""
    proxies: [{name: Test, type: http, server: test.invalid, port: 443, private-key: unwanted.pem}]
    """)
    for source in [file, dangerous] {
        let input = try compilationInput(source)
        #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(input) }
    }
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
    proxy-groups: [{name: Auto, type: url-test, proxies: [Node], url: https://unapproved.invalid/}]
    """)
    let unsafeFallback = try compilationDocument("""
    proxies: [{name: Node, type: socks5, server: node.invalid, port: 1080}]
    proxy-groups: [{name: Group, type: select, proxies: [Node], empty-fallback: DIRECT}]
    """)
    for (source, code) in [(pool, "duplicate_pool_member"), (unsafe, "invalid_group"), (unsafeFallback, "unsafe_fallback")] {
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
            generation: 1, rules: [:])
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
        return MihomoBridge.observe(item, state, date: date, processes: .init(listeners: .init()))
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
