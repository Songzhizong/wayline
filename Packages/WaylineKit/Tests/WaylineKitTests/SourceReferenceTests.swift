import Foundation
import Testing
import WaylineDomain
@testable import WaylinePersistence

private let linkedSource = """
proxies:
  - name: East
    type: http
    server: East
    password: East
  - {name: Backup, type: http, dialer-proxy: East}
proxy-groups:
  - {name: Main, type: select, proxies: [East, 'East', East2, DIRECT], use: [East]} # East
  - {name: Other, type: select, proxies: [Main]}
rules:
  - DOMAIN,East,East
  - RULE-SET,East,Main,no-resolve
  - AND,((RULE-SET,East),(NETWORK,TCP)),Main
  - SUB-RULE,(RULE-SET,East),Main
  - MATCH,Main
sub-rules:
  Main:
    - RULE-SET,East,Main
rule-providers:
  East: {type: http, proxy: Main}
proxy-providers:
  East: {type: http, proxy: Main, override: {dialer-proxy: East}}
listeners:
  - {name: test, proxy: Main}
tunnels:
  - tcp,127.0.0.1:6553,127.0.0.1:53,Main
dns:
  nameserver-policy:
    'rule-set:East,Other': 'https://example.org/dns-query#Main&ecs=1'
tun:
  route-address-set: [East]
"""

@Test func nodeRenameChangesOnlyExactTargets() throws {
    let edited = try SourceYAML.applying(.fields(.nodes, 0, ["name": "东京 🐱"]), to: linkedSource)
    let node = try SourceYAML.parse(edited)
    #expect(node["proxies"]?[0]?["server"]?.string == "East")
    #expect(node["proxies"]?[0]?["password"]?.string == "East")
    #expect(node["proxies"]?[1]?["dialer-proxy"]?.string == "东京 🐱")
    let group = node["proxy-groups"]?[0]
    #expect(group?["proxies"]?.sequence?.compactMap(\.string) == ["东京 🐱", "东京 🐱", "East2", "DIRECT"])
    #expect(group?["use"]?[0]?.string == "East")
    #expect(node["rules"]?[0]?.string == "DOMAIN,East,东京 🐱")
    #expect(node["rules"]?[1]?.string == "RULE-SET,East,Main,no-resolve")
    #expect(node["proxy-providers"]?["East"]?["override"]?["dialer-proxy"]?.string == "东京 🐱")
    #expect(edited.contains("# East"))
}

@Test func groupFragmentUpdatesNestedGroupsAndPolicies() throws {
    let edited = try SourceYAML.applying(.fragment(.groups, 0, "{name: New, type: select, proxies: [East]}"), to: linkedSource)
    let node = try SourceYAML.parse(edited)
    #expect(node["proxy-groups"]?[1]?["proxies"]?[0]?.string == "New")
    #expect(node["rules"]?[1]?.string == "RULE-SET,East,New,no-resolve")
    #expect(node["rules"]?[2]?.string == "AND,((RULE-SET,East),(NETWORK,TCP)),New")
    #expect(node["rules"]?[3]?.string == "SUB-RULE,(RULE-SET,East),Main")
    #expect(node["sub-rules"]?["Main"]?[0]?.string == "RULE-SET,East,New")
    #expect(node["listeners"]?[0]?["proxy"]?.string == "New")
    #expect(node["tunnels"]?[0]?.string?.hasSuffix(",New") == true)
    #expect(node["dns"]?["nameserver-policy"]?["rule-set:East,Other"]?.string?.hasSuffix("#New&ecs=1") == true)
    #expect(node["rule-providers"]?["East"]?["proxy"]?.string == "New")
}

