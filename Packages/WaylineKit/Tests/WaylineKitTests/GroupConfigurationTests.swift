import Foundation
import Testing
import WaylineDomain
import WaylineApplication
@testable import WaylinePersistence

private func groupsSource(_ text: String = """
proxies:
  - {name: A, type: http, server: example.org, port: 80}
proxy-groups:
  - {name: Base, type: select, proxies: [A]}
proxy-providers:
  Main: {type: inline, payload: [{name: Remote, type: http, server: example.invalid, port: 80}]}
rules: ['MATCH,Base']
""") throws -> SourceDocument {
    try SourceYAML.document(text, id: UUID(), version: UUID())
}

@Test func groupFormsRoundTripAndPreserveExtras() throws {
    let raw = try groupsSource()
    for type in GroupSettings.types {
        var overrides = SourceOverrides()
        var fields = ["name":"Local", "type":type, "proxies":"A\nBase\nDIRECT", "use":"Main", "lazy":"false",
                      "interval":"300", "timeout":"2500", "max-failed-times":"3", "expected-status":"200/204/301-302",
                      "hidden":"true", "disable-udp":"false", "filter":"HK|香港", "exclude-filter":"VIP", "exclude-type":"VMess|Http",
                      "empty-fallback":"REJECT", "url":"https://example.org/test"]
        switch type {
        case "select": fields["default-selected"] = "Base"
        case "url-test": fields["tolerance"] = "50"
        case "load-balance": fields["strategy"] = "sticky-sessions"
        default: break
        }
        let draft = try SourceYAML.draft(.groups, yaml:"extra: {list: [one, two]}", fields:fields)
        #expect(draft.values == fields)
        try overrides.apply(.fragment(.groups, nil, draft.yaml), to: raw)
        let result = try overrides.merge(raw)
        #expect(result.text == raw.text && !result.mergeBlocked)
        #expect(result[.groups][1].values == fields)
        try overrides.apply(.fields(.groups, 1, ["proxies":"DIRECT\nA\nBase","use":"","interval":""]), to: result)
        let reopened = try JSONDecoder().decode(SourceOverrides.self, from: JSONEncoder().encode(overrides)).merge(raw)
        let row = reopened[.groups][1]
        #expect(row.values["proxies"] == "DIRECT\nA\nBase")
        #expect(row.values["use"] == nil && row.values["interval"] == nil)
        #expect(try SourceYAML.parse(row.yaml)["extra"]?["list"]?.sequence?.count == 2)
        try overrides.apply(.delete(.groups, [1]), to: reopened)
        #expect(try overrides.merge(raw).mergedText == raw.text)
    }
}

@Test func groupDraftSwitches() throws {
    var draft = GroupDraft()
    var fields = ["type":"select","default-selected":"A","use":"Main"]
    func change(_ key: String, _ value: String) { draft.change(key, to: value, fields: &fields) }
    change("type","url-test")
    change("tolerance","100")
    change("type","load-balance")
    change("strategy","sticky-sessions")
    change("hash-key","in-user")
    change("strategy","round-robin")
    #expect(fields["hash-key"] == "")
    change("strategy","consistent-hashing")
    #expect(fields["hash-key"] == "in-user")
    change("include-all-providers","true")
    #expect(fields["use"] == "" && fields["include-all-providers"] == "true")
    change("include-all-proxies","true")
    change("type","url-test")
    let yaml = try SourceYAML.draft(.groups, yaml:"", fields:fields)
    #expect(yaml.values == ["type":"url-test","tolerance":"100","include-all":"true"])
    change("include-all-providers","false")
    change("type","select")
    let active = try SourceYAML.draft(.groups, yaml:yaml.yaml, fields:fields)
    #expect(active.values == ["type":"select","default-selected":"A","include-all-proxies":"true","use":"Main"])
}

