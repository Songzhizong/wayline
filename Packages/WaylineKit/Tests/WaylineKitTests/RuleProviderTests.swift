import Foundation
import Testing
import WaylineApplication
import WaylineDomain
import Yams
@testable import WaylinePersistence

private func snapshot(_ text: String = "rules: ['MATCH,DIRECT']") throws -> SourceDocument {
    try SourceYAML.document(text, id: UUID(), version: UUID())
}

private func added(_ yaml: String, to source: String = "rules: ['MATCH,DIRECT']") throws -> SourceDocument {
    let raw = try snapshot(source)
    var overrides = SourceOverrides()
    try overrides.apply(.fragment(.ruleProviders, nil, yaml), to: raw)
    return try overrides.merge(raw)
}

@Test func ruleProviderCombinations() throws {
    for type in ["http", "file"] {
        for behavior in RuleProviderSettings.behaviors {
            for format in ["yaml","text","mrs"] {
                let origin = type == "http" ? "url: 'https://example.org/rules'" : "path: ./rules/sample"
                let yaml = "Sample: {type: \(type), behavior: \(behavior), format: \(format), \(origin)}"
                if format == "mrs" && behavior == "classical" {
                    #expect(throws: SourceIssue.self) { try added(yaml) }
                } else {
                    let result = try added(yaml)
                    #expect(!result.mergeBlocked && result[.ruleProviders][0].values["format"] == format)
                }
            }
        }
    }
}

@Test func invalidProviderSchemaAndReferences() throws {
    for entry in ["type: http", "type: inline, behavior: domain", "type: inline, behavior: domain, payload: []",
                  "type: file, behavior: domain", "type: file, behavior: ipcidr, path: ../outside",
                  "type: file, behavior: domain, path: /absolute", "type: other, behavior: domain",
                  "type: inline, behavior: other, payload: [a]", "type: inline, behavior: domain, payload: hello",
                  "type: inline, behavior: domain, payload: [123]", "type: inline, behavior: domain, payload: [true]",
                  "type: inline, behavior: domain, payload: [a], url: 'https://example.org'",
                  "type: http, behavior: domain, url: 'file:///example'", "type: inline, behavior: classical, payload: ['MATCH,DIRECT']"] {
        #expect(throws: SourceIssue.self) { try added("P: {\(entry)}") }
    }
    for suffix in ["proxy: Missing", "interval: -1", "interval: 9223372037", "interval: '60'", "size-limit: -1",
                   "size-limit: 9223372036854775808", "size-limit: true", "format: zip", "header: [test]",
                   "header: {X: value}", "header: {X: [123]}", "header: {'Bad Name': [sample]}",
                   "header: {X: [\"a\\nb\"]}", "path-in-bundle: ../outside"] {
        #expect(throws: SourceIssue.self) {
            try added("P: {type: http, behavior: domain, url: 'https://example.org', \(suffix)}")
        }
    }
    for name in ["", " A", "A ", "A,B"] {
        #expect(throws: SourceIssue.self) { try added("'\(name)': {type: inline, behavior: domain, payload: [a]}") }
    }
}

@Test func providerContentGrammar() throws {
    let examples: [(String, [String], [String])] = [
        ("domain",["a.example",".example.org","+.example.org","*.example.org","*.*.example.org"],
         ["https://example.org","a..b","a.","a/b","app*.example.org","a.+.org","DOMAIN,x","- a"," a"]),
        ("ipcidr",["0.0.0.0/0","192.0.2.1/32","::/0","2001:db8::1/128"],
         ["::1","::/129","192.0.2.256/32","203.0.113.4/33","IP-CIDR,192.0.2.0/24"]),
        ("classical",["DOMAIN-SUFFIX,example.org","IP-CIDR,192.0.2.0/24,no-resolve","IP-ASN,42,src","NETWORK,tcp",
                      "PROCESS-PATH,/Applications/Example App","DOMAIN-REGEX,^a{1,3}$",
                      "AND,((NETWORK,UDP),(OR,((DST-PORT,80),(DST-PORT,443))))"],
         ["DOMAIN,x,DIRECT","MATCH","MATCH,DIRECT","UID,100","RULE-SET,P","SUB-RULE,(NETWORK,TCP),P",
          "NOT,((RULE-SET,P))","AND,((NETWORK,UDP),(NETWORK,bad))","IP-ASN,123,Bad"])
    ]
    for (behavior, valid, invalid) in examples {
        let contents = (valid + ["",valid[0]] + invalid).joined(separator:"\r\n")
        let report = try RuleProviderSettings.Report.check(contents, behavior: behavior)
        #expect(report.count == valid.count + invalid.count + 1)
        #expect(report.duplicates == 1 && report.errors == invalid.count)
        #expect(report.examples.first?.line == valid.count + 3 && report.examples.count == 4)
    }
}

