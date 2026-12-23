import Foundation
import Testing
import WaylineApplication
import WaylineDomain
@testable import WaylinePersistence

private func document(_ yaml: String = "rules: ['MATCH,DIRECT']") throws -> SourceDocument {
    try SourceYAML.document(yaml, id: UUID(), version: UUID())
}

private let examples = [
    "DOMAIN,a.example", "DOMAIN-SUFFIX,a.example", "DOMAIN-KEYWORD,api", "DOMAIN-WILDCARD,*.example",
    #"DOMAIN-REGEX,^a{1,3}\.example$"#, "GEOSITE,cn", "GEOIP,LAN", "SRC-GEOIP,CN",
    "IP-ASN,13335", "SRC-IP-ASN,1234", "IP-CIDR,192.0.2.0/24", "IP-CIDR6,2001:db8::/32",
    "SRC-IP-CIDR,::1/128", "IP-SUFFIX,0.0.0.8/8", "SRC-IP-SUFFIX,::8/8",
    "DST-PORT,80/443/8000-8100", "IN-PORT,7890", "SRC-PORT,65535", "NETWORK,tcp", "DSCP,0/32-63",
    "IN-TYPE,TUN/SOCKS", "IN-USER,A/B", "IN-NAME,Home/Work", "REMATCH-NAME,Home",
    "PROCESS-NAME,Example App", "PROCESS-PATH,/Applications/Example App.app/Contents/MacOS/Example",
    "PROCESS-PATH-WILDCARD,*/Example?", "PROCESS-NAME-WILDCARD,Example*",
    "PROCESS-NAME-REGEX,^a{1,3}$", "PROCESS-PATH-REGEX,^/usr/(local/)?bin/ssh$",
    "RULE-SET,Local", "AND,((NETWORK,TCP),(DST-PORT,443))", "OR,((IN-NAME,A),(IN-NAME,B))",
    "NOT,((NETWORK,TCP))", "SUB-RULE,(NETWORK,TCP)", "MATCH"
]

@Test func stableRuleForms() throws {
    for item in examples {
        let text = item + ",DIRECT"
        let parsed = ParsedRule(text)
        #expect(parsed.issue == nil, "\(item)")
        #expect(parsed.target == "DIRECT")
        if parsed.formSupported {
            var draft = RuleDraft()
            try draft.accept(parsed)
            #expect(draft.text == text)
            #expect(draft.fieldIssue == nil)
            draft.target = "出口 💡"
            #expect(draft.text == item + ",出口 💡")
        }
    }
    #expect(Set(RuleSettings.sections.flatMap(\.1)) == Set(examples.map { ParsedRule($0 + ",DIRECT").base }))
}

@Test func rejectMalformedRuleDrafts() throws {
    let raw = try document()
    var overrides = SourceOverrides()
    for value in ["UNKNOWN,x,DIRECT", "DOMAIN,example", "DOMAIN,,DIRECT", "DOMAIN,a,DIRECT,no-resolve",
                  "MATCH", "MATCH,DIRECT,src", "FINAL,DIRECT", "UID,501,DIRECT", "IP-CIDR,203.0.113.4/33,DIRECT",
                  "IP-CIDR,999.2.3.4/24,DIRECT", "IP-CIDR6,::1/129,DIRECT", "IP-ASN,AS1,DIRECT",
                  "DST-PORT,65536,DIRECT", "SRC-PORT,2-1,DIRECT", "IN-PORT,80//443,DIRECT",
                  "DST-PORT," + String(repeating: "1/", count: 28) + "1,DIRECT",
                  "DSCP,64,DIRECT", "NETWORK,icmp,DIRECT", "IN-USER,A/,DIRECT", "IN-TYPE,bad,DIRECT",
                  "GEOIP,CN,DIRECT,src,src", "SRC-GEOIP,CN,DIRECT,no-resolve",
                  "AND,((DOMAIN,x),(NETWORK,UDP),DIRECT", "OR,(),DIRECT", "NOT,((DOMAIN,x),(DOMAIN,y)),DIRECT",
                  "NOT,((MATCH,DIRECT)),DIRECT", "AND,((SUB-RULE,(DOMAIN,x),X)),DIRECT",
                  "RULE-SET,Missing,DIRECT", "SUB-RULE,(DOMAIN,x),Missing", "DOMAIN,a,Missing",
                  "MATCH,DIRECT\nMATCH,REJECT"] {
        #expect(throws: SourceIssue.self, "\(value)") { try overrides.apply(.rule(nil, value, append: false), to: raw) }
    }
    #expect(overrides.isEmpty)
}

