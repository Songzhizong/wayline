import Foundation
import Testing
import WaylineApplication
import WaylineDomain
import WaylinePersistence

@Test func serverRegionsRespectSourceAndOverrides() {
    for local in ["127.0.0.1", "10.3.4.5", "192.168.0.3", "172.16.0.1", "172.31.1.1",
                  "169.254.1.1", "100.64.1.1", "localhost", "::1", "fe80::1", "fdde::1", "::ffff:192.168.0.1"] {
        #expect(ServerRegion.identify(host: local, name: "东京") == .local)
    }
    #expect(ServerRegion.identify(manual: "GB", host: "10.0.1.2", name: "东京") == .country("GB"))
    #expect(ServerRegion.identify(host: "172.32.0.1", countries: ["172.32.0.1":"US"], name: "日本") == .country("US"))
    #expect(ServerRegion.identify(host: "edge.example", resolved: "fd00::1", name: "美国") == .local)
    #expect(ServerRegion.identify(host: "edge.example", resolved: "2001:db8::1",
                                  countries: ["2001:db8::1":"SG"], name: "🇯🇵") == .country("SG"))
    #expect(ServerRegion.identify(name: "🇯🇵 备用") == .country("JP"))
    #expect(ServerRegion.identify(name: "东京示例节点") == .country("JP"))
    #expect(ServerRegion.identify(name: "香港转美国") == .unknown)
    #expect(ServerRegion.identify(name: "备用代理") == .unknown)
}

@Test func serverPreferencesStayOutsideYAML() throws {
    let yaml = "{name: Test, type: socks5, server: edge.example, port: 1080}"
    var library = try PersonalEditor.applying(.resource(.fragment(.nodes, nil, yaml)), to: .init())
    let old = try JSONEncoder().encode(library)
    #expect(try JSONDecoder().decode(PersonalLibrary.self, from: old).servers.first?.preferences == nil)
    let id = library.servers[0].id
    let preferences = ServerPreferences(country: "JP", mode: .custom, address: "https://internal.example/ping")
    library = try PersonalEditor.applying(.resource(.fragment(.nodes, 0, yaml), preferences: preferences), to: library)
    var link = PersonalLibrary.Link(source: UUID(), original: "Example", name: "Link")
    link.preferences = .init(mode: .connection)
    library = try PersonalEditor.applying(.link(link), to: library)
    let copy = try JSONDecoder().decode(PersonalLibrary.self, from: JSONEncoder().encode(library))
    #expect(copy.servers.first?.preferences == preferences)
    #expect(copy.servers.first?.id == id)
    #expect(!copy.servers[0].yaml.contains("internal.example"))
    #expect(copy.links.first?.preferences?.mode == .connection)
    for value in ["", "file:///example", "https://user@example.org", "http://host/#fragment", "http://[::1]:65536"] {
        let invalid = ServerPreferences(mode: .custom, address: value)
        #expect(throws: SourceIssue.self) {
            try PersonalEditor.applying(.resource(.fragment(.nodes, 0, yaml), preferences: invalid), to: copy)
        }
    }
}

@Test func serverEndpointFiltersCredentialsAndTransport() throws {
    let v6 = try #require(ServerEndpoint(["type":"socks5", "server":"::1", "port":"1080"]))
    #expect(v6.display == "[::1]:1080" && v6.socksGreeting)
    #expect(ServerEndpoint(["server":"socks5://user@host"]) == nil)
    let udp = try #require(ServerEndpoint(["type":"hysteria2", "server":"localhost", "ports":"1100-1200"]))
    #expect(udp.display == "localhost:1100-1200")
    #expect(!udp.canProbe && v6.canProbe)
    let quic = ["type": "tuic", "server": "localhost", "port": "443"]
    #expect(ServerEndpoint(quic)?.canProbe == true)
    for key in ["skip-cert-verify", "disable-sni"] {
        #expect(ServerEndpoint(quic.merging([key: "true"]) { _, value in value })?.canProbe == false)
    }
}

@Test func chainTargetsAreOptionalValidatedAndIndependent() throws {
    var library = PersonalLibrary()
    for name in ["Relay", "Exit"] {
        library = try PersonalEditor.applying(.resource(.fragment(.nodes, nil,
            "{name: \(name), type: socks5, server: edge.example, port: 1080}")), to: library)
    }
    var chain = PersonalLibrary.Chain(name: "Work", relay: library.endpoints[0], exit: library.endpoints[1])
    library = try PersonalEditor.applying(.chain(chain), to: library)
    let old = try JSONEncoder().encode(library)
    #expect(!String(decoding: old, as: UTF8.self).contains("testAddress"))
    library = try JSONDecoder().decode(PersonalLibrary.self, from: old)
    #expect(library.chains[0].testAddress == nil)
    chain.testAddress = "https://check.example/health"
    library = try PersonalEditor.applying(.chain(chain), to: library)
    let second = PersonalLibrary.Chain(name: "Other", relay: chain.relay, exit: chain.exit)
    library = try PersonalEditor.applying(.chain(second), to: library)
    let copy = try JSONDecoder().decode(PersonalLibrary.self, from: JSONEncoder().encode(library))
    #expect(copy.chains.map(\.testAddress) == [chain.testAddress, nil])
    #expect(try PersonalEditor.document(copy)[.nodes].allSatisfy { !$0.yaml.contains("check.example") })
    for address in ["", "file:///example", "http://user@host", "https://example.org/#fragment"] {
        chain.testAddress = address
        #expect(throws: SourceIssue.self) { try PersonalEditor.applying(.chain(chain), to: copy) }
    }
}
