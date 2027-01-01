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

@Test func clearingBlocklistRestoresUnmodifiedMihomoRulesInEveryMode() throws {
    let doc = try compilationDocument(routingProfile)
    let id = ConfigurationCatalog.identity(doc, doc[.nodes][0], .nodes)
    var allow = PersonalRule()
    allow.name = "示例规则"
    allow.addresses = ["login.example.org"]
    allow.exit = .direct
    let original = try PersonalLibrary().replacingRules([allow])
    var list = try #require(original.editableRules.first)
    list.addresses = ["login.example.org"]
    let blocked = try original.replacingRules([allow, list])
    list.enabled = false
    let disabled = try blocked.replacingRules([allow, list])
    let cleared = try blocked.replacingRules(original.editableRules)
    for mode in RoutingMode.allCases {
        func rows(_ library: PersonalLibrary) throws -> [String] {
            let input = try compilationInput(doc, library: library, mode: mode, pin: id)
            let output = try MihomoCompiler.compile(input)
            let root = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
            return try #require(root["rules"]?.array(of: String.self))
        }
        let baseline = try rows(original)
        #expect(baseline.first == "DOMAIN,login.example.org,DIRECT")
        #expect(try rows(disabled) == baseline)
        #expect(try rows(blocked) == ["DOMAIN,login.example.org,REJECT"] + baseline)
        #expect(try rows(cleared) == baseline)
    }
}

@Test func processRulesCompileWithLookupOff() throws {
    var settings = AppSettings()
    settings.kernel.processMode = .off
    let unused = try compilationDocument("rules: ['MATCH,DIRECT', 'PROCESS-NAME,Example,REJECT']")
    _ = try MihomoCompiler.compile(compilationInput(unused, settings: settings))

    let nested = try compilationDocument("""
    rules: ['SUB-RULE,(NETWORK,TCP),Apps', 'MATCH,DIRECT']
    sub-rules:
      Apps: ['PROCESS-NAME,Example,REJECT']
    """)
    let provider = try compilationDocument("""
    rule-providers:
      Apps: {type: inline, behavior: classical, payload: ['PROCESS-NAME,Example']}
    rules: ['RULE-SET,Apps,REJECT', 'MATCH,DIRECT']
    """)
    for doc in [nested, provider] {
        _ = try MihomoCompiler.compile(compilationInput(doc))
        let result = try MihomoCompiler.compile(compilationInput(doc, settings: settings))
        #expect(String(decoding: result.yaml, as: UTF8.self).contains("PROCESS-NAME,Example"))
    }
}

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
    let disabled = try compilationInput(doc, library: library, settings: settings)
    #expect(try MihomoCompiler.compile(disabled).rules.first == .personal(rule.id))
    let paused = try compilationInput(doc, library: library, mode: .direct, paused: true, settings: settings)
    #expect(try MihomoCompiler.compile(paused).rules == [.fallback])
    settings.kernel.processMode = .strict
    rule.transport = .tcp
    let tcp = try compilationInput(doc, library: library.replacingRules([rule]), mode: .direct, settings: settings)
    #expect(try MihomoCompiler.compile(tcp).rules == [.personal(rule.id), .fallback])
}

private func observedRule(_ candidate: MihomoBridge.Candidate, type: String, payload: String, indices: [Int],
                          chain: [String] = ["DIRECT"], proxies: [Int: String] = [:], network: String = "tcp",
                          specialRules: String? = "", rematchName: String? = nil, age: TimeInterval = 0) -> Connection {
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let rules = indices.map { MihomoController.Rule(index: $0, type: type, payload: payload, proxy: proxies[$0] ?? "DIRECT") }
    let live = MihomoBridge.Active(candidate: candidate, controller: .init(socketPath: "", pid: 0),
        status: .init(session: UUID(), revision: UUID(), mode: .rule, listeners: .init(),
                      udp: false, profile: "test", since: date, sessionStarted: date),
        grantTermination: nil, generation: 1, dnsVersion: nil, rules: [payload: rules], mixedCounters: [])
    let meta = MihomoController.Metadata(network: network, type: "HTTPS", sourceIP: "", destinationIP: "",
        sourcePort: "0", destinationPort: "443", inboundPort: "0", inboundName: "", host: "a.example.org",
        process: "", processPath: "", sniffHost: "", specialRules: specialRules, rematchName: rematchName)
    let item = MihomoController.Connection(id: UUID(), start: date.addingTimeInterval(age).ISO8601Format(), rule: type,
        rulePayload: payload, chains: chain, upload: 0, download: 0, metadata: meta)
    return MihomoBridge.observe(item, live, date: date, processes: .init())
}