@Test func invalidGroupFragmentsAndFields() throws {
    let raw = try groupsSource()
    for fragment in [
        "type: select", "type: select, proxies: [A], tolerance: 2", "type: relay, proxies: [A]", "type: smart, proxies: [A]",
        "type: select, proxies: A", "type: select, proxies: [A, A]", "type: select, proxies: [Missing]",
        "type: select, use: [Unknown]", "type: select, use: Main", "type: select, proxies: [A], lazy: 'false'",
        "type: url-test, proxies: [A], tolerance: 65536","type: select, proxies: [A], empty-fallback: Base",
        "type: select, proxies: [A], empty-fallback: Missing", "type: fallback, proxies: [A], timeout: -1",
        "type: fallback, proxies: [A], interval: '300'", "type: select, proxies: [A], expected-status: 401-200",
        "type: url-test, proxies: [A], url: invalid", "type: load-balance, strategy: random, proxies: [A]",
        "type: load-balance, strategy: round-robin, hash-key: in-user, proxies: [A]",
        "type: select, proxies: [A], include-all: 'true'", "type: select, proxies: [A], filter: [x]"
    ] {
        var overrides = SourceOverrides()
        #expect(throws: SourceIssue.self) {
            try overrides.apply(.fragment(.groups, nil, "{name: Test, " + fragment + "}"), to: raw)
        }
        #expect(overrides.isEmpty)
    }
    var overrides = SourceOverrides()
    #expect(throws: SourceIssue.self) {
        try overrides.apply(.fields(.groups, nil, ["type":"select","name":"Local","proxies":"Missing"]), to: raw)
    }
}

@Test func dynamicGroupRefreshAndRecovery() throws {
    let raw = try groupsSource()
    #expect(raw.proxyProviderNames == ["Main"])
    var overrides = SourceOverrides()
    try overrides.apply(.fragment(.groups, nil, "{name: Local, type: select, use: [Main], default-selected: Remote}"), to: raw)
    let empty = try groupsSource("rules: ['MATCH,DIRECT']")
    let missing = try overrides.merge(empty)
    #expect(missing.mergeBlocked && missing.mergedText.isEmpty && missing.addedCount == 1)
    #expect(missing[.groups][0].groupIssue != nil)
    #expect(try !overrides.merge(raw).mergeBlocked)
    #expect(throws: SourceIssue.self) {
        try overrides.apply(.fields(.groups, 0, ["include-all-providers":"true"]), to: missing)
    }
    try overrides.apply(.fields(.groups, 0, ["use":"","include-all-proxies":"true","filter":"NoMatch"]), to: missing)
    let valid = try overrides.merge(empty)
    #expect(!valid.mergeBlocked && valid[.groups][0].detail.contains("全部节点"))
    let legacy = try groupsSource("proxy-groups: [{name: Legacy, type: relay, proxies: [DIRECT]}]")
    #expect(try SourceOverrides().merge(legacy).mergeBlocked)
}

