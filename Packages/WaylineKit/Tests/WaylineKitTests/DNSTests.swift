import Foundation
import Testing
@testable import WaylineBridgeMihomo
import WaylineDomain
import WaylineApplication
import WaylinePersistence
@testable import WaylineProxyService
@testable import WaylineSystemProxy

struct DNSTests {
    private static func records(_ batch: [DNSServer]) -> [DNSRecord] {
        batch.map {
            DNSRecord(name: "example.com", kind: "A", rule: "", source: $0.id, route: "direct",
                      transport: "DoH", status: "NOERROR", address: "192.0.2.12", ms: 10, time: 0,
                      ttl: 60, hit: false, builtinRule: nil, failure: nil, failureCode: nil, probe: nil)
        }
    }

    @MainActor @Test(arguments: [1, 5, 32, 33, 48, 64])
    func serverMeasurementBatches(limit: Int) async throws {
        let servers = (0..<100).map { DNSServer(String($0)) }
        var requests = [Int]()
        var completed = [String]()
        var active = 0
        var peak = 0
        try await DNSMeasurement.runServers(servers, concurrency: limit) { batch in
            requests.append(batch.count)
            active += batch.count
            defer { active -= batch.count }
            peak = max(peak, active)
            if limit > 32 && requests.count <= 2 {
                // Let both requests start, then finish the second half first.
                for _ in 0..<100 where requests.count < 2 { await Task.yield() }
                if batch.first?.id == "0" {
                    for _ in 0..<100 where active > 32 { await Task.yield() }
                    #expect(active == 32)
                }
            }
            return Self.records(batch)
        } receive: { server, row in
            #expect(server.id == row.source)
            completed.append(server.id)
        }
        #expect(peak == limit)
        #expect(requests.allSatisfy { (1...32).contains($0) })
        #expect(completed == servers.map(\.id))
        if limit == 48 { #expect(requests.sorted() == [4, 16, 16, 32, 32]) }
        if limit == 64 { #expect(requests.sorted() == [4, 32, 32, 32]) }
    }

    @MainActor @Test func serverMeasurementStopsOnCancellation() async {
        var requests = 0
        let task = Task {
            try await DNSMeasurement.runServers([DNSServer(), DNSServer()], concurrency: 1) { batch in
                requests += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return Self.records(batch)
            } receive: { _, _ in Issue.record("Cancelled measurement published a result") }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(requests == 1)
    }

    @Test func independentProtectionIsLocalToThisInstallation() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = SettingsFiles(directory: dir)
        var state = try files.loadState()
        #expect(state.dnsProtectionScope == nil)
        state.dnsProtectionScope = "core"
        try files.saveState(state)
        #expect(try files.loadState().dnsProtectionScope == "core")
        let archive = SettingsArchive(settings: AppSettings(), state: state)
        #expect(archive.state?.dnsProtectionScope == nil)
        let old = try JSONEncoder().encode(SessionState())
        #expect(try JSONDecoder().decode(SessionState.self, from: old).dnsProtectionScope == nil)
    }

    @Test(arguments: ["custom", "secure"])
    func domesticServersAreRequiredOnlyForSmartDNS(strategy: String) throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DNSFiles(root: dir)
        var settings = DNSSettings()
        settings.domestic = []
        settings.strategy = strategy
        try store.save(settings)
        #expect(try store.read() == settings)
        var invalid = settings
        invalid.primary = []
        #expect(throws: DNSIssue.self) { try invalid.validate() }
        invalid = settings
        invalid.node = ""
        #expect(throws: DNSIssue.self) { try invalid.validate() }

        settings.strategy = "smart"
        #expect(throws: DNSIssue.self) { try store.save(settings) }
        settings.domestic = settings.primary
        try store.save(settings)
        #expect(try store.read() == settings)
    }

    @Test func dnsBootstrapIsOptionalForFixedUpstreamAddresses() throws {
        var settings = DNSSettings()
        settings.bootstrap = ""
        settings.servers[0].address = "https://127.0.0.1/dns-query"
        settings.servers[0].bootstrap = ""
        try settings.validate()
        settings.servers[0].address = "https://dns.example.org/dns-query"
        #expect(throws: DNSIssue.self) { try settings.validate() }
        settings.servers[0].enabled = false
        try settings.validate()
        settings.bootstrap = "invalid"
        #expect(throws: DNSIssue.self) { try settings.validate() }
        settings.servers[0].enabled = true
        settings.bootstrap = "127.0.0.1"
        try settings.validate()
    }

    @Test func dnsUpstreamLiteralsMatchCoreAddressSyntax() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DNSFiles(root: dir)
        var s = DNSSettings()
        s.strategy = "custom"
        s.domestic = []
        s.bootstrap = ""
        s.servers[0].transport = "TCP"
        s.servers[0].bootstrap = ""
        for address in ["127.0.0.1:5353", "::1", "[2001:0db8::A]:5353", "::ffff:127.0.0.1"] {
            s.servers[0].address = address
            try store.save(s)
            #expect(try store.read() == s)
        }
        let previous = s
        for address in ["127.000.0.1:5353", "%31%32%37.0.0.1:5353", "[::ffff:127.000.0.1]:5353", "::00001"] {
            s.servers[0].address = address
            #expect(throws: DNSIssue.self) { try store.save(s) }
        }
        s.servers[0].transport = "DoH"
        s.servers[0].address = "https://%31%32%37.0.0.1/dns-query"
        s.servers[0].bootstrap = "127.0.0.1"
        #expect(throws: DNSIssue.self) { try store.save(s) }
        s.servers[0].address = "https://dns.example.org/dns%2Dquery"
        s.servers[0].bootstrap = "127.000.0.1"
        #expect(throws: DNSIssue.self) { try store.save(s) }
        s.servers[0].bootstrap = ""
        s.bootstrap = "127.000.0.1"
        #expect(throws: DNSIssue.self) { try store.save(s) }
        #expect(try store.read() == previous)
        s.bootstrap = "127.0.0.1 2001:db8::1"
        try store.save(s)
        #expect(try store.read() == s)
    }