@Test func connectionUsesInstalledPersonalRuleNameForLogicalMatch() throws {
    var rule = PersonalRule()
    rule.name = "DomainKeyword"
    rule.addresses = ["a.example.org", "b.example.org"]
    rule.exit = .direct
    let library = try PersonalLibrary().replacingRules([rule])
    let input = try compilationInput(compilationDocument(routingProfile), library: library)
    let candidate = try MihomoBridge.Candidate(input, profile: "test", labels: [:])
    let payload = "((Domain,a.example.org) || (Domain,b.example.org))"
    let hit = observedRule(candidate, type: "OR", payload: payload, indices: [0])
    #expect(hit.origin == .personal && hit.ruleID == rule.id)
    #expect(hit.outletIDs == [ProxyMember.direct.id] && !hit.protection)
    #expect(hit.rule == rule.name)
    #expect(hit.ruleTitle == rule.name && hit.ruleValue == nil)
    #expect(hit.ruleDetail == payload)
    let older = observedRule(candidate, type: "OR", payload: payload, indices: [0], age: -1)
    #expect(older.origin == .unknown && older.ruleID == nil && older.rule == "OR")
}

@Test func domainKeywordKeepsConfigurationOriginAcrossDuplicateRules() throws {
    let doc = try compilationDocument("""
    rules: ['DOMAIN-KEYWORD,example,DIRECT', 'DOMAIN-KEYWORD,example,DIRECT', 'MATCH,REJECT']
    """)
    let candidate = try MihomoBridge.Candidate(compilationInput(doc), profile: "test", labels: [:])
    let hit = observedRule(candidate, type: "DomainKeyword", payload: "example", indices: [0, 1])
    #expect(hit.origin == .configuration && hit.ruleID == nil)
    #expect(hit.rule == "DomainKeyword" && hit.ruleDetail == "example")
    #expect(hit.ruleTitle == "域名关键词" && hit.ruleValue == "example")
    var filter = ConnectionFilter()
    filter.query = "域名关键词"
    #expect(filter.matches(hit))
    #expect(hit.candidates.count == 2)
    let mismatch = observedRule(candidate, type: "DomainKeyword", payload: "example", indices: [0, 1], chain: ["REJECT"])
    #expect(mismatch.origin == .unknown && mismatch.candidates.isEmpty)
}

@Test func domainKeywordUsesMainTableOnlyWhenConfirmedWithSubrules() throws {
    let doc = try compilationDocument("""
    rules: ['SUB-RULE,(NETWORK,UDP),Other', 'DOMAIN-KEYWORD,example,DIRECT', 'MATCH,REJECT']
    sub-rules:
      Other: ['DOMAIN-KEYWORD,example,DIRECT']
    """)
    let candidate = try MihomoBridge.Candidate(compilationInput(doc), profile: "test", labels: [:])
    let sub = try candidate.output.names.resolve("sub:Other")
    let hit = observedRule(candidate, type: "DomainKeyword", payload: "example", indices: [1])
    #expect(hit.origin == .configuration && hit.candidates.isEmpty)
    for table in [sub, nil] {
        let row = observedRule(candidate, type: "DomainKeyword", payload: "example", indices: [1], specialRules: table)
        #expect(row.origin == .unknown && row.candidates.isEmpty)
    }
}

