import Foundation
import Testing
import WaylineDomain
import WaylineApplication
@testable import WaylineBridgeMihomo
import WaylineRuntimeAPI
import Yams

private let routingProfile = """
proxies:
  - {name: Work, type: http, server: proxy.example.invalid, port: 8080}
rules:
  - 'DOMAIN-SUFFIX,example.invalid,DIRECT'
  - 'MATCH,Work'
"""

@Test func compiledRuleOrderAndTransportProtection() throws {
    let doc = try compilationDocument(routingProfile)
    var rule = PersonalRule()
    rule.name = "测试应用"
    rule.bundlePaths = ["/Applications/Some (App).app"]
    rule.processes = ["Test", "/opt/test/bin/tool"]
    rule.processPatterns = ["Test_*", "/opt/*/demo"]
    rule.addresses = ["work.example.invalid"]
    rule.ports = "443"
    rule.exit = .node(source: doc.id, name: "Work")
    let library = try PersonalLibrary().replacingRules([rule])
    var settings = AppSettings()
    settings.bypass.bypassLAN = false
    settings.bypass.excludeSimpleHostnames = false
    settings.bypass.bypassList = ["192.0.2.0/24", "*.local"]
    let id = ConfigurationCatalog.identity(doc, doc[.nodes][0], .nodes)
    for mode in RoutingMode.allCases {
        let input = try compilationInput(doc, library: library, mode: mode, pin: id, settings: settings, target: .capture(.tun))
        let output = try MihomoCompiler.compile(input)
        let root = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
        #expect(root["mode"]?.string == "rule")
        let rows = try #require(root["rules"]?.array(of: String.self))
        let target = try output.names.resolve(id)
        var udp = rule
        udp.transport = .udp
        let expected = try [rule.expression(target: target), udp.expression(target: "REJECT"),
                            "AND,((IN-TYPE,TUN),(IP-CIDR,192.0.2.0/24,no-resolve)),DIRECT",
                            "AND,((IN-TYPE,TUN),(DOMAIN-WILDCARD,*.local)),DIRECT"]
        #expect(Array(rows.prefix(4)) == expected)
        #expect(output.rules.count == rows.count)
        #expect(Array(output.rules.prefix(4)) == [.personal(rule.id), .personalProtection(rule.id),
                                                  .tunPreference(.bypass, 0), .tunPreference(.bypass, 1)])
        #expect(rows.contains("DOMAIN-SUFFIX,example.invalid,DIRECT") == (mode == .rule))
        #expect(rows.filter { $0.hasPrefix("MATCH,") }.count == 1)
        if mode == .direct {
            #expect(rows.last == "MATCH,DIRECT")
        } else {
            #expect(Array(rows.suffix(3)) == ["NETWORK,UDP," + target, "NETWORK,UDP,REJECT", "MATCH," + target])
        }
        if mode == .rule { #expect(output.rules.last == .configuration(doc.id, 1)) }
    }

    settings.kernel.processMode = .off
    let invalid = try compilationInput(doc, library: library, settings: settings)
    #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(invalid) }
    let paused = try compilationInput(doc, library: library, mode: .direct, paused: true, settings: settings)
    #expect(try MihomoCompiler.compile(paused).rules == [.fallback])
    settings.kernel.processMode = .strict
    rule.transport = .tcp
    let tcp = try compilationInput(doc, library: library.replacingRules([rule]), mode: .direct, settings: settings)
    #expect(try MihomoCompiler.compile(tcp).rules == [.personal(rule.id), .fallback])
}

@Test func compiledNestedRulesAndRepeatedProviderNames() throws {
    let doc = try compilationDocument("""
    rule-providers:
      Work: {type: inline, behavior: domain, payload: [example.invalid]}
    rules:
      - 'SUB-RULE,(RULE-SET,Work),Work'
      - 'MATCH,DIRECT'
    sub-rules:
      Work: ['OR,((RULE-SET,Work),(RULE-SET,Work),(DOMAIN-REGEX,Work,Work)),REJECT']
    """)
    let output = try MihomoCompiler.compile(compilationInput(doc))
    let root = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
    let provider = try output.names.resolve(ConfigurationCatalog.identity(doc, doc[.ruleProviders][0], .ruleProviders))
    let sub = try output.names.resolve("sub:Work")
    #expect(root["rules"]?[0]?.string == "SUB-RULE,(RULE-SET,\(provider)),\(sub)")
    #expect(root["sub-rules"]?[sub]?[0]?.string == "OR,((RULE-SET,\(provider)),(RULE-SET,\(provider)),(DOMAIN-REGEX,Work,Work)),REJECT")
    #expect(output.subrules[sub] == [.subRule(doc.id, "Work", 0)])
}