    private func legacyDNS(in dir: URL) throws -> DNSSettings {
        var s = DNSSettings()
        s.bootstrap = "127.000.0.1"
        s.servers[0].address = "https://%31%32%37.0.0.1/dns-query"
        s.servers[0].bootstrap = "127.000.0.1"
        s.servers[1].bootstrap = "127.000.0.2"
        try FileManager.default.createDirectory(at: dir.appending(path: "DNS"), withIntermediateDirectories: true)
        try JSONEncoder().encode(s).write(to: dir.appending(path: "DNS/settings.json"))
        return s
    }

    @Test(arguments: [true, false])
    func legacyDNSAddressesStayEditable(globalFirst: Bool) throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DNSFiles(root: dir)
        var s = try legacyDNS(in: dir)
        #expect(try store.read() == s)
        #expect(throws: DNSIssue.self) { try store.save(s) }
        func edit(_ change: (inout DNSSettings) -> Void) throws {
            change(&s)
            try store.save(s)
            #expect(try store.read() == s)
        }
        if globalFirst { try edit { $0.bootstrap = "127.0.0.1" } }
        var bad = s
        bad.servers[0].address = "https://dns.example.org/dns-query"
        bad.servers[1].bootstrap = "127.000.0.3"
        #expect(throws: DNSIssue.self) { try store.save(bad) }
        bad = s
        bad.bootstrap = ""
        #expect(throws: DNSIssue.self) { try store.save(bad) }
        #expect(try store.read() == s)
        try edit { $0.servers[0].address = "https://dns.example.org/dns-query" }
        try edit { $0.servers[0].bootstrap = "127.0.0.1" }
        #expect(throws: DNSIssue.self) { try s.validate() }
        try edit { $0.servers[1].bootstrap = "127.0.0.2" }
        if !globalFirst { try edit { $0.bootstrap = "127.0.0.1" } }
        try s.validate()
        try edit { $0.bootstrap = "" }
    }

    @MainActor @Test(arguments: [MaintenanceFiles.RestoreMode.merge, .replace])
    func dnsRestoreValidatesBeforeReplacingSettings(mode: MaintenanceFiles.RestoreMode) throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appending(path: "source")
        let target = dir.appending(path: "target")
        let files = DNSFiles(root: target)
        let store = SettingsStore(repository: SettingsFiles(directory: target))
        let destination = MaintenanceFiles(root: target)
        try files.save(DNSSettings())
        let file = target.appending(path: "DNS/settings.json")
        let original = try Data(contentsOf: file)
        func backup() throws -> SettingsArchive {
            let archive = try MaintenanceFiles(root: source).dataBackup(settings: AppSettings(), state: nil, login: nil, includeSources: false)
            return try SettingsArchive.readBackup(archive.backup(password: nil))
        }
        var s = try legacyDNS(in: source)
        for strategy in ["smart", "custom"] {
            s.strategy = strategy
            if strategy == "custom" { s.domestic = [] }
            try JSONEncoder().encode(s).write(to: source.appending(path: "DNS/settings.json"))
            let archive = try backup()
            #expect(archive.dns == s)
            #expect(throws: DNSIssue.self) { try destination.restore(archive, store: store, mode: mode) }
            #expect(try Data(contentsOf: file) == original)
            #expect(try files.read() == DNSSettings())
        }
        var valid = DNSSettings()
        valid.bootstrap = "127.0.0.1"
        try DNSFiles(root: source).save(valid)
        _ = try destination.restore(backup(), store: store, mode: mode)
        #expect(try files.read() == valid)
    }

    @Test func presetRoutesRespectSavedChoices() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DNSFiles(root: dir)
        var settings = try store.read()
        #expect(settings.server("cloudflare")?.route == "main")
        #expect(settings.server("google")?.route == "main")
        #expect(settings.server("ali")?.route == "direct")
        #expect(settings.server("tencent")?.route == "direct")
        #expect(DNSServer().route == "direct")
        try settings.validate()

        let index = try #require(settings.servers.firstIndex { $0.id == "google" })
        settings.servers[index].route = "direct"
        try store.save(settings)
        #expect(try store.read().server("google")?.route == "direct")
    }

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

    @Test func scopedResolverIdentityChangesWithoutDefaultRouteChange() throws {
        func snapshot(_ service: String, _ device: String, _ address: String) -> DNSNetwork {
            MacDNS.snapshot([
                "State:/Network/Global/IPv4": ["PrimaryInterface": "en0", "PrimaryService": "lan"],
                "State:/Network/Service/\(service)/DNS": [
                    "InterfaceName": device, "ServerAddresses": [address],
                    "SupplementalMatchDomains": ["zone.example.org"]]
            ])
        }
        let original = snapshot("example-vpn", "utun1", "192.0.2.1")
        #expect(original == snapshot("example-vpn", "utun1", "192.0.2.1"))
        for other in [snapshot("example-vpn", "utun1", "192.0.2.2"),
                      snapshot("example-vpn", "utun2", "192.0.2.1"),
                      snapshot("example-other", "utun1", "192.0.2.1")] {
            #expect(original.service == other.service)
            #expect(original.protected == other.protected)
            #expect(original != other)
        }
        func sharedResolver(_ first: Bool) -> DNSNetwork {
            let prefix = "State:/Network/Service/"
            let zone = ["zone.example.org"]
            return MacDNS.snapshot([
                prefix + "a/DNS": ["InterfaceName": "utun1", "ServerAddresses": ["192.0.2.1"],
                                   "SupplementalMatchDomains": ["a.example.org"] + (first ? zone : [])],
                prefix + "b/DNS": ["InterfaceName": "utun2", "ServerAddresses": ["192.0.2.1"],
                                   "SupplementalMatchDomains": ["b.example.org"] + (first ? [] : zone)]
            ])
        }
        #expect(sharedResolver(true).zones == sharedResolver(false).zones)
        #expect(sharedResolver(true) != sharedResolver(false))
        let data = try JSONEncoder().encode(original)
        #expect(!String(decoding: data, as: UTF8.self).contains("example-vpn"))
    }

    @Test func nativeTUNRegistration() throws {
        let prefix = "State:/Network/Service/"
        let key = prefix + "sing-tun-" + String(repeating: "a", count: 32) + "/DNS"
        let other = prefix + "sing-tun-" + String(repeating: "b", count: 32) + "/DNS"
        let native: [String:Any] = ["ServerAddresses": ["198.18.0.2", "fdfe:dcba:9876::2"],
                                   "SupplementalMatchDomains": [""], "SupplementalMatchOrders": [1]]
        var data: [String:[String:Any]] = [
            "State:/Network/Global/IPv4": ["PrimaryService": "lan", "PrimaryInterface": "en0"],
            prefix+"lan/IPv4": ["InterfaceName": "en0"],
            prefix+"lan/DNS": ["ServerAddresses": ["192.0.2.12"]]
        ]
        for vpn in [false, true] {
            if vpn {
                data[prefix+"vpn/DNS"] = ["InterfaceName": "utun7", "ServerAddresses": ["203.0.113.10"],
                                          "SupplementalMatchDomains": ["zone.example.org"]]
            }
            let baseline = MacDNS.snapshot(data)
            var mounted = data
            mounted[prefix+"device/IPv4"] = ["InterfaceName": "utun8"]
            mounted[key] = native
            #expect(MacDNS.snapshot(mounted).conflict)
            let pinned = try #require(try MacDNS.tunRegistration(in: mounted, baseline: baseline, registration: nil, ipv6: true))
            #expect(pinned == key)
            func valid(_ records: [String:[String:Any]]) -> Bool {
                (try? MacDNS.tunRegistration(in: records, baseline: baseline, registration: pinned, ipv6: true)) != nil
            }
            #expect(valid(mounted))
            var ipv4 = mounted
            ipv4[key]?["ServerAddresses"] = ["198.18.0.2"]
            #expect(try MacDNS.tunRegistration(in: ipv4, baseline: baseline, registration: pinned, ipv6: false) == pinned)
            #expect(try MacDNS.tunRegistration(in: mounted, baseline: baseline, registration: pinned, ipv6: false) == nil)
            #expect(!valid(data))
            var added = mounted
            added[prefix+"new/DNS"] = ["InterfaceName": "utun9", "ServerAddresses": ["203.0.113.10"],
                                       "SupplementalMatchDomains": ["new.example.org"]]
            // The same change must fail before the first activation, even
            // when its notification arrived before we could pin the native key.
            #expect(throws: MacDNS.UpstreamChanged.self) {
                try MacDNS.tunRegistration(in: added, baseline: baseline, registration: nil, ipv6: true)
            }
            var offline = mounted
            offline["State:/Network/Global/IPv4"] = nil
            #expect(throws: MacDNS.UpstreamChanged.self) {
                try MacDNS.tunRegistration(in: offline, baseline: baseline, registration: pinned, ipv6: true)
            }
            #expect(!valid(added))
            for (field, value) in [("ServerAddresses", ["192.0.2.12"] as Any),
                                   ("ServerAddresses", ["198.18.0.2"]),
                                   ("ServerAddresses", ["198.18.0.2", "2001:db8::1"]),
                                   ("SupplementalMatchOrders", [100]), ("SupplementalMatchDomains", ["zone.example.org"]),
                                   ("ServerPort", 5353)] {
                var changed = mounted
                changed[key]?[field] = value
                #expect(try MacDNS.tunRegistration(in: changed, baseline: baseline, registration: pinned, ipv6: true) == nil)
            }
            var changed = mounted
            changed[prefix+(vpn ? "vpn" : "lan")+"/DNS"]?["ServerAddresses"] = ["192.0.2.99"]
            #expect(!valid(changed))
            changed = mounted
            changed[prefix+"other/DNS"] = native
            #expect(!valid(changed))
            mounted[other] = native
            #expect(!valid(mounted))
            mounted[key] = nil
            #expect(!valid(mounted))
        }
    }

    @Test func activeDNSAndPrimaryChildZone() throws {
        let prefix = "State:/Network/Service/"
        let active = prefix + "lan/DNS", saved = "Setup:/Network/Service/lan/DNS"
        let child = "lab.zone.example.org"
        let native = prefix + "sing-tun-" + String(repeating: "a", count: 32) + "/DNS"
        var data: [String:[String:Any]] = [
            "State:/Network/Global/IPv4": ["PrimaryService": "lan", "PrimaryInterface": "en0"],
            prefix+"lan/IPv4": ["InterfaceName": "en0"],
            saved: ["ServerAddresses": ["192.0.2.12"], "SearchDomains": [child]],
            prefix+"vpn/DNS": ["InterfaceName": "utun7", "ServerAddresses": ["203.0.113.10"],
                               "SupplementalMatchDomains": ["zone.example.org"]]
        ]
        #expect(MacDNS.snapshot(data).lan == ["192.0.2.12"])
        data[active] = data[saved]
        let baseline = MacDNS.snapshot(data)
        data[native] = ["ServerAddresses": ["198.18.0.2", "fdfe:dcba:9876::2"], "SupplementalMatchDomains": [""], "SupplementalMatchOrders": [1]]
        #expect(try MacDNS.tunRegistration(in: data, baseline: baseline, registration: native, ipv6: true) == native)
        data[active]?["ServerAddresses"] = ["192.0.2.99"]
        #expect(throws: MacDNS.UpstreamChanged.self) {
            try MacDNS.tunRegistration(in: data, baseline: baseline, registration: native, ipv6: true)
        }
        data[native] = nil
        let current = MacDNS.snapshot(data)
        #expect(current.lan == ["192.0.2.99"])
        #expect(current.zones[child] == current.lan)
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String:Any]
        #expect(wire?["lanZones"] as? [String] == [child])
        data[saved]?["ServerAddresses"] = ["192.0.2.13"]
        #expect(MacDNS.snapshot(data) != current)
        #expect(MacDNS.snapshot(data).lan == current.lan)
        data[saved]?["SearchDomains"] = [child, "saved.example.org"]
        #expect(MacDNS.snapshot(data).zones["saved.example.org"] == [])
        // Sharing an address with the primary service does not prove ownership.
        data[prefix+"other/IPv4"] = ["InterfaceName": "en1"]
        data[prefix+"other/DNS"] = data[active]
        let ambiguous = try JSONSerialization.jsonObject(with: JSONEncoder().encode(MacDNS.snapshot(data))) as? [String:Any]
        #expect(ambiguous?["lanZones"] as? [String] == [])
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