@Test func udpProtectionIsDistinctFromExplicitReject() throws {
    let doc = try compilationDocument(routingProfile)
    var rule = PersonalRule()
    rule.name = "示例规则"
    rule.addresses = ["a.example.org"]
    rule.transport = .udp
    rule.exit = .node(source: doc.id, name: "Work")
    let node = try compilationInput(doc, library: PersonalLibrary().replacingRules([rule]))
    let candidate = try MihomoBridge.Candidate(node, profile: "test", labels: [:])
    let payload = "((Domain,a.example.org) && (Network,UDP))"
    let protected = observedRule(candidate, type: "AND", payload: payload, indices: [1],
                                 chain: ["REJECT"], proxies: [1: "REJECT"], network: "udp")
    #expect(protected.ruleID == rule.id && protected.protection && protected.exit.result == .reject)
    rule.exit = .reject
    let blocked = try compilationInput(doc, library: PersonalLibrary().replacingRules([rule]))
    let reject = try MihomoBridge.Candidate(blocked, profile: "test", labels: [:])
    let hit = observedRule(reject, type: "AND", payload: payload, indices: [0],
                           chain: ["REJECT"], proxies: [0: "REJECT"], network: "udp")
    #expect(hit.ruleID == rule.id && !hit.protection && hit.exit.result == .reject)
}

@Test func innerAdaptersCannotIdentifyTheMatchingRule() throws {
    var rule = PersonalRule()
    rule.name = "示例规则"
    rule.addresses = ["a.example.org"]
    rule.exit = .direct
    let doc = try compilationDocument("""
    proxy-groups:
      - {name: Pick, type: select, proxies: [DIRECT]}
    rules: ['DOMAIN,a.example.org,Pick', 'MATCH,REJECT']
    """)
    let input = try compilationInput(doc, library: PersonalLibrary().replacingRules([rule]))
    let candidate = try MihomoBridge.Candidate(input, profile: "test", labels: [:])
    let chain = ["DIRECT", "InnerGroup", "Pick"]
    let hit = observedRule(candidate, type: "Domain", payload: "a.example.org", indices: [0, 1],
                           chain: chain, proxies: [1: "Pick"])
    #expect(hit.origin == .configuration && hit.ruleID == nil && hit.candidates.isEmpty)
    #expect(hit.exit.result == .direct && hit.candidateRuleIDs.isEmpty)
    let missing = observedRule(candidate, type: "Domain", payload: "a.example.org", indices: [0], chain: chain)
    #expect(missing.origin == .unknown && missing.ruleID == nil)
}

@Test func ambiguousPersonalAndConfigurationRulesStayUnknown() throws {
    var rule = PersonalRule()
    rule.name = "示例规则"
    rule.addresses = ["a.example.org"]
    rule.exit = .direct
    let doc = try compilationDocument("rules: ['DOMAIN,a.example.org,DIRECT', 'MATCH,REJECT']")
    let input = try compilationInput(doc, library: PersonalLibrary().replacingRules([rule]))
    let candidate = try MihomoBridge.Candidate(input, profile: "test", labels: [:])
    let hit = observedRule(candidate, type: "Domain", payload: "a.example.org", indices: [0, 1])
    #expect(hit.origin == .unknown && hit.ruleID == nil && hit.candidates.count == 2)
    #expect(hit.candidateRuleIDs == [rule.id])
}

@Test func connectionResolvesReportedRuleSetFromInstalledDocument() throws {
    let doc = try compilationDocument("""
    rule-providers:
      Sites: {type: inline, behavior: domain, payload: [a.example.org]}
    rules: ['RULE-SET,Sites,DIRECT', 'MATCH,REJECT']
    """)
    let candidate = try MihomoBridge.Candidate(compilationInput(doc), profile: "test", labels: [:])
    let id = ConfigurationCatalog.identity(doc, doc[.ruleProviders][0], .ruleProviders)
    let payload = try candidate.output.names.resolve(id)
    let hit = observedRule(candidate, type: "RuleSet", payload: payload, indices: [0])
    #expect(hit.ruleValue == "Sites" && hit.ruleTitle == "规则集")
    let old = observedRule(candidate, type: "RuleSet", payload: payload, indices: [0], age: -1)
    #expect(old.ruleValue == nil && old.origin == .unknown)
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
    settings.kernel.sniffer.mode = .custom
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
    settings.proxy.allowLan = true
    let missing = try compilationInput(mode: .direct, settings: settings)
    #expect(throws: CompilationDiagnostic.self) { try MihomoSettings.compile(missing) }
    settings.proxy.allowLan = false
    settings.proxy.mixedPort.enabled = false
    settings.proxy.keepRunningWhenDisabled = false
    let noPorts = try compilationInput(mode: .direct, settings: settings, target: .capture(.tun))
    #expect(try MihomoSettings.compile(noPorts)["authentication"] == nil)
    settings.tun.dnsHijack = .tcpAndUDP
    let noDNS = try compilationInput(mode: .direct, settings: settings, target: .capture(.tun))
    #expect(throws: CompilationDiagnostic.self) { try MihomoSettings.compile(noDNS) }
}

