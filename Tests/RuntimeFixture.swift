import CryptoKit
import Foundation
@testable import WaylineApplication
@testable import WaylineBridgeMihomo
import WaylineRuntimeAPI
import WaylineDomain
@testable import WaylinePersistence

// Only synthetic loopback inputs. The checked bytes go to the harness via a pipe.
@main enum RuntimeFixture {
    // A second document exercises a persisted removal on subscription refresh.
    // Use real files and publication checks, with an in-memory download only.
    static func refreshed(_ old: Data, _ current: Data) async throws -> (SourceDocument, ConfigurationCatalog) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func files() -> SubscriptionFiles {
            SubscriptionFiles(data: root, subscriptions: root, secrets: SourceFiles(directory: root)) { _ in
                SubscriptionPayload(data: current)
            }
        }
        let first = files()
        var item = Subscription(name: "Example", host: "example.org", automatic: false)
        try first.register(item.id, url: URL(string: "https://example.org/source")!)
        let initial = UUID()
        item.cacheID = initial
        try first.writeCache(old, for: item.id, version: initial)
        try first.save([item])
        let before = try await first.document(item)
        try await first.saveOverrides(.delete(.proxyProviders, [0]), document: before)
        let update = files()
        let response = await update.fetch(item)
        guard let bytes = response.content else { throw SourceIssue.stale }
        let version = UUID()
        var next = item
        next.cacheID = version
        try update.writeCache(bytes, for: item.id, version: version)
        try update.save([next], replacing: [item], checking: response.baseRevision)
        let reopened = files()
        let doc = try await reopened.document(next)
        guard !doc.mergeBlocked, doc.removed[.proxyProviders]?.count == 1 else { throw SourceIssue.stale }
        return (doc, try await reopened.catalog(next, label: "Example", revision: doc.revision))
    }

    // Compare the exact compiler bytes to the original inline fixture in
    // the same pinned Go parser. No external resource loading.
    static func provider(baseline: Bool = false) async throws {
        let bytes = FileHandle.standardInput.readDataToEndOfFile()
        let doc: SourceDocument, source: ConfigurationCatalog
        if let split = bytes.firstIndex(of: 0) {
            (doc, source) = try await refreshed(bytes.prefix(upTo: split), Data(bytes.dropFirst(split + 1)))
        } else {
            let yaml = String(decoding: bytes, as: UTF8.self)
            let id = ProcessInfo.processInfo.environment["WAYLINE_POOL_ID"].flatMap(UUID.init(uuidString:)) ?? UUID()
            var merged = try SourceOverrides().merge(SourceYAML.document(yaml, id: id, version: UUID()))
            if baseline { merged.local = ProcessInfo.processInfo.environment["WAYLINE_POOL_ORIGIN"] == nil }
            doc = merged
            source = ConfigurationCatalog(doc, label: "Example")
        }
        let preview = source.preview(in: [source], personal: nil)
        var state = SessionState()
        if let saved = ProcessInfo.processInfo.environment["WAYLINE_POOL_PIN"], let group = preview.groups.first {
            state.mockSelections[source.key] = [group.id: saved]
        }
        let selection = ProxySelection(profile: source.key, groups: preview.groups, state: state)
        let route = GlobalRoute(selection: selection, sources: [source], library: nil,
                                primary: source.defaultOutlet, pin: nil)
        var library = PersonalLibrary()
        let required = ProcessInfo.processInfo.environment["WAYLINE_POOL_REQUIRED"]
        if let port = required, port != "global" {
            var rule = PersonalRule()
            rule.name = "Example"
            rule.addresses = ["127.0.0.1"]
            rule.ports = port
            rule.exit = .configurationGroup(source: doc.id, name: "Outer")
            library = try library.replacingRules([rule])
        }
        let plan = try ConfigurationComposer.compose(route: route, preview: preview,
            rules: ConfigurationRules(doc), library: library, personal: nil, paused: false,
            mode: required == "global" ? .global : .rule)
        var staged = doc
        var settings = AppSettings()
        if let root = ProcessInfo.processInfo.environment["WAYLINE_POOL_ROOT"],
           let port = Int(ProcessInfo.processInfo.environment["WAYLINE_POOL_PORT"] ?? "") {
            let directory = URL(fileURLWithPath: root)
            if baseline {
                // Exercise the same registration as a local import or an online subscription.
                let files = SubscriptionFiles(data: directory, subscriptions: directory)
                if doc.local {
                    try files.registerLocal(doc.id)
                } else if let address = subscriptionURL(ProcessInfo.processInfo.environment["WAYLINE_POOL_ORIGIN"] ?? "") {
                    try files.register(doc.id, url: address)
                } else {
                    throw SourceIssue.stale
                }
                staged = try await files.runtimeDocument(doc, plan: plan)
            } else {
                staged = try RuntimeProviders.stage(doc, plan: plan, root: directory)
            }
            settings.proxy.mixedPort.port = port
            if baseline && ProcessInfo.processInfo.environment["WAYLINE_POOL_PROCESS"] == "off" {
                settings.kernel.processMode = .off
            }
            if ProcessInfo.processInfo.environment["WAYLINE_POOL_IPV6"] == "0" {
                settings.kernel.ipv6 = false
            }
        }
        let input = RuntimeConfiguration(configuration: plan, documents: [doc.id: staged],
            library: library, settings: settings, target: .localOnly, dnsPrimary: plan.fallback)
        if baseline {
            try FileHandle.standardOutput.write(contentsOf: MihomoCompiler.compile(input).yaml)
            return
        }
        let candidate = try MihomoBridge.Candidate(input, profile: source.key,
            labels: [plan.fallback: "Pick"])
        // The native comparisons use one labeled group. Changing its member
        // must never change the authorized identity into a node or DIRECT.
        guard let main = candidate.dnsNames["main"], main.hasPrefix("wl_g_"),
              candidate.dnsNames == ["main": main, plan.fallback: main],
              candidate.output.names.reverse[main] == [plan.fallback] else { throw SourceIssue.stale }
        try FileHandle.standardOutput.write(contentsOf: candidate.output.yaml)
    }

    static func main() async throws {
        let args = CommandLine.arguments
        if args.dropFirst() == ["--baseline"] {
            do { try await provider(baseline: true) }
            catch Subscription.Failure.credentials { print("stage:credentials") }
            catch Subscription.Failure.invalid { print("stage:invalid") }
            catch Subscription.Failure.http(503) { print("stage:http503") }
            catch ConfigurationComposer.Issue.group { print("compose:group") }
            catch let issue as CompilationDiagnostic { print("compile:\(issue.code)") }
            return
        }
        if args.dropFirst() == ["--provider"] {
            do { try await provider() }
            catch let failure as CompilationDiagnostic { try FileHandle.standardOutput.write(contentsOf: Data(failure.code.utf8)) }
            return
        }
        guard (9...11).contains(args.count) else { throw SourceIssue.stale }
        let ports = args[2...8].compactMap { Int($0) }.filter { (1...65535).contains($0) }
        guard ports.count == 7 else { throw SourceIssue.stale }
        let crossDNS = args[1] == "crossDNS"
        let kind = crossDNS ? "cross" : args[1]
        var settings = AppSettings()
        settings.proxy.httpPort = .init(enabled: true, port: ports[0])
        settings.proxy.socksPort = .init(enabled: true, port: ports[1])
        settings.proxy.mixedPort = .init(enabled: true, port: ports[2])
        func server(_ port: Int, _ name: String) -> String {
            "{name: \(name), type: socks5, server: 127.0.0.1, port: \(port), udp: \(kind == "udpChain")}"
        }
        func document(_ port: Int) throws -> SourceDocument {
            if crossDNS {
                guard args.count == 11, let dnsPort = UInt16(args[port == ports[3] ? 9 : 10]) else { throw SourceIssue.stale }
                let raw = try SourceYAML.document("""
                dns:
                  enable: true
                  proxy-server-nameserver-policy: {cold.example.org: 'tcp://127.0.0.1:\(dnsPort)'}
                proxies: [{name: Same, type: socks5, SERVER: cold.example.org, port: \(port)}]
                rules: ['MATCH,Same']
                """, id: UUID(), version: UUID())
                return try SourceOverrides().merge(raw)
            }
            let raw = try SourceYAML.document("""
            proxies: [\(server(port, "Same"))]
            rules: ['DOMAIN,app.invalid,Same', 'MATCH,Same']
            """, id: UUID(), version: UUID())
            return try SourceOverrides().merge(raw)
        }
        let mode: RoutingMode = switch kind {
        case "rule", "cross", "app", "fallback": .rule
        case "global": .global
        default: .direct
        }
        let primary = mode == .direct ? nil : try document(ports[kind == "fallback" ? 3 : 4])
        let other = try document(ports[3])
        let docs = [primary, kind == "cross" ? other : nil].compactMap { $0 }
        let sources = docs.map { ConfigurationCatalog($0, label: "Synthetic") }
        var library = PersonalLibrary()
        let a = PersonalLibrary.Entry(yaml: server(ports[kind == "dead" ? 5 : 3], "LocalA"))
        library.servers = [a]
        var rule = PersonalRule()
        rule.name = "First"
        rule.addresses = ["app.invalid"]
        rule.exit = .personal(a.id)
        switch kind {
        case "chain", "udpChain", "fallbackChain", "fastChain":
            if kind == "udpChain" { rule.addresses = ["127.0.0.1"] }
            let b = PersonalLibrary.Entry(yaml: server(ports[4], "LocalB"))
            library.servers.append(b)
            var chain = PersonalLibrary.Chain(name: "Chain", relay: a.id, exit: b.id)
            if kind == "fallbackChain" || kind == "fastChain" {
                let dead = PersonalLibrary.Entry(yaml: server(ports[5], "Unavailable"))
                library.servers.append(dead)
                chain.relay = .personal(dead.id)
                chain.configure(kind == "fallbackChain" ? .fallback : .automatic, additional: [.personal(a.id)])
                chain.testAddress = "https://example.org/204"
            }
            library.chains = [chain]
            rule.exit = .personal(chain.id)
        case "cross":
            let link = PersonalLibrary.Link(source: other.id, original: "Same", name: "Cross")
            library.links = [link]
            rule.exit = .personal(link.id)
        case "app":
            guard args.count == 10 else { throw SourceIssue.stale }
            rule.processes = [args[9]]
            rule.ports = String(ports[6])
            rule.transport = .tcp
        case "udp":
            rule.addresses = ["127.0.0.1"]
            rule.ports = String(ports[6])
        case "dead": rule.addresses = ["127.0.0.1", "app.invalid"]
        default: break
        }
        library = try library.replacingRules(kind == "fallback" ? [] : [rule])
        let personal = try PersonalCatalog(library, document: PersonalEditor.document(library),
            external: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.personalEndpoints) }))
        let preview = sources.first?.preview(in: sources, personal: personal)
        let selection = ProxySelection(profile: sources.first?.key ?? "", groups: preview?.groups ?? [], state: .init())
        let route = GlobalRoute(selection: selection, sources: sources, library: personal,
            primary: sources.first?.defaultOutlet, pin: sources.first?.nodes.first?.id)
        let plan = try ConfigurationComposer.compose(route: route, preview: preview, rules: primary.map(ConfigurationRules.init),
            library: library, personal: personal, paused: false, mode: mode)
        let output = try MihomoCompiler.compile(.init(configuration: plan,
            documents: Dictionary(uniqueKeysWithValues: docs.map { ($0.id, $0) }),
            library: library, settings: settings, target: .localOnly))
        let core = URL(fileURLWithPath: args[0]).deletingLastPathComponent().appendingPathComponent("WaylineCore")
        let checker = CoreChecker(executable: core, expectedSHA256: Data(SHA256.hash(data: try Data(contentsOf: core))))
        guard try await checker.check(output).valid else { throw SourceIssue.stale }
        try FileHandle.standardOutput.write(contentsOf: output.yaml)
    }
}