@Test func runtimeSettingsDependOnRequestedCapture() throws {
    var settings = AppSettings()
    settings.captureMode = CaptureMode.system.rawValue
    settings.kernel.sniffer.enabled = true
    settings.tun.routeExcludeAddress = ["192.0.2.0/24"]
    settings.tun.stack = .mixed
    settings.tun.ipv6 = .disabled
    let tun = try MihomoSettings.compile(compilationInput(mode: .direct, settings: settings, target: .capture(.tun)))
    #expect(tun["tun"]?["enable"]?.bool == true)
    #expect(tun["tun"]?["dns-hijack"]?.sequence?.count == 0)
    #expect(tun["tun"]?["inet6-address"]?.sequence?.count == 0)
    #expect(tun["tun"]?["route-exclude-address"]?[0]?.string == "192.0.2.0/24")
    #expect(tun["sniffer"]?["sniff"]?["TLS"] != nil)
    #expect(tun["mixed-port"]?.int == 7890)
    settings.captureMode = CaptureMode.tun.rawValue
    for target in [CompilationTarget.localOnly, .capture(.system)] {
        let input = try compilationInput(mode: .direct, settings: settings, target: target)
        let fields = try MihomoSettings.compile(input)
        #expect(fields["tun"]?["enable"]?.bool == false)
        #expect(fields["find-process-mode"]?.string == "always")
        #expect(try MihomoCompiler.compile(input).rules == [.fallback])
    }
    settings.proxy.credentialID = UUID()
    let missing = try compilationInput(mode: .direct, settings: settings)
    #expect(throws: CompilationDiagnostic.self) { try MihomoSettings.compile(missing) }
    settings.proxy.mixedPort.enabled = false
    settings.proxy.keepRunningWhenDisabled = false
    let noPorts = try compilationInput(mode: .direct, settings: settings, target: .capture(.tun))
    #expect(try MihomoSettings.compile(noPorts)["authentication"] == nil)
    settings.tun.dnsHijack = .tcpAndUDP
    let noDNS = try compilationInput(mode: .direct, settings: settings, target: .capture(.tun))
    #expect(throws: CompilationDiagnostic.self) { try MihomoSettings.compile(noDNS) }
}

@Test func unsupportedNestedGeodataAndPassFallbackBlocked() throws {
    for rules in ["['AND,((NETWORK,TCP),(GEOSITE,cn)),DIRECT', 'MATCH,REJECT']", "['MATCH,PASS']"] {
        let doc = try compilationDocument("rules: " + rules)
        let input = try compilationInput(doc)
        #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(input) }
    }
}

@Test func externalRuleProtectionPreservesOptions() throws {
    let other = try compilationDocument("""
    proxies: [{name: N, type: http, server: proxy.example.invalid, port: 8080}]
    rule-providers:
      R: {type: inline, behavior: ipcidr, payload: ['192.0.2.0/24']}
    """)
    let catalog = ConfigurationCatalog(other, label: "B")
    var links = ConfigurationLinks()
    let provider = try #require(catalog.ruleSets.keys.first)
    let node = try #require(catalog.nodes.first?.id)
    links.ruleTargets["B / N"] = node
    links.ruleSets["B / R"] = provider
    let doc = try compilationDocument("rules: ['RULE-SET,B / R,B / N,no-resolve','MATCH,DIRECT']", links: links)
    let result = try MihomoCompiler.compile(compilationInput(doc, others: [other]))
    let root = try YAML.parse(String(decoding: result.yaml, as: UTF8.self))
    let set = try result.names.resolve(provider)
    let proxy = try result.names.resolve(node)
    #expect(root["rules"]?.array(of: String.self) == [
        "RULE-SET,\(set),\(proxy),no-resolve", "RULE-SET,\(set),REJECT,no-resolve", "MATCH,DIRECT"
    ])
    #expect(result.rules == [.configuration(doc.id, 0), .configurationProtection(doc.id, 0), .configuration(doc.id, 1)])
}
