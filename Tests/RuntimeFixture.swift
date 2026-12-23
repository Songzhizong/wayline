import CryptoKit
import Foundation
import WaylineApplication
@testable import WaylineBridgeMihomo
import WaylineRuntimeAPI
import WaylineDomain
@testable import WaylinePersistence

// Only synthetic loopback inputs. The checked bytes go to the harness via a pipe.
@main enum RuntimeFixture {
    static func main() async throws {
        let args = CommandLine.arguments
        guard (9...10).contains(args.count) else { throw SourceIssue.stale }
        let ports = args[2...8].compactMap { Int($0) }.filter { (1...65535).contains($0) }
        guard ports.count == 7 else { throw SourceIssue.stale }
        let kind = args[1]
        var settings = AppSettings()
        settings.proxy.httpPort = .init(enabled: true, port: ports[0])
        settings.proxy.socksPort = .init(enabled: true, port: ports[1])
        settings.proxy.mixedPort = .init(enabled: true, port: ports[2])
        func server(_ port: Int, _ name: String) -> String {
            "{name: \(name), type: socks5, server: 127.0.0.1, port: \(port), udp: \(kind == "udpChain")}"
        }
        func document(_ port: Int) throws -> SourceDocument {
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
        case "chain", "udpChain":
            if kind == "udpChain" { rule.addresses = ["127.0.0.1"] }
            let b = PersonalLibrary.Entry(yaml: server(ports[4], "LocalB"))
            library.servers.append(b)
            let chain = PersonalLibrary.Chain(name: "Chain", relay: a.id, exit: b.id)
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