@Test func structuredProviderRoundTrip() throws {
    let fields = ["provider":"123", "type":"http", "behavior":"domain", "url":"https://example.org/sample",
                  "interval":"0", "size-limit":"1048577", "path-in-bundle":"geo/site/example.mrs",
                  "header":NodeHeader.field([.init(name:"X-Test",value:"sample"), .init(name:"x-test",value:"true")]),
                  "payload":"+.example.org\r\n\nfalse\n123"]
    let draft = try SourceYAML.draft(.ruleProviders, yaml:"", fields:fields)
    let parsed = try SourceYAML.parse(draft.yaml)
    let entry = try #require(parsed.mapping?.first)
    #expect(entry.key.tag == Tag(.str))
    #expect(entry.value["interval"]?.tag == Tag(.int) && entry.value["interval"]?.int == 0)
    #expect(entry.value["size-limit"]?.int == 1048577)
    #expect(entry.value["header"]?["X-Test"]?.sequence?.compactMap(\.string) == ["sample","true"])
    #expect(entry.value["payload"]?.sequence?.allSatisfy { $0.tag == Tag(.str) } == true)
    let saved = try added(draft.yaml)
    #expect(saved[.ruleProviders][0].values["payload"] == "+.example.org\nfalse\n123")
    #expect(!saved.mergedPreview.contains("example.org") && !saved.mergedPreview.contains("sample"))
    let cleared = try SourceYAML.draft(.ruleProviders, yaml: draft.yaml, fields:["header":"", "path-in-bundle":"", "payload":""])
    #expect(cleared.values["header"] == nil && cleared.values["payload"] == nil && cleared.values["path-in-bundle"] == nil)
}

