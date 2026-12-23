import Foundation
import Testing
import WaylineDomain
import WaylinePersistence
@testable import WaylineSystemProxy

struct DNSTests {
    @Test func proxyTransitionDoesNotInterruptDNSLease() {
        for state in [HelperClient.Transition.idle, .proxy, .maintenance] {
            #expect(state.allowsDNS(port: 0))
            #expect(state.allowsDNS(port: 5354) == (state != .maintenance))
        }
    }

    @Test func settingsRoundTripAndPermissions() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DNSFiles(root: dir)
        var settings = try store.read()
        #expect(!settings.record && !settings.plaintext)
        settings.protected = "corp.example"
        settings.vpnDNS = "10.8.0.1"
        try store.save(settings)
        #expect(try store.read() == settings)
        let path = dir.appending(path: "DNS/settings.json")
        let attrs = try FileManager.default.attributesOfItem(atPath:path.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
        settings.servers.removeFirst()
        #expect(throws: DNSIssue.self) { try store.save(settings) }
        #expect(try store.read().servers.count == 4)
    }

    @Test func resolverScopes() {
        let prefix = "State:/Network/Service/"
        var values: [String:[String:Any]] = [
            "State:/Network/Global/IPv4":["PrimaryService":"lan","PrimaryInterface":"en0"],
            prefix+"lan/IPv4":["InterfaceName":"en0"],
            prefix+"lan/DNS":["ServerAddresses":["192.168.1.1"]],
            prefix+"vpn/IPv4":["InterfaceName":"utun5"],
            prefix+"vpn/DNS":["ServerAddresses":["10.8.0.1"],"SupplementalMatchDomains":["Corp.Example."],"SearchDomains":["dev.example"]],
            MacDNS.key:["SupplementalMatchDomains":[""],"ServerAddresses":["127.0.0.1"]]
        ]
        let state = MacDNS.snapshot(values)
        #expect(!state.conflict)
        #expect(state.lan == ["192.168.1.1"])
        #expect(state.protected == ["corp.example","dev.example"])
        #expect(state.zones["corp.example"] == ["10.8.0.1"])
        var cfg = DNSSettings()
        cfg.learned = state.protected
        #expect(cfg.isProtected("node.CORP.example.", network: DNSNetwork()))
        #expect(!cfg.isProtected("fakecorp.example", network: DNSNetwork()))
        values[prefix+"vpn/DNS"] = ["ServerAddresses":["10.8.0.1"],"SupplementalMatchDomains":[""]]
        #expect(MacDNS.snapshot(values).conflict)
    }

    @Test func validationAndMatching() throws {
        var s = DNSSettings()
        var rule = DNSRule()
        rule.name = "Example"
        rule.domains = "example.org\nexample.net"
        #expect(rule.matches("www.example.net."))
        #expect(!rule.matches("badexample.org"))
        rule.kind = "glob"; rule.domains = "*.example.org"
        #expect(rule.matches("a.b.example.org"))
        #expect(!rule.matches("example.org"))
        s.rules.append(rule)
        try s.validate()
        s.servers[0].address = "http://dns.example"
        #expect(throws: DNSIssue.self) { try s.validate() }
        s.servers = DNSServer.presets
        s.servers[2].route = "main"
        #expect(throws: DNSIssue.self) { try s.validate() }
        var h = DNSHost()
        h.name = "www.example.org"; h.addresses = "192.0.2.8 2001:db8::8"; h.expiry = 1
        #expect(!h.active)
    }
}