@Test func nestedGeodataReachesCoreAndPassFallbackStaysBlocked() throws {
    let doc = try compilationDocument("rules: ['AND,((NETWORK,TCP),(GEOSITE,cn)),DIRECT', 'MATCH,REJECT']")
    let output = try MihomoCompiler.compile(compilationInput(doc))
    #expect(String(decoding: output.yaml, as: UTF8.self).contains("GEOSITE,cn"))
    let pass = try compilationInput(compilationDocument("rules: ['MATCH,PASS']"))
    #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(pass) }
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

@Test func snifferModeControlsSharedCoreConfiguration() throws {
    let input = try compilationInput(compilationDocument(routingProfile))
    func compiled(_ mode: KernelSettings.Sniffer.Mode) throws -> Node {
        var settings = AppSettings()
        settings.kernel.sniffer.mode = mode
        settings.kernel.sniffer.tls = false
        settings.kernel.sniffer.overrideDestination = true
        settings.kernel.sniffer.forceDomains = ["login.example.org"]
        settings.kernel.sniffer.skipDomains = ["example.org"]
        let shared = RuntimeConfiguration(configuration: input.configuration, documents: input.documents,
                                          library: input.library, settings: settings, target: .localOnly, dynamicTUN: true)
        let yaml = try MihomoCompiler.compile(shared).yaml
        let tree = try YAML.parse(String(decoding: yaml, as: UTF8.self))
        return try #require(tree["sniffer"])
    }
    let automatic = try compiled(.automatic)
    #expect(automatic["sniff"]?["TLS"]?["ports"]?.array(of: String.self) == ["443", "8443"])
    #expect(automatic["override-destination"]?.bool == false)
    #expect(automatic["force-domain"] == nil && automatic["skip-domain"] == nil)
    let off = try compiled(.off)
    #expect(off["enable"]?.bool == false && off["sniff"] == nil)
    #expect(off["force-domain"] == nil && off["skip-domain"] == nil)
    let custom = try compiled(.custom)
    #expect(custom["enable"]?.bool == true && custom["override-destination"]?.bool == true)
    #expect(custom["sniff"]?["TLS"] == nil && custom["sniff"]?["HTTP"] != nil)
    #expect(custom["force-domain"]?[0]?.string == "login.example.org")
    #expect(custom["skip-domain"]?[0]?.string == "example.org")
    #expect(custom["skip-src-address"] == nil)
}

@Test func dailyTUNDoesNotCompileAuthorityAndPreservesRuleOrder() throws {
    let doc = try compilationDocument(routingProfile)
    var rule = PersonalRule()
    rule.name = "示例规则"
    rule.addresses = ["login.example.org"]
    rule.exit = .direct
    let library = try PersonalLibrary().replacingRules([rule])
    let input = try compilationInput(doc, library: library)
    let shared = RuntimeConfiguration(configuration: input.configuration, documents: input.documents,
                                      library: library, settings: input.settings, target: .localOnly, dynamicTUN: true)
    let yaml = String(decoding: try MihomoCompiler.compile(shared).yaml, as: UTF8.self)
    let tree = try YAML.parse(yaml)
    #expect(!yaml.contains("file-descriptor"))
    #expect(tree["tun"]?["enable"]?.bool == false && tree["ipv6"]?.bool == true)
    #expect(tree["sniffer"]?["enable"]?.bool == true && tree["sniffer"]?["override-destination"]?.bool == false)
    let rows = try #require(tree["rules"]?.array(of: String.self))
    #expect(rows.first?.contains("login.example.org") == true)
    #expect(rows[1].contains("IN-TYPE,TUN"))
    #expect(rows.lastIndex(where: { $0.contains("IN-TYPE,TUN") })! < rows.firstIndex(where: { $0.contains("example.invalid") })!)
    #expect(tree["sniffer"]?["skip-src-address"]?.array(of: String.self) == ["127.0.0.0/8", "::1/128"])
}

@Test func ruleProxyTargetsSurviveDirectFallbackInMihomo() throws {
    let doc = try compilationDocument("""
    proxies: [{name: Work, type: http, server: proxy.example.org, port: 8080}]
    proxy-groups: [{name: Office, type: select, proxies: [Work]}]
    rules: ['MATCH,Work']
    """)
    var rule = PersonalRule()
    rule.name = "Example"
    rule.transport = .tcp
    rule.addresses = ["login.example.org"]
    rule.exit = .defaultProxy
    var specific = rule.copy()
    specific.addresses = ["api.example.org"]
    specific.exit = .configurationGroup(source: doc.id, name: "Office")
    let library = try PersonalLibrary().replacingRules([rule, specific])
    let input = try compilationInput(doc, library: library, mode: .direct)
    let output = try MihomoCompiler.compile(input)
    let yaml = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
    let rows = try #require(yaml["rules"]?.array(of: String.self))
    let source = ConfigurationCatalog(doc, label: "A")
    let group = try #require(source.preview(in: [source], personal: nil).groups.first)
    let office = try output.names.resolve("group:" + group.id)
    let groups = try #require(yaml["proxy-groups"]?.sequence)
    let entry = try #require(groups.first { $0["wayline-require-proxy"]?.string == "true" })
    let name = try #require(entry["name"]?.string)
    #expect(name != office)
    #expect(entry["proxies"]?.array(of: String.self) == [office])
    #expect(groups.filter { $0["wayline-require-proxy"] != nil }.count == 1)
    let expected = try [rule.expression(target: output.names.resolve(source.nodes[0].id)),
                        specific.expression(target: name), "MATCH,DIRECT"]
    #expect(rows == expected)
}

@Test func followingOtherTrafficUsesTheWholeTailAndAttributesGroupMembers() throws {
    let doc = try compilationDocument(routingProfile)
    let id = ConfigurationCatalog.identity(doc, doc[.nodes][0], .nodes)
    var member = PersonalRule()
    member.name = "示例规则"
    member.addresses = ["login.example.invalid"]
    var group = PersonalRule()
    group.name = "示例规则组"
    group.members = [member]
    group.exit = .unassigned
    var later = member.copy()
    later.exit = .reject
    for mode in RoutingMode.allCases {
        let library = try PersonalLibrary().replacingRules([group, later])
        let input = try compilationInput(doc, library: library, mode: mode, pin: id)
        let candidate = try MihomoBridge.Candidate(input, profile: "test", labels: [:])
        let root = try YAML.parse(String(decoding: candidate.output.yaml, as: UTF8.self))
        let rows = try #require(root["rules"]?.array(of: String.self))
        #expect(root["wayline-other-traffic"]?.string == "2")
        #expect(rows.prefix(2).elementsEqual(["DOMAIN,login.example.invalid,wl_follow_0", "DOMAIN,login.example.invalid,REJECT"]))
        let baseline = try MihomoCompiler.compile(compilationInput(doc, mode: mode, pin: id))
        let defaults = try YAML.parse(String(decoding: baseline.yaml, as: UTF8.self))
        #expect(Array(rows.dropFirst(2)) == defaults["rules"]?.array(of: String.self))
        let chain = mode == .global ? [try candidate.output.names.resolve(id)] : ["DIRECT"]
        func observe(_ marker: String?, age: Double = 0) -> Connection {
            observedRule(candidate, type: "Match", payload: "", indices: [rows.count - 1], chain: chain,
                         specialRules: "wl_other", rematchName: marker, age: age)
        }
        let hit = observe("wl_follow_0")
        #expect(hit.ruleID == member.id && hit.origin == .personal)
        #expect(hit.outletIDs == [mode == .global ? id : ProxyMember.direct.id])
        #expect(observe(nil).origin == .unknown)
        #expect(observe("wl_follow_1").origin == .unknown)
        #expect(observe("wl_follow_0", age: -1).origin == .unknown)
    }
}