@Test func providerDraftSwitchingAndUnknowns() throws {
    let yaml = """
    P:
      type: http
      url: https://example.org/example
      behavior: domain
      format: mrs
      proxy: DIRECT
      interval: 60
      path: ./cache
      header: {X: [sample]}
      extra: {flag: true}
      payload: [example.org]
    """
    let original = try SourceYAML.draft(.ruleProviders, yaml: yaml, fields: [:])
    var values = original.values
    var draft = RuleProviderDraft()
    draft.change("behavior", to:"classical", fields:&values)
    #expect(values["format"] == "yaml" && values["payload"] == "")
    draft.change("payload", to:"NETWORK,UDP", fields:&values)
    draft.change("behavior", to:"domain", fields:&values)
    #expect(values["format"] == "mrs" && values["payload"] == "example.org")
    draft.change("type", to:"inline", fields:&values)
    draft.change("payload", to:"one.org", fields:&values)
    let inline = try SourceYAML.draft(.ruleProviders, yaml: yaml, fields:values)
    let node = try SourceYAML.parse(inline.yaml)["P"]
    for field in ["url","header","path","interval","proxy","format"] { #expect(node?[field] == nil) }
    #expect(node?["extra"]?["flag"]?.bool == true)
    draft.change("type", to:"http", fields:&values)
    #expect(original.values.allSatisfy { values[$0.key] == $0.value })
    draft.change("behavior", to:"classical", fields:&values)
    #expect(values["payload"] == "NETWORK,UDP")
    draft.change("type", to:"inline", fields:&values)
    draft.change("behavior", to:"domain", fields:&values)
    #expect(values["payload"] == "one.org")
}

@Test func providerDependenciesAndBehavior() throws {
    for (field, behavior) in [("force-domain","domain"),("skip-domain","domain"),("skip-src-address","ipcidr"),("skip-dst-address","ipcidr")] {
        let source = try snapshot("sniffer: {\(field): ['rule-set:P']}")
        var overrides = SourceOverrides()
        let bad = behavior == "domain" ? "ipcidr" : "domain"
        let valid = behavior == "domain" ? "example.org" : "192.0.2.1/32"
        let invalid = behavior == "domain" ? "192.0.2.1/32" : "example.org"
        try overrides.apply(.fields(.ruleProviders,nil,["provider":"P","type":"inline","behavior":behavior,"payload":valid]), to:source)
        let saved = try overrides.merge(source)
        #expect(saved[.ruleProviders][0].providerUseCount == 1)
        #expect(!saved.mergeBlocked && saved.hasOriginalReference(to:.ruleProviders,index:0))
        #expect(throws: SourceIssue.self) { try overrides.apply(.delete(.ruleProviders,[0]),to:saved) }
        #expect(throws: SourceIssue.self) { try overrides.apply(.fields(.ruleProviders,0,["provider":"Renamed"]),to:saved) }
        #expect(throws: SourceIssue.self) { try overrides.apply(.fields(.ruleProviders,0,["behavior":bad,"payload":invalid]),to:saved) }
    }
}

@Test func providerDNSAndSnifferRename() throws {
    let source = """
    rule-providers:
      P: {type: inline, behavior: domain, payload: [P]}
    dns:
      fake-ip-filter-mode: rule
      fake-ip-filter: ['RULE-SET,P,real-ip']
      nameserver-policy: {'rule-set:P,Other': 192.0.2.53}
    sniffer:
      skip-domain: ['rule-set:P,Other']
    tun:
      route-address-set: [P]
    """
    let edited = try SourceYAML.applying(.fields(.ruleProviders,0,["provider":"Work"]), to:source)
    let node = try SourceYAML.parse(edited)
    #expect(node["rule-providers"]?["Work"]?["payload"]?[0]?.string == "P")
    #expect(node["dns"]?["fake-ip-filter"]?[0]?.string == "RULE-SET,Work,real-ip")
    #expect(node["dns"]?["nameserver-policy"]?["rule-set:Work,Other"] != nil)
    #expect(node["sniffer"]?["skip-domain"]?[0]?.string == "rule-set:Work,Other")
    #expect(node["tun"]?["route-address-set"]?[0]?.string == "Work")
}

@Test func suspendedProviderProtectsDownloadProxy() throws {
    let source = try snapshot("proxies: [{name: A, type: http}]")
    var overrides = SourceOverrides()
    try overrides.apply(.fragment(.ruleProviders,nil,"P: {type: http, behavior: domain, proxy: A, url: 'https://example.org'}"),to:source)
    let changed = try snapshot(source.text + "\nrule-providers: {P: {type: inline, behavior: domain, payload: [a]}}")
    let suspended = try overrides.merge(changed)
    #expect(suspended.mergeBlocked && suspended.usages(of:.nodes,indices:[0]).count == 1)
    #expect(throws: SourceIssue.self) { try overrides.apply(.delete(.nodes,[0]),to:suspended) }
    #expect(try overrides.merge(snapshot()).mergeBlocked)
    #expect(try !overrides.merge(source).mergeBlocked)
}

@Test func providerCacheAndBehaviorDiagnostics() throws {
    let http = "A: {type: http, behavior: domain, path: ./rules/sample, url: 'https://example.org'}"
    let file = "B: {type: file, behavior: domain, path: rules/sample}"
    #expect(throws: SourceIssue.self) { try added(http, to:"rule-providers:\n  " + file) }
    let bad = try snapshot("rule-providers:\n  " + http + "\n  " + file)
    let result = try SourceOverrides().merge(bad)
    #expect(result.mergeBlocked && result[.ruleProviders][0].providerIssue != nil)
    let shared = try added("C: {type: file, behavior: domain, path: ./rules/sample}",to:"rule-providers:\n  "+file)
    #expect(!shared.mergeBlocked && !shared.notices.isEmpty)
    let missing = try snapshot("dns: {fake-ip-filter: ['rule-set:Missing']}")
    #expect(try SourceOverrides().merge(missing).mergeBlocked)
    let incompatible = try snapshot("dns: {fake-ip-filter: ['rule-set:P']}\nrule-providers: {P: {type: inline, behavior: ipcidr, payload: ['::1/128']}}")
    #expect(try SourceOverrides().merge(incompatible).mergeBlocked)
}

@Test func largeProviderPayloadAndFiltering() async throws {
    let lines = (0..<50000).map { "host\($0).example" }
    let text = lines.joined(separator:"\n")
    let check = try RuleProviderSettings.Report.check(text,behavior:"domain")
    #expect(check.count == 50000 && check.errors == 0)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try RuleProviderSettings.Report.check(text,behavior:"domain")
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    let values = ["provider":"Local","type":"inline","behavior":"domain","payload":lines.prefix(10000).joined(separator:"\n")]
    let draft = try SourceYAML.draft(.ruleProviders,yaml:"",fields:values)
    let doc = try added(draft.yaml)
    #expect(doc[.ruleProviders][0].values["payload"] == values["payload"])
    let listing = try await SourceListing.make(doc,kind:.ruleProviders,scope:.all,type:"inline",query:"",behavior:"domain")
    #expect(listing.rows.count == 1)
    let hidden = try await SourceListing.make(doc,kind:.ruleProviders,scope:.all,type:"",query:"host42",behavior:"")
    #expect(hidden.rows.isEmpty)
}

@Test func missingProviderRepairAndProxyRename() throws {
    let raw = try snapshot("sniffer: {force-domain: ['rule-set:Work']}")
    var overrides = SourceOverrides()
    #expect(throws: SourceIssue.self) {
        try overrides.apply(.fields(.ruleProviders,nil,["provider":"Work","type":"inline","behavior":"ipcidr","payload":"::/0"]),to: raw)
    }
    func edit(_ change: SourceChange) throws { try overrides.apply(change, to: overrides.merge(raw)) }
    try edit(.fragment(.nodes,nil,"{name: A, type: http, server: example.org, port: 80}"))
    try edit(.fragment(.ruleProviders,nil,"Work: {type: http, behavior: domain, proxy: A, url: 'https://example.org/A', payload: [A]}"))
    try edit(.fields(.nodes,0,["name":"B"]))
    let result = try overrides.merge(raw)
    let fields = result[.ruleProviders][0].values
    #expect(!result.mergeBlocked && fields["proxy"] == "B")
    #expect(fields["payload"] == "A" && fields["url"] == "https://example.org/A")
}

