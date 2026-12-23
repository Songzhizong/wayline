import Foundation
import Testing
import WaylineDomain
@testable import WaylinePersistence

private func source(_ yaml: String = "rules: ['MATCH,DIRECT']") throws -> SourceDocument {
    try SourceYAML.document(yaml, id: UUID(), version: UUID())
}

private let local = "{name: Local, type: socks5, server: local.example, port: 1080}"

@Test func collisionSuspendsOutputAndRebindsOnlyCustomReferences() throws {
    let empty = try source()
    var overrides = SourceOverrides()
    func add(_ edit: SourceChange) throws {
        let view = try overrides.merge(empty)
        try overrides.apply(edit, to: view)
    }
    try add(.fragment(.nodes, nil, local))
    try add(.fragment(.nodes, nil, "{name: Child, type: http, server: child.example, port: 80, dialer-proxy: Local}"))
    try add(.fragment(.groups, nil, "{name: Team, type: select, proxies: [Local]}"))
    try add(.rule(nil, "DOMAIN,Local,Local", append: false))
    try add(.rule(nil, "DOMAIN,other.example,Local", append: true))
    let upstream = try source("""
    proxies: [{name: Local, type: http, server: upstream.example, port: 80}]
    rules: ['MATCH,Local']
    """)
    let conflict = try overrides.merge(upstream)
    #expect(conflict.mergeBlocked && conflict.mergedText.isEmpty)
    let suspended = try #require(conflict.conflicts[.nodes]?.first)
    #expect(conflict.usages(of: .nodes, indices: [0]).count == 1)
    #expect(conflict.usages(of: .nodes, indices: [suspended.id]).count == 4)
    #expect(throws: SourceIssue.self) { try overrides.apply(.delete(.nodes, [suspended.id]), to: conflict) }
    try overrides.apply(.fields(.nodes, suspended.id, ["name":"MyLocal"]), to: conflict)
    let resolved = try overrides.merge(upstream)
    #expect(!resolved.mergeBlocked && !resolved.mergedText.isEmpty && resolved.text == upstream.text)
    #expect(resolved[.groups][0].values["proxies"] == "MyLocal")
    #expect(resolved[.nodes].last?.values["dialer-proxy"] == "MyLocal")
    #expect(resolved[.rules].map(\.yaml) == ["DOMAIN,Local,MyLocal", "DOMAIN,other.example,MyLocal", "MATCH,Local"])
    #expect(resolved.usages(of: .nodes, indices: [1]).count == 4)
    #expect(resolved.usages(of: .nodes, indices: [0]).count == 1)
}

@Test func cyclesFromGroupEditsAndRefresh() throws {
    var overrides = SourceOverrides()
    let raw = try source()
    func apply(_ change: SourceChange) throws {
        let current = try overrides.merge(raw)
        try overrides.apply(change, to: current)
    }
    try apply(.fragment(.groups, nil, "{name: G, type: select, proxies: [DIRECT]}"))
    try apply(.fragment(.groups, nil, "{name: Next, type: select, proxies: [G]}"))
    try apply(.fragment(.nodes, nil, "{name: Local, type: http, server: local.example, port: 8080, dialer-proxy: Next}"))
    for target in ["G", "Next", "Local"] {
        #expect(throws: SourceIssue.self) { try apply(.fields(.groups, 0, ["proxies":target])) }
    }
    let upstream = try source("proxy-groups: [{name: A, type: select, proxies: [B]}, {name: B, type: select, proxies: [A]}]")
    let blocked = try SourceOverrides().merge(upstream)
    #expect(blocked.mergeBlocked && blocked.notices.contains { $0.contains("循环") })
    #expect(blocked.mergedText.isEmpty && blocked.text == upstream.text)
    let original = try source("proxy-groups: [{name: Exit, type: select, proxies: [DIRECT]}]")
    var mixed = SourceOverrides()
    try mixed.apply(.fragment(.nodes, nil, "{name: Local, type: http, server: local.example, port: 80, dialer-proxy: Exit}"), to: original)
    let refresh = try source("proxy-groups: [{name: Exit, type: select, proxies: [Local]}]")
    #expect(try mixed.merge(refresh).mergeBlocked)
}

