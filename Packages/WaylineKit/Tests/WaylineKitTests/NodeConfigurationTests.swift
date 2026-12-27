import Foundation
import Testing
import WaylineDomain
import Yams
@testable import WaylinePersistence

private let userID = "00000000-0000-4000-8000-000000000001"
private let headers = NodeHeader.field([NodeHeader(name: "Host", value: "cdn.example.org"),
                                        NodeHeader(name: "X-Test", value: "a: b")])

private func draft(_ type: String, _ fields: [String: String]) throws -> SourceRow {
    var values = NodeSettings(type).defaults
    values["name"] = "Local"
    values["server"] = "example.org"
    values.merge(fields) { _, new in new }
    return try SourceYAML.draft(.nodes, yaml: "", fields: values)
}

private func testSource() throws -> SourceDocument {
    try SourceYAML.document("""
    proxies: [{name: A, type: http, server: example.org, port: 8080}]
    proxy-groups: [{name: Group, type: select, proxies: [A, DIRECT]}]
    rules: ['MATCH,Group']
    """, id: UUID(), version: UUID())
}

let sshHost = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"

@Test func nodeFormsRoundTrip() throws {
    let fields: [String: [String: String]] = [
        "ssh": ["username":"example", "password":"false", "host-key":sshHost],
        "socks5": ["tls":"true", "udp":"true", "skip-cert-verify":"false", "username":"007", "password":"false"],
        "http": ["tls":"true", "sni":"example.org", "headers":headers, "fingerprint":String(repeating: "aa", count: 32)],
        "ss": ["cipher":"aes-256-gcm", "password":"secret", "plugin":"obfs", "plugin-opts.mode":"tls",
               "plugin-opts.host":"example.org", "udp-over-tcp":"true", "udp-over-tcp-version":"2"],
        "trojan": ["password":"secret", "sni":"example.org", "alpn":"h2\nhttp/1.1", "network":"grpc",
                   "grpc-opts.grpc-service-name":"test", "client-fingerprint":"chrome"],
        "vmess": ["uuid":userID, "tls":"true", "servername":"example.org", "network":"ws",
                  "ws-opts.path":"/test", "ws-opts.headers":headers, "udp":"false"],
        "vless": ["uuid":userID, "tls":"true", "servername":"example.org", "flow":"xtls-rprx-vision",
                  "reality-opts.public-key":String(repeating: "A", count: 43), "reality-opts.short-id":"0011", "packet-encoding":"xudp"],
        "hysteria2": ["password":"test", "ports":"443,5000-6000", "hop-interval":"30", "up":"20 Mbps",
                      "obfs":"salamander", "obfs-password":"test"],
        "tuic": ["uuid":userID, "password":"test", "congestion-controller":"bbr", "udp-relay-mode":"native",
                 "disable-sni":"false", "reduce-rtt":"true"],
        "anytls": ["password":"test", "udp":"true", "idle-session-check-interval":"30",
                   "idle-session-timeout":"60", "min-idle-session":"2"]
    ]
    #expect(Set(fields.keys) == Set(NodeSettings.protocols))
    let doc = try testSource()
    for (type, values) in fields {
        var overrides = SourceOverrides()
        let node = try draft(type, values)
        let batch = ProxyProviderDraft.sequence([node.yaml])
        let embedded = try SourceYAML.draft(.proxyProviders, yaml: "", fields: ["provider":"Examples", "type":"inline", "payload":batch])
        #expect(embedded.providerIssue == nil)
        let payload = try ProxyProviderYAML.nodes(embedded.values["payload"] ?? "")
        #expect(payload.first?.values == node.values)
        try overrides.apply(.fragment(.nodes, nil, node.yaml), to: doc)
        let merged = try overrides.merge(doc)
        let added = try #require(merged[.nodes].last)
        #expect(added.origin == .added)
        let restored = try SourceYAML.draft(.nodes, yaml: added.yaml, fields: [:])
        #expect(restored.values == node.values)
        #expect(restored.values["type"] == type)
        let root = try SourceYAML.parse(restored.yaml)
        #expect(root["port"]?.tag == Tag(.int))
        for key in values.keys where NodeYAML.flags.contains(key) {
            #expect(root[key]?.tag == Tag(.bool))
        }
        for key in values.keys where NodeYAML.numbers.contains(key) {
            #expect(root[key]?.tag == Tag(.int))
        }
        for (key, value) in values {
            if NodeYAML.headers.contains(key) {
                #expect(NodeHeader.rows(restored.values[key] ?? "").map(\.value) == ["cdn.example.org","a: b"])
            } else { #expect(restored.values[key] == value) }
        }
        #expect(merged.text == doc.text)
    }
}

@Test func patchNestedNodeWithoutLosingUnknownValues() throws {
    let input = """
    name: Original
    type: vmess
    server: example.org
    uuid: \(userID)
    port: 443
    tls: true
    network: ws
    ws-opts:
      path: /before
      headers: {Host: example.org}
      max-early-data: 2048
    future: {enabled: false, nested: [1, 2]}
    """
    let edited = try SourceYAML.draft(.nodes, yaml: input, fields: ["name":"Copy", "port":"8443", "ws-opts.path":"/after", "ws-opts.headers":headers])
    let parsed = try SourceYAML.parse(edited.yaml)
    #expect(parsed["future"] == (try SourceYAML.parse(input))["future"])
    #expect(parsed["ws-opts"]?["max-early-data"]?.int == 2048)
    #expect(parsed["ws-opts"]?["headers"]?["X-Test"]?.string == "a: b")
    #expect(parsed["ws-opts"]?["path"]?.string == "/after")
    #expect(parsed["ws-opts.path"] == nil)
    let cleared = try SourceYAML.draft(.nodes, yaml: edited.yaml, fields: ["ws-opts.headers":"", "tls":"false"])
    #expect(try SourceYAML.parse(cleared.yaml)["ws-opts"]?["headers"] == nil)
    #expect(cleared.values["tls"] == "false")
    let switched = try SourceYAML.draft(.nodes, yaml: edited.yaml, fields: ["type":"socks5","udp":"true"])
    #expect(switched.values["uuid"] == nil && switched.values["port"] == "8443")
    #expect(try SourceYAML.parse(switched.yaml)["ws-opts"] == nil)
}

@Test func transportCollectionsAndDefaults() throws {
    let repeated = NodeHeader.field([NodeHeader(name: "X-Name", value: "one"), NodeHeader(name: "X-Name", value: "two")])
    let http = try draft("vmess", ["network":"http", "http-opts.path":"/a\n/b", "http-opts.headers":repeated])
    let root = try SourceYAML.parse(http.yaml)
    #expect(root["http-opts"]?["path"]?.sequence?.count == 2)
    #expect(root["http-opts"]?["headers"]?["X-Name"]?.sequence?.count == 2)
    #expect(root["alterId"]?.tag == Tag(.int))
    #expect(throws: SourceIssue.self) { try draft("http", ["headers":repeated]) }
    let h2 = try draft("vless", ["h2-opts.host":"a.example, b.example", "alpn":"h2,http/1.1"])
    #expect(h2.values["h2-opts.host"] == "a.example\nb.example")
    #expect(h2.values["alpn"] == "h2\nhttp/1.1")
    #expect(NodeSettings("http").defaultPort(tls: true) == "443")
    #expect(NodeSettings("http").defaultPort(tls: false) == "8080")
    #expect(NodeSettings("socks5").defaults["port"] == "1080")
    #expect(!NodeSettings("http").hasUDPOption && NodeSettings("socks5").hasUDPOption)
}

@Test func validateNodeOnSaveOnly() throws {
    let doc = try testSource()
    var overrides = SourceOverrides()
    let base = "{name: Local, type: socks5, server: example.org, port: 1080"
    for yaml in ["{name: N, type: http}", base + ", tls: 'true'}", base + ", tls: true, fingerprint: bad}",
                 base + ", dialer-proxy: Missing}", base + ", dialer-proxy: Local}",
                 "{name: N, type: http, port: 65536, server: example.org}"] {
        #expect(throws: SourceIssue.self) { try overrides.apply(.fragment(.nodes, nil, yaml), to: doc) }
    }
    for type in ["trojan", "vmess", "ss", "tuic", "vless", "anytls", "hysteria2"] {
        let node = try draft(type, [:])
        #expect(throws: SourceIssue.self) { try overrides.apply(.fragment(.nodes, nil, node.yaml), to: doc) }
    }
    let node = try draft("tuic", ["token":"test", "server":"2001:db8::1", "dialer-proxy":"Group"])
    try overrides.apply(.fragment(.nodes, nil, node.yaml), to: doc)
    let merged = try overrides.merge(doc)
    #expect(throws: SourceIssue.self) { try overrides.apply(.fields(.nodes, 1, ["uuid":userID]), to: merged) }
    try overrides.apply(.fields(.nodes, 1, ["token":"", "uuid":userID, "password":"test"]), to: merged)
    #expect(try overrides.merge(doc)[.nodes].last?.values["token"] == nil)
}


@Test func validateDialerCyclesAndHoppingPorts() throws {
    let doc = try testSource()
    var overrides = SourceOverrides()
    let node = try draft("http", ["dialer-proxy":"Group"])
    try overrides.apply(.fragment(.nodes, nil, node.yaml), to: doc)
    let added = try overrides.merge(doc)
    try overrides.apply(.fields(.groups, nil, ["name":"Next", "type":"select", "proxies":"Local"]), to: added)
    let grouped = try overrides.merge(doc)
    #expect(throws: SourceIssue.self) {
        try overrides.apply(.fields(.nodes, 1, ["dialer-proxy":"Next"]), to: grouped)
    }
    try overrides.apply(.fields(.nodes, 1, ["dialer-proxy":""]), to: grouped)
    #expect(try overrides.merge(doc)[.nodes][1].values["dialer-proxy"] == nil)
    let hy = try draft("hysteria2", ["password":"test", "port":"", "ports":"443,8800-8899", "hop-interval":"30"])
    try NodeSettings("hysteria2").validate(hy.values)
    #expect(try SourceYAML.parse(hy.yaml)["hop-interval"]?.tag == Tag(.int))
    let invalid = try draft("hysteria2", ["password":"test", "ports":"2000-1000"])
    #expect(throws: SourceIssue.self) { try NodeSettings("hysteria2").validate(invalid.values) }
}