@Test func ruleSetReferencesHaveIndependentNamespace() throws {
    let edited = try SourceYAML.applying(.fields(.ruleProviders, 0, ["provider": "West"]), to: linkedSource)
    let node = try SourceYAML.parse(edited)
    #expect(node["rules"]?[0]?.string == "DOMAIN,East,East")
    #expect(node["rules"]?[1]?.string == "RULE-SET,West,Main,no-resolve")
    #expect(node["rules"]?[2]?.string == "AND,((RULE-SET,West),(NETWORK,TCP)),Main")
    #expect(node["rules"]?[3]?.string == "SUB-RULE,(RULE-SET,West),Main")
    #expect(node["sub-rules"]?["Main"]?[0]?.string == "RULE-SET,West,Main")
    #expect(node["tun"]?["route-address-set"]?[0]?.string == "West")
    #expect(node["dns"]?["nameserver-policy"]?["rule-set:West,Other"] != nil)
}

@Test func referencedDeletesAndConflictsFail() throws {
    for kind in [ResourceKind.groups, .ruleProviders, .nodes] {
        #expect(throws: SourceIssue.self) { try SourceYAML.applying(.delete(kind, [0]), to: linkedSource) }
    }
    for name in ["Main", "DIRECT", "Backup"] {
        #expect(throws: SourceIssue.self) {
            try SourceYAML.applying(.fields(.nodes, 0, ["name": name]), to: linkedSource)
        }
    }
    let doc = try SourceYAML.document(linkedSource, id: UUID(), version: UUID())
    #expect(!doc.usages(of: .nodes, indices: [0], deleting: true).isEmpty)
    #expect(doc.usages(of: .groups, indices: [1], deleting: true).isEmpty)
}

@Test func deletionIgnoresReferencesInsideBatch() throws {
    let text = """
    proxy-groups:
      - {name: A, type: select, proxies: [B]}
      - {name: B, type: select, proxies: [DIRECT]}
    rules: ['MATCH,DIRECT']
    """
    let doc = try SourceYAML.document(text, id: UUID(), version: UUID())
    #expect(doc.usages(of: .groups, indices: [1], deleting: true).count == 1)
    #expect(doc.usages(of: .groups, indices: [0,1], deleting: true).isEmpty)
    #expect(throws: SourceIssue.self) { try SourceYAML.applying(.delete(.groups, [1]), to: text) }
    let deleted = try SourceYAML.applying(.delete(.groups, [0,1]), to: text)
    #expect(try SourceYAML.parse(deleted)["proxy-groups"]?.sequence?.isEmpty == true)
}

@Test func rawRenameAndDeleteChecks() throws {
    let text = linkedSource.replacingOccurrences(of: "\n", with: "\r\n")
    let renamed = text.replacingOccurrences(of: "name: East", with: "name: West")
    let result = try SourceYAML.applying(.raw(renamed), to: text)
    #expect(result.contains("DOMAIN,East,West") && result.contains("# East\r\n"))
    let deleted = text.replacingOccurrences(of: "  East: {type: http, proxy: Main}\r\n", with: "")
    #expect(throws: SourceIssue.self) { try SourceYAML.applying(.raw(deleted), to: text) }
}

@Test func dialogDraftRoundTrip() throws {
    let yaml = "name: A\ntype: trojan\nport: 443\nextra: {keep: true}"
    let draft = try SourceYAML.draft(.nodes, yaml: yaml, fields: ["name":"B", "port":"444"])
    let restored = try SourceYAML.draft(.nodes, yaml: draft.yaml, fields: [:])
    #expect(restored.values["name"] == "B")
    #expect(restored.values["port"] == "444")
    #expect(try SourceYAML.parse(restored.yaml)["extra"]?["keep"]?.bool == true)
    let group = try SourceYAML.draft(.groups, yaml: "", fields: ["name":"G","type":"select","proxies":"A\nB"])
    #expect(group.values["proxies"] == "A\nB")
    let provider = try SourceYAML.draft(.ruleProviders, yaml: "Ads: {type: inline, payload: [a]}", fields: ["provider":"New"])
    #expect(try SourceYAML.parse(provider.yaml)["New"]?["payload"]?[0]?.string == "a")
    #expect(throws: SourceIssue.self) { try SourceYAML.draft(.ruleProviders, yaml: "a: {}\nb: {}", fields: [:]) }
}