@Test func editorSwitchesRestoreValuesAndOmitInactiveKeys() throws {
    let header = NodeHeader.field([NodeHeader(name: "Host", value: "example.org")])
    for (key, from, to, active) in [
        ("tls", "true", "false", ["servername":"server.example", "alpn":"h2", "fingerprint":"sample", "reality-opts.short-id":"00"]),
        ("network", "ws", "grpc", ["ws-opts.path":"/test", "ws-opts.headers":header]),
        ("plugin", "obfs", "v2ray-plugin", ["plugin-opts.host":"host.example", "plugin-opts.mode":"tls"]),
        ("obfs", "salamander", "", ["obfs-password":"test"]),
        ("udp-over-tcp", "true", "false", ["udp-over-tcp-version":"2"]),
        ("tuic-auth", "uuid", "token", ["uuid":"test-id", "password":"sample"]),
        ("tuic-auth", "token", "uuid", ["token":"sample"])
    ] {
        var draft = NodeOptionDraft()
        var fields = active
        fields["type"] = key == "tuic-auth" ? "tuic" : "vless"
        if key != "tuic-auth" { fields[key] = from }
        draft.change(key, to: to, fields: &fields)
        let inactive = try SourceYAML.draft(.nodes, yaml: "", fields: fields)
        for field in active.keys where field != "plugin-opts.mode" { #expect(inactive.values[field] == nil) }
        if key == "network" { fields["grpc-opts.grpc-service-name"] = "service" }
        draft.change(key, to: from, fields: &fields)
        let restored = try SourceYAML.draft(.nodes, yaml: inactive.yaml, fields: fields)
        for (name, value) in active { #expect(restored.values[name] == value) }
        if key == "network" {
            #expect(restored.values["grpc-opts.grpc-service-name"] == nil)
            draft.change(key, to: to, fields: &fields)
            #expect(fields["grpc-opts.grpc-service-name"] == "service")
        }
    }
}

@Test func distinctHeaderIdentityAndFlagStates() throws {
    var fields = NodeHeader.rows(NodeHeader.field([NodeHeader(name: "First"), NodeHeader(name: "Second")]))
    let revealed = fields[0].id
    let hidden = fields[1].id
    fields.removeFirst()
    #expect(fields.first?.id == hidden && hidden != revealed)
    #expect(!NodeHeader.field(fields).contains(hidden.uuidString))
    #expect(NodeFlag(nil) == .missing && NodeFlag("false") == .disabled && NodeFlag("true") == .enabled)
    let malformed = try SourceYAML.draft(.nodes, yaml:"{type: http, tls: 'false', udp: unknown}", fields: [:])
    #expect(NodeFlag(malformed.values["tls"]) == .invalid && NodeFlag(malformed.values["udp"]) == .invalid)
}

@Test func dialerResultsIncludeLaterMatchesAndExcludeSelf() throws {
    let nodes = (0..<40).map { "  - {name: Proxy\($0), type: http}" }.joined(separator: "\n")
    let doc = try source("proxies:\n" + nodes + "\nproxy-groups: [{name: ProxyGroup, type: select}]")
    let choices = doc.dialerChoices(excluding: 0, name: "Proxy1", query: "proxy")
    #expect(choices[.groups]?.count == 1)
    #expect(choices[.nodes]?.count == 38 && choices[.nodes]?.last?.title == "Proxy39")
}

@Test func validateUserInputWithoutRejectingUnknownSources() throws {
    let raw = try source("proxies: [{name: Existing, type: future, custom: [1, 2]}]")
    var overrides = SourceOverrides()
    let base = "name: Local, server: example.org, port: 443, "
    let uuid = "00000000-0000-4000-8000-000000000001"
    for invalid in [
        "type: sock5", "type: http, username: [x]", "type: http, headers: {'bad name': 'x'}",
        "type: http, headers: {Foo: 'a', foo: 'b'}", "type: http, headers: {Foo: \"a\\nb\"}",
        "type: trojan, password: null", "type: ss, password: test, cipher: invalid",
        "type: ss, password: test, cipher: aes-128-gcm, udp-over-tcp-version: 3",
        "type: hysteria2, password: test, hop-interval: -5", "type: hysteria2, password: test, up: nonsense",
        "type: tuic, token: test, congestion-controller: bad", "type: tuic, token: test, udp-relay-mode: bad",
        "type: anytls, password: test, min-idle-session: -1",
        "type: vmess, uuid: \(uuid), cipher: auto, network: typo",
        "type: vless, uuid: \(uuid), tls: true, reality-opts: {public-key: x}",
        "type: vless, uuid: \(uuid), flow: unknown"
    ] {
        #expect(throws: SourceIssue.self) { try overrides.apply(.fragment(.nodes, nil, "{" + base + invalid + "}"), to: raw) }
    }
    try overrides.apply(.fragment(.nodes, nil, "{name: Copy, type: future, custom: [1, 2]}"), to: raw)
    #expect(try overrides.merge(raw)[.nodes].count == 2)
    #expect(throws: SourceIssue.self) {
        try overrides.apply(.fragment(.nodes, nil, "{name: Altered, type: future, custom: [9]}"), to: raw)
    }
}