@Test func dnsDiagnosticsUseConfirmedChainAndHideUnknownRuntimeIDs() throws {
    let labels = DNSProbeReport.labels(
        routes: ["primary":"group", "main":"group", "chain":"exit", "relay":"hop", "server":"last"],
        outlets: ["primary":"示例策略组", "chain":"示例代理链", "relay":"示例节点 01", "server":"示例代理"],
        chainHops: ["chain":["relay","server"]])
    let raw = """
        {"Policy":true,"Attempts":[
          {"Server":"Example","Route":"group","Stage":"proxy","Failure":"timeout","Code":0,"MS":5000},
          {"Server":"Example","Route":"group","Stage":"tls","Failure":"certificate","Code":0,"MS":200,
           "Chain":["exit","group"]},
          {"Server":"Example","Route":"group","Stage":"body","Failure":"http","Code":503,"MS":300,
           "Chain":["unmapped","group"]}],
         "HTTPS":{"Server":"","Route":"direct","Stage":"tcp","Failure":"refused","Code":0,"MS":1}}
        """
    let report = try JSONDecoder().decode(DNSProbeReport.self, from: Data(raw.utf8))
    let attempts = try #require(report.attempts)
    #expect(report.policy)
    #expect(!attempts[0].confirmed)
    #expect(attempts[0].path(labels: labels) == "示例策略组")
    #expect(attempts[0].failureTitle != attempts[1].failureTitle)
    #expect(attempts[1].confirmed)
    #expect(attempts[1].path(labels: labels) == "示例策略组 → 示例代理链 (示例节点 01 → 示例代理)")
    #expect(!attempts[2].path(labels: labels).contains("unmapped"))
    #expect(attempts[2].failureTitle == "HTTP 503")
    #expect(report.https?.path(labels: labels) == String(localized: "直连"))
}