@Test func groupReferencesAndDefaultRename() throws {
    let raw = try groupsSource()
    var overrides = SourceOverrides()
    try overrides.apply(.fragment(.nodes, nil, "{name: Local, type: http, server: example.org, port: 80}"), to: raw)
    let group = "{name: Test, type: select, proxies: [Local], default-selected: Local, empty-fallback: Local, filter: Local}"
    try overrides.apply(.fragment(.groups, nil, group), to: overrides.merge(raw))
    let before = try overrides.merge(raw)
    #expect(before.usages(of: .nodes, indices: [1]).count == 3)
    #expect(throws: SourceIssue.self) { try overrides.apply(.delete(.nodes,[1]), to:before) }
    try overrides.apply(.fields(.nodes,1,["name":"Renamed"]), to:before)
    let updated = try overrides.merge(raw)
    let item = updated[.groups][1]
    for key in ["proxies","default-selected","empty-fallback"] { #expect(item.values[key] == "Renamed") }
    #expect(item.values["filter"] == "Local" && updated.text == raw.text)
}

@Test func groupChoicesAndLargeSource() async throws {
    let nodes = (0..<1200).map { "  - {name: N\($0), type: http}" }.joined(separator:"\n")
    let source = try groupsSource("""
    proxies:
    \(nodes)
      - {name: Indirect, type: http, dialer-proxy: Child}
    proxy-groups:
      - {name: Base, type: select, proxies: [DIRECT]}
      - {name: Child, type: fallback, proxies: [Base]}
      - {name: Last, type: url-test, include-all: true}
    """)
    #expect(source.groupExclusions(index:0) == ["Base","Child","Indirect","Last"])
    #expect(source.groupExclusions(index:nil).isEmpty)
    let result = try await SourceListing.make(source, kind:.groups, scope:.all, type:"url-test", query:"全部节点")
    #expect(result.rows.map(\.title) == ["Last"])
}

@Test func dynamicDialerCyclesAndWarnings() throws {
    let raw = try groupsSource("rules: ['MATCH,DIRECT']")
    var overrides = SourceOverrides()
    try overrides.apply(.fields(.groups,nil,["type":"select","name":"G","include-all":"true"]), to: raw)
    let dialer = "{name: HK, type: http, server: example.org, port: 80, dialer-proxy: G}"
    let current = try overrides.merge(raw)
    #expect(throws: SourceIssue.self) { try overrides.apply(.fragment(.nodes,nil,dialer), to: current) }
    let dynamic = "proxies: [\(dialer)]\nproxy-groups: [{name: G, type: select, include-all-proxies: true"
    for (option, blocked) in [("",true),(", filter: 'HK|JP'",true),(", filter: '^JP$'",false),
                               (", exclude-filter: HK",false),(", exclude-type: Http",false)] {
        let source = try groupsSource(dynamic + option + "}]")
        #expect(try SourceOverrides().merge(source).mergeBlocked == blocked)
    }
    let possible = try SourceOverrides().merge(groupsSource(dynamic + ", filter: '^H.*'}]"))
    #expect(!possible.mergeBlocked && possible.notices.contains { $0.contains("可能") })
    let afterRefresh = try overrides.merge(groupsSource("proxies: [\(dialer)]"))
    #expect(afterRefresh.mergeBlocked && afterRefresh.addedCount == 1)
}

@Test func suspendedGroupKeepsDependencies() throws {
    let raw = try groupsSource()
    var overrides = SourceOverrides()
    try overrides.apply(.fragment(.nodes,nil,"{name: Local, type: http, server: example.org, port: 80}"),to:raw)
    let group = "{name: Team, type: select, proxies: [Local], default-selected: Local, empty-fallback: Local}"
    try overrides.apply(.fragment(.groups,nil,group),to:overrides.merge(raw))
    let updated = try groupsSource("proxy-groups: [{name: Team, type: select, proxies: [DIRECT]}]")
    let blocked = try overrides.merge(updated)
    #expect(blocked.usages(of:.nodes, indices:[0]).count == 3)
    #expect(!blocked.hasOriginalReference(to:.nodes,index:0))
    #expect(throws: SourceIssue.self) { try overrides.apply(.delete(.nodes,[0]),to:blocked) }
    try overrides.apply(.fields(.nodes,0,["name":"New"]),to:blocked)
    let restored = try overrides.merge(raw)
    #expect(!restored.mergeBlocked)
    for key in ["proxies","default-selected","empty-fallback"] { #expect(restored[.groups][1].values[key] == "New") }
}

@Test func rejectNewAmbiguousTargetsAndPreserveExistingOnes() throws {
    let raw = try groupsSource("rules: ['MATCH,DIRECT']")
    var overrides = SourceOverrides()
    try overrides.apply(.fragment(.nodes,nil,"{name: A, type: http, server: example.org, port: 80}"),to:raw)
    try overrides.apply(.fields(.groups,nil,["name":"G","type":"select","proxies":"A"]),to:overrides.merge(raw))
    let collision = try overrides.merge(groupsSource())
    try overrides.apply(.fields(.groups,1,["hidden":"true"]),to:collision)
    for extra in ["proxies: [A]", "proxies: [DIRECT], empty-fallback: A", "include-all: true, default-selected: A"] {
        #expect(throws: SourceIssue.self) {
            try overrides.apply(.fragment(.groups,nil,"{name: T, type: select, \(extra)}"),to:collision)
        }
    }
    #expect(throws: SourceIssue.self) {
        try overrides.apply(.fields(.groups,nil,["name":"T","type":"select","proxies":"A"]),to:collision)
    }
}

@Test func exactStructuredNamesAndInvalidUpstreamGroups() throws {
    let original = try groupsSource("""
    proxies: [{name: ' A ', type: http}, {name: A, type: http}]
    proxy-groups: [{name: G, type: select, proxies: [' A ']}]
    """)
    #expect(original.usages(of:.nodes,indices:[0]).count == 1)
    #expect(original.usages(of:.nodes,indices:[1]).isEmpty)
    var overrides = SourceOverrides()
    #expect(throws: SourceIssue.self) { try overrides.apply(.delete(.nodes,[0]),to:original) }
    for name in [" A ", "A\nB", "A\tB", "A\u{2028}B"] {
        #expect(throws: SourceIssue.self) {
            try overrides.apply(.fields(.groups,nil,["name":name,"type":"select","proxies":"DIRECT"]),to:original)
        }
    }
    for definition in ["{type: select, proxies: [DIRECT]}", "{name: ' ', type: select, proxies: [DIRECT]}",
                       "{name: DIRECT, type: select, proxies: [REJECT]}",
                       "{name: X, type: select, proxies: [DIRECT]}, {name: X, type: select, proxies: [REJECT]}",
                       "{name: Node, type: select, proxies: [DIRECT]}"] {
        let upstream = try groupsSource("proxies: [{name: Node, type: http}]\nproxy-groups: [\(definition)]")
        let result = try overrides.merge(upstream)
        #expect(result.mergeBlocked && result.text == upstream.text && result.mergedText.isEmpty)
    }
}