@Test func preserveFormDraftsAndRawSpacing() throws {
    let text = " ip-cidr6 , 2001:db8::/32 , DIRECT , no-resolve "
    var draft = RuleDraft(text)
    #expect(draft.text == text && draft.noResolve)
    draft.select("DOMAIN")
    #expect(draft.payload.isEmpty && !draft.noResolve)
    draft.payload = "x.example"
    draft.select("IP-CIDR")
    #expect(draft.text == text)
    draft.target = "Proxy"
    #expect(draft.text == text.replacingOccurrences(of: "DIRECT", with: "Proxy"))
    draft.source = true
    #expect(draft.text == "SRC-IP-CIDR,2001:db8::/32,Proxy")
    draft.select("DOMAIN")
    #expect(draft.text == "DOMAIN,x.example,Proxy")
    draft.payload = "x,DIRECT"
    #expect(draft.fieldIssue != nil)
    let previous = draft.text
    #expect(throws: SourceIssue.self) { try draft.accept(ParsedRule("DOMAIN,,DIRECT")) }
    #expect(draft.text == previous)
    try draft.accept(ParsedRule("IP-ASN,123,DIRECT,src"))
    #expect(draft.source && draft.text == "IP-ASN,123,DIRECT,src")
    draft.select("MATCH")
    #expect(draft.text == "MATCH,DIRECT")
}

@Test func exactNestedReferencesAndRegexRename() throws {
    let raw = try document()
    var overrides = SourceOverrides()
    func change(_ edit: SourceChange) throws { try overrides.apply(edit, to: overrides.merge(raw)) }
    try change(.fragment(.nodes, nil, "{name: src, type: http, server: example.org, port: 80}"))
    try change(.fields(.ruleProviders, nil, ["provider":"Work", "type":"inline", "behavior":"domain", "payload":"example.org"]))
    let regex = "AND,((DOMAIN-REGEX,^(RULE-SET,Work)$),(NETWORK,tcp)),DIRECT"
    try change(.rule(nil, regex, append: false))
    #expect(try overrides.merge(raw).usages(of: .ruleProviders, indices: [0]).isEmpty)
    try change(.rule(nil, "DOMAIN-REGEX,^a{1,3}$,src", append: false))
    try change(.rule(nil, "AND,((RULE-SET,Work),(OR,((RULE-SET,Work),(PROCESS-NAME,src)))),src", append: true))
    #expect(throws: SourceIssue.self) { try change(.delete(.ruleProviders, [0])) }
    #expect(throws: SourceIssue.self) { try change(.delete(.nodes, [0])) }
    try change(.fields(.ruleProviders, 0, ["provider":"Office"]))
    try change(.fields(.nodes, 0, ["name":"no-resolve"]))
    let result = try overrides.merge(raw)
    #expect(result[.rules].map(\.yaml) == [regex, "DOMAIN-REGEX,^a{1,3}$,no-resolve",
        "AND,((RULE-SET,Office),(OR,((RULE-SET,Office),(PROCESS-NAME,src)))),no-resolve", "MATCH,DIRECT"])
    #expect(!result.mergeBlocked && result.text == raw.text)
}

@Test func validateSubRuleNamespacesAndCycles() throws {
    let source = """
    proxies: [{name: Work, type: http}]
    rule-providers: {Local: {type: inline, behavior: domain}}
    rules: ['SUB-RULE,(RULE-SET,Local),Work']
    sub-rules:
      Work: ['SUB-RULE,(NETWORK,TCP),Other']
      Other: ['MATCH,DIRECT']
    """
    let normal = try document(source)
    #expect(!normal.mergeBlocked && normal.usages(of: .nodes, indices: [0]).isEmpty)
    #expect(!normal.usages(of: .ruleProviders, indices: [0]).isEmpty)
    for value in ["SUB-RULE,(DOMAIN,x),Work", "SUB-RULE,(DOMAIN,x),Other", "SUB-RULE,(NETWORK,UDP),Bad",
                  "MATCH,Bad", "RULE-SET,Bad,DIRECT"] {
        let bad = try document(source.replacingOccurrences(of: "MATCH,DIRECT", with: value))
        #expect(bad.mergeBlocked && bad.mergedText.isEmpty)
    }
    #expect(try document("proxies: [{name: A}]\nrules: ['SUB-RULE,(DOMAIN,x),A']").mergeBlocked)
}

@Test func scalarSafetyOrderAndRestore() throws {
    let raw = try document("rules: ['MATCH,REJECT','DOMAIN,x,DIRECT','MATCH,DIRECT','FINAL,DIRECT']")
    var overrides = SourceOverrides()
    func change(_ edit: SourceChange) throws { try overrides.apply(edit, to: overrides.merge(raw)) }
    #expect(try overrides.merge(raw).mergeBlocked)
    try change(.delete(.rules, [0,3]))
    let expression = #"DOMAIN-REGEX,^a,,b{1,3}\.(x|y) # "z" 'abc'$,DIRECT"#
    try change(.rule(nil, expression, append: true))
    try change(.rule(nil, "MATCH,REJECT", append: false))
    let effective = try overrides.merge(raw)
    #expect(effective[.rules].map(\.yaml) == ["MATCH,REJECT", "DOMAIN,x,DIRECT", expression, "MATCH,DIRECT"])
    #expect(try SourceYAML.parse(effective.mergedText)["rules"]?.sequence?.compactMap(\.string) == effective[.rules].map(\.yaml))
    #expect(!effective.notices.isEmpty && effective.text == raw.text)
    try change(.restore(.rules, [0,1]))
    #expect(try overrides.merge(raw)[.rules].map(\.yaml) == ["MATCH,REJECT",expression] + raw[.rules].map(\.yaml))
}