@Test func sshCredentialsRoundTripAndSwitchWithoutPersistingInactiveSecrets() throws {
    #expect(SSHKey.fingerprint(sshHost + " sample") == "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA")
    #expect(SSHKey.fingerprint("SHA256:unknown") == nil)
    #expect(SSHKey.fingerprint(sshHost.replacingOccurrences(of: "ssh-ed25519", with: "ssh-rsa")) == nil)
    let row = try draft("ssh", ["username":"example", "host-key":sshHost, "password":"initial"])
    #expect(row.values["port"] == "22")
    #expect(ServerEndpoint(row.values)?.tcp == true)
    var options = NodeOptionDraft()
    var fields = row.values
    options.change("ssh-auth", to: "key", fields: &fields)
    let inline = "-----BEGIN OPENSSH PRIVATE KEY-----\nsynthetic\n-----END OPENSSH PRIVATE KEY-----\n"
    fields["private-key"] = inline
    fields["private-key-passphrase"] = "0123"
    let updated = try PersonalEditor.draft(.nodes, yaml: row.yaml, fields: fields)
    let library = try PersonalEditor.applying(.resource(.fragment(.nodes, nil, updated.yaml)), to: .init())
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PersonalFiles(directory: root)
    _ = try store.save(library, expected: nil)
    let attributes = try FileManager.default.attributesOfItem(atPath: root.appending(path: "personal.json").path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    let saved = try PersonalEditor.document(store.load().0)[.nodes][0]
    #expect(saved.values["password"] == nil)
    #expect(saved.values["private-key"] == inline)
    #expect(saved.values["private-key-passphrase"] == "0123")
    let yaml = try SourceYAML.parse(saved.yaml)
    #expect(yaml["host-key"]?.sequence?.first?.string == sshHost)
    options.change("ssh-auth", to: "password", fields: &fields)
    let restored = try PersonalEditor.draft(.nodes, yaml: saved.yaml, fields: fields)
    #expect(restored.values == row.values)
    options.change("ssh-auth", to: "key", fields: &fields)
    #expect(fields["private-key"] == inline)
    for invalid in [["private-key":"example.pem"], ["password":"other"], ["host-key":""], ["username":""]] {
        let bad = try PersonalEditor.draft(.nodes, yaml: saved.yaml, fields: invalid)
        #expect(throws: SourceIssue.self) {
            try PersonalEditor.applying(.resource(.fragment(.nodes, 0, bad.yaml)), to: library)
        }
    }
}

@Test func nodePortFeedbackMatchesSaveValidation() throws {
    for protocolName in NodeSettings.protocols {
        let settings = NodeSettings(protocolName)
        for (text, valid) in [("", false), ("0", false), ("1", true), ("65535", true),
                              (" 22 ", true), ("70000", false), ("22.5", false)] {
            #expect(settings.validPort(["port": text]) == valid)
        }
        #expect(settings.validPort(["ports": "1000-2000"]) == (protocolName == "hysteria2"))
        #expect(!settings.validPort(["port": "70000", "ports": "1000-2000"]))
    }
    let settings = NodeSettings("socks5")
    var fields = settings.defaults
    fields["server"] = "login.example.org"
    fields["port"] = "70000"
    #expect(throws: SourceIssue.self) { try settings.validate(fields) }
    fields["port"] = "65535"
    try settings.validate(fields)
}