@Test func groupFilterSyntaxAliasesAndDuplicates() throws {
    let raw = try groupsSource()
    var overrides = SourceOverrides()
    for pattern in ["[", "(", "HK\u{60}(", "foo)"] {
        for key in ["filter", "exclude-filter"] {
            #expect(throws: SourceIssue.self) {
                try overrides.apply(.fields(.groups,nil,["name":"G","type":"select","include-all":"true",key:pattern]),to:raw)
            }
        }
    }
    let invalid = try groupsSource("proxy-groups: [{name: G, type: select, proxies: [DIRECT], filter: '['}]")
    #expect(try overrides.merge(invalid).mergeBlocked)
    let yaml = "{name: G, type: select, include-all: true, proxies: [A], filter: 'A\u{60}B', exclude-type: ' ss |VMess|SS|future | vmess'}"
    try overrides.apply(.fragment(.groups,nil,yaml),to:raw)
    let result = try overrides.merge(raw)
    #expect(result[.groups][1].values["exclude-type"] == "Shadowsocks|VMess|future")
    #expect(!result.mergeBlocked && result.notices.contains { $0.contains("重复") })
}

@Test func groupDraftAcrossYAMLAndLargeList() throws {
    var fields = ["type":"select","name":"G","use":"Main","default-selected":"A"]
    var draft = GroupDraft()
    draft.acceptYAML(fields)
    draft.change("include-all-providers",to:"true",fields:&fields)
    draft.change("type",to:"url-test",fields:&fields)
    let yaml = try SourceYAML.draft(.groups,yaml:"",fields:fields).yaml
    fields = try SourceYAML.draft(.groups,yaml:yaml + "\nhidden: true",fields:[:]).values
    draft.acceptYAML(fields)
    draft.change("include-all-providers",to:"false",fields:&fields)
    draft.change("type",to:"select",fields:&fields)
    #expect(fields["use"] == "Main" && fields["default-selected"] == "A" && fields["hidden"] == "true")
    #expect(GroupSettings.incompatible(["type":"select","tolerance":"42"])?.contains("tolerance") == true)
    fields["proxies"] = (0..<1200).map { "P\($0)" }.joined(separator:"\n")
    draft.acceptYAML(fields)
    let first = draft.members[0].id
    draft.replace(Array(draft.members.reversed()),fields:&fields)
    #expect(draft.members.last?.id == first && draft.selected.count == 1200)
    draft.replace(Array(draft.members.prefix(2)),fields:&fields)
    #expect(draft.serialized(fields)["proxies"] == "P1199\nP1198")
    draft.acceptYAML(["proxies":"X\nX"])
    #expect(draft.members[0].id != draft.members[1].id)
}

@Test func defaultSelectionRemovalAndDynamicRename() throws {
    let raw = try groupsSource()
    for dynamic in [false,true] {
        var overrides = SourceOverrides()
        var fields = ["name":"G","type":"select","proxies":"A\nDIRECT","default-selected":"A"]
        if dynamic { fields["use"] = "Main" }
        try overrides.apply(.fields(.groups,nil,fields),to:raw)
        var draft = GroupDraft()
        draft.acceptYAML(fields)
        draft.replace([.init("DIRECT")],fields:&fields)
        #expect(draft.clearedDefault == !dynamic)
        try overrides.apply(.fields(.groups,1,["proxies":"DIRECT"]),to:overrides.merge(raw))
        #expect(try overrides.merge(raw)[.groups][1].values["default-selected"] == (dynamic ? "A" : nil))
    }
    var local = SourceOverrides()
    try local.apply(.fragment(.nodes,nil,"{name: Local, type: http, server: example.org, port: 80}"),to:raw)
    try local.apply(.fields(.groups,nil,["name":"G","type":"select","include-all":"true","default-selected":"Local"]),to:local.merge(raw))
    try local.apply(.fields(.nodes,1,["name":"New"]),to:local.merge(raw))
    #expect(try local.merge(raw)[.groups][1].values["default-selected"] == "New")
}