@Test func refreshMissingTargetsAndSuspendedReferences() throws {
    let raw = try document("proxies: [{name: P}]")
    var overrides = SourceOverrides()
    try overrides.apply(.rule(nil, "DOMAIN,x,P", append: true), to: raw)
    let missing = try overrides.merge(document())
    #expect(missing.mergeBlocked && missing[.rules].first?.ruleIssue != nil)
    #expect(try overrides.merge(raw).mergedText != "")
    var local = SourceOverrides()
    try local.apply(.fragment(.nodes, nil, "{name: P, type: http, server: example.org, port: 80}"), to: document())
    let conflict = try local.merge(raw)
    #expect(!RuleChoices(conflict).nodes.contains("P"))
    #expect(throws: SourceIssue.self) { try local.apply(.rule(nil, "MATCH,P", append: false), to: conflict) }
}

@Test func privateRuleSummaryAndFiltering() async throws {
    let doc = try document("rules: [' domain ,x,DIRECT','IN-USER,SampleValue,DIRECT','AND,((IN-USER,B),(NETWORK,TCP)),DIRECT']")
    #expect(doc[.rules][1].title == "••••" && doc[.rules][2].ruleSummary == nil)
    #expect(!doc.preview.contains("SampleValue"))
    let found = try await SourceListing.make(doc, kind: .rules, scope: .all, type: "DOMAIN", query: "x")
    #expect(found.rows.count == 1 && found.rows.first?.ruleSummary?.target == "DIRECT")
}

@Test func directionDraftsPreserveAlternateSpellings() {
    for text in ["IP-CIDR6,::1/128,DIRECT,no-resolve", "RULE-SET,Test,DIRECT,no-resolve",
                 "GEOIP,LAN,DIRECT,src", "IP-ASN,1234,DIRECT,no-resolve,src"] {
        var draft = RuleDraft(text)
        draft.source.toggle()
        #expect(draft.fieldIssue == nil)
        draft.source.toggle()
        #expect(draft.text == text)
    }
}

@Test func disallowUnsafeNestedProviderRename() throws {
    let raw = try document()
    var overrides = SourceOverrides()
    try overrides.apply(.fields(.ruleProviders, nil, ["provider":"Local", "type":"inline", "behavior":"domain", "payload":"example.org"]), to: raw)
    try overrides.apply(.rule(nil, "NOT,((RULE-SET,Local)),DIRECT", append: true), to: overrides.merge(raw))
    let before = try overrides.merge(raw)
    #expect(throws: SourceIssue.self) {
        try overrides.apply(.fields(.ruleProviders, 0, ["provider":"Broken("]), to: before)
    }
    #expect(try overrides.merge(raw).mergedText == before.mergedText)
}

@Test func largeFilterAndCancellation() async throws {
    let rows = (0..<50_000).map { i in
        SourceRow(id: i, title: "DOMAIN,item\(i).example,DIRECT", type: "DOMAIN", detail: "", values: [:], yaml: "")
    }
    let doc = SourceDocument(id: UUID(), version: UUID(), text: "", preview: "", resources: [.rules: rows],
                             hasDNS: false, hasTUN: false)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await SourceListing.make(doc, kind: .rules, scope: .all, type: "", query: "item")
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    let last = try await SourceListing.make(doc, kind: .rules, scope: .original, type: "DOMAIN", query: "ITEM49999.")
    #expect(last.rows.map(\.id) == [49_999])
}

@Test func repeatedRestoreAndUpstreamChanges() throws {
    let rules = (0..<101).map { "DOMAIN,item\($0),DIRECT" }
    let yaml = "rules:\n" + rules.map { "  - \($0)" }.joined(separator: "\n")
    let raw = try document(yaml)
    var overrides = SourceOverrides()
    try overrides.apply(.delete(.rules, Set(0..<101)), to: raw)
    let changed = try document(yaml.replacingOccurrences(of: ",DIRECT", with: ",REJECT"))
    let upstream = try overrides.merge(changed)
    #expect(upstream[.rules].count == 101 && upstream.removedCount == 101)
    let again = try overrides.merge(raw)
    #expect(again[.rules].isEmpty)
    try overrides.apply(.restore(.rules, Set(stride(from: 0, through: 100, by: 2))), to: again)
    let restored = try overrides.merge(raw)
    #expect(restored[.rules].map(\.yaml) == rules.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil })
    try overrides.apply(.rule(nil, rules[0], append: true), to: restored)
    let duplicate = try overrides.merge(raw)
    #expect(duplicate.notices.contains { $0.contains("完全相同") })
    #expect(duplicate[.rules].last?.origin == .append)
}