@Test func providerCopyAndAutomaticCacheWarning() throws {
    let original = "A: {type: http, behavior: domain, path: ./cache, url: 'https://example.org/list'}"
    let copied = try SourceYAML.draft(.ruleProviders,yaml:original,fields:["provider":"B","path":""])
    #expect(copied.values["path"] == nil)
    let automatic = try SourceYAML.draft(.ruleProviders,yaml:original,fields:["path":""])
    let result = try added(copied.yaml,to:"rule-providers:\n" + automatic.yaml.split(separator:"\n").map { "  " + $0 }.joined(separator:"\n"))
    #expect(!result.mergeBlocked && result.notices.contains { $0.contains("自动缓存") })
}

@Test func providerBackupRoundTripWithSpecialCharacters() throws {
    let condition = #"DOMAIN-REGEX,^api[0-9]{1,3}\.example\.org$"#
    let fields = ["provider":"Example", "type":"file", "path":"./rules/example.txt", "format":"text",
                  "behavior":"classical", "payload":condition + "\nPROCESS-NAME,Example App"]
    let draft = try SourceYAML.draft(.ruleProviders, yaml:"", fields: fields)
    let result = try added(draft.yaml)
    #expect(result[.ruleProviders][0].values["payload"] == fields["payload"])
    #expect(try SourceYAML.parse(result.mergedText)["rule-providers"]?["Example"]?["payload"]?[0]?.string == condition)
}
