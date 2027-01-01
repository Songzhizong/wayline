import CryptoKit
import Darwin
import Foundation
import WaylineApplication
@testable import WaylineBridgeMihomo
import WaylineRuntimeAPI
import WaylineDomain
import WaylineRuntime
@testable import WaylinePersistence

@main enum SessionTests {
    static func reserve(backlog: Int32 = 16) throws -> (Int32, Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout.size(ofValue: a))
        let bound = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 && listen(fd, backlog) == 0
            }
        }
        guard bound else { throw RuntimeFailure.unavailable }
        return (fd, Int(UInt16(bigEndian: a.sin_port)))
    }

    static func verifyShortFlow(_ session: RuntimeSession<MihomoBridge>, port: Int) async throws {
        let (server, target) = try reserve()
        defer { close(server) }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = TrafficHistory(root: root)
        var preferences = TrafficPreferences()
        preferences.enabled = true
        try await history.configure(preferences)
        let epoch = try await history.begin()
        try await session.setTrafficRecording(true)
        let before = try await session.sample()
        let catalog = PersonalLibrary().services
        if let first = before.traffic { try await history.append(first, epoch: epoch, catalog: catalog) }
        guard before.traffic?.deltas.isEmpty == true else { throw RuntimeFailure.mismatch }
        do {
            let client = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(client) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(port).bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            let host = "127.0.0.1:\(target)"
            let request = "CONNECT \(host) HTTP/1.1\r\nHost: \(host)\r\n\r\nhello"
            var waiting = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
            guard connected == 0, request.withCString({ write(client, $0, request.utf8.count) }) == request.utf8.count,
                  poll(&waiting, 1, 5000) > 0 else { throw RuntimeFailure.unavailable }
            let peer = accept(server, nil, nil)
            defer { close(peer) }
            waiting.fd = peer
            var buffer = [UInt8](repeating: 0, count: 5)
            guard peer >= 0, poll(&waiting, 1, 5000) > 0, read(peer, &buffer, 5) == 5,
                  buffer == Array("hello".utf8) else { throw RuntimeFailure.communication }
        }
        // Do not poll while the short flow is active.
        try await Task.sleep(for: .milliseconds(200))
        let sample = try await session.sample()
        guard let batch = sample.traffic, !batch.incomplete, batch.deltas.count == 1,
              let item = batch.deltas.first, item.isNew, item.uploaded == 5,
              item.connection.port == target, item.connection.ended != nil, item.connection.process.pid == nil,
              item.connection.source.kind == .local, item.connection.source.ip == "127.0.0.1",
              item.connection.source.inboundPort == port, item.connection.source.port == nil,
              item.connection.exit.result == .direct, !sample.rows.contains(where: { $0.id == item.connection.id }),
              try await session.sample().traffic?.deltas.isEmpty == true else { throw RuntimeFailure.mismatch }
        try await session.setTrafficRecording(false)
        guard try await session.sample().traffic == nil else { throw RuntimeFailure.mismatch }
        try await history.append(batch, epoch: epoch, catalog: catalog)
        try await history.append(batch, epoch: epoch, catalog: catalog)
        try await history.finish()
        let restored = TrafficHistory(root: root)
        let status = try await restored.load()
        let start = Date(timeIntervalSince1970: floor(item.connection.started.timeIntervalSince1970 / 3600) * 3600)
        let report = try await restored.report(from: start, to: start.addingTimeInterval(7200), by: .result)
        guard !status.hasGaps, report.rows.count == 1, let direct = report.rows.first,
              direct.key == Connection.Result.direct.rawValue, direct.connections == 1, direct.uploaded == 5
        else { throw RuntimeFailure.mismatch }
        print("PASS closed-only loopback traffic, attribution, SQLite recovery, replay and opt-out")
    }

    static func verifyRouting(_ session: RuntimeSession<MihomoBridge>, _ status: RuntimeStatus,
                              _ rule: PersonalRule, _ target: String, _ port: Int, _ server: Int32, expectedExit: String? = nil, mixed: Bool = false) async throws {
        let baseline = try await session.ruleHits(revision: status.revision)
        var observation = RuleVerification(rule: rule, target: target, revision: status.revision,
                                           session: status.sessionStarted, start: .now)
        let client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(client) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { throw RuntimeFailure.unavailable }
        let host = "127.0.0.1:443"
        let request = "CONNECT \(host) HTTP/1.1\r\nHost: \(host)\r\n\r\nhello"
        guard request.withCString({ write(client, $0, request.utf8.count) }) == request.utf8.count else {
            throw RuntimeFailure.unavailable
        }
        var waiting = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
        guard poll(&waiting, 1, 5000) > 0 else { throw RuntimeFailure.unavailable }
        let peer = accept(server, nil, nil)
        guard peer >= 0 else { throw RuntimeFailure.unavailable }
        defer { close(peer) }
        let response = "HTTP/1.1 200 Connection established\r\n\r\n"
        _ = response.withCString { write(peer, $0, response.utf8.count) }
        for _ in 0..<30 {
            let sample = try await session.sample()
            observation.observe(sample.rows)
            if observation.counts.total > 0 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        observation.finish()
        let after = try await session.ruleHits(revision: status.revision)
        let readings = try await session.ruleStatistics(revision: status.revision)
        guard let before = baseline[rule.id], after[rule.id] == before + 1 else { throw RuntimeFailure.mismatch }
        if mixed {
            guard readings[rule.id] == nil else { throw RuntimeFailure.mismatch }
        } else {
            guard let hit = readings[rule.id], hit.latest != nil, hit.count == after[rule.id] else {
                throw RuntimeFailure.mismatch
            }
        }
        observation.compareHits(before: baseline, after: after)
        guard observation.result == .confirmed, let hit = observation.records.first?.row,
              hit.ruleID == rule.id, hit.outletIDs.contains(expectedExit ?? target), hit.exit.result == .proxy,
              observation.hitSignal else {
            print("FAIL routing verification", observation.result, observation.counts, observation.hitSignal)
            throw RuntimeFailure.mismatch
        }
        guard hit.source.kind == .local, hit.source.ip == "127.0.0.1", hit.source.inboundPort == port,
              hit.source.port != nil, hit.inbound == "HTTPS" else { throw RuntimeFailure.mismatch }
        print("PASS routing verification through loopback and native rule counters", expectedExit == nil ? "group" : "other traffic")
    }

    // Two independent catalogs deliberately use the same display name.
    static func comparePaths(_ session: RuntimeSession<MihomoBridge>, _ status: RuntimeStatus,
                             _ loaded: SourceDocument, _ listener: Int32, core: URL, digest: Data) async throws {
        let limit = KernelSettings.SpeedTest.concurrencyRange.upperBound
        let capacity = 2 * limit
        let (other, port) = try reserve(backlog: Int32(capacity))
        defer { close(other) }
        let second = try SourceOverrides().merge(SourceYAML.document("""
        proxies: [{name: Sample, type: http, server: 127.0.0.1, port: \(port)}]
        """, id: UUID(), version: UUID()))
        let a = ConfigurationCatalog(loaded, label: "A"), b = ConfigurationCatalog(second, label: "B")
        var library = PersonalLibrary()
        let chain = PersonalLibrary.Chain(name: "Sample chain", relay: .node(a.id, "Sample"), exit: .node(b.id, "Sample"))
        library.chains = [chain]
        let catalog = try PersonalCatalog(library, document: PersonalEditor.document(library),
            external: [a.id: a.personalEndpoints, b.id: b.personalEndpoints])
        let ids = [a.nodes[0].id, b.nodes[0].id, PersonalLibrary.key(chain.id)]
        let route = GlobalRoute(selection: ProxySelection(profile: a.key, groups: [], state: SessionState()),
                                sources: [a, b], library: catalog, primary: nil, pin: nil)
        let plan = try ConfigurationComposer.compose(route: route, preview: nil, rules: nil,
            library: library, personal: catalog, paused: true, mode: .direct, measurementNodes: Set(ids))
        let input = RuntimeConfiguration(configuration: plan, documents: [a.id: loaded, b.id: second],
                                         library: library, settings: AppSettings(), target: .localOnly)
        let snapshot = DNSChannel.snapshot()
        let target = ServiceTarget("Sample", "http://127.0.0.1:9/")
        let compare = try await session.prepareComparison(target, input: input, revision: status.revision)
        // The two paths entering A share a listener. Identify the second CONNECT
        // on the wire instead of assuming which concurrent request arrived first.
        @Sendable func connection(_ fd: Int32) throws -> Int32 {
            var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 4000) > 0 else { throw RuntimeFailure.unavailable }
            let peer = accept(fd, nil, nil)
            guard peer >= 0 else { throw RuntimeFailure.unavailable }
            return peer
        }
        @Sendable func request(_ peer: Int32) throws -> String {
            var bytes = [UInt8]()
            while bytes.count < 4096 {
                var ready = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
                var byte: UInt8 = 0
                guard poll(&ready, 1, 3000) > 0, read(peer, &byte, 1) == 1 else { throw RuntimeFailure.mismatch }
                bytes.append(byte)
                if bytes.suffix(4).elementsEqual([13, 10, 13, 10]) { return String(decoding: bytes, as: UTF8.self) }
            }
            throw RuntimeFailure.invalid
        }
        @Sendable func respond(_ fd: Int32) throws -> Int {
            let peer = try connection(fd)
            defer { close(peer) }
            func send(_ response: String) throws {
                guard response.withCString({ write(peer, $0, response.utf8.count) }) == response.utf8.count else {
                    throw RuntimeFailure.mismatch
                }
            }
            let connected = "HTTP/1.1 200 Connection established\r\n\r\n"
            var first = try request(peer)
            let twoHops = first.hasPrefix("CONNECT 127.0.0.1:\(port) ")
            if twoHops {
                guard fd == listener else { throw RuntimeFailure.mismatch }
                try send(connected)
                first = try request(peer)
            }
            guard first.hasPrefix("CONNECT 127.0.0.1:9 ") else { throw RuntimeFailure.mismatch }
            try send(connected)
            let get = try request(peer)
            guard get.hasPrefix("GET / HTTP"), get.contains("Wayline/1.0"), !get.contains("Cookie:") else {
                throw RuntimeFailure.mismatch
            }
            let code = twoHops ? 204 : fd == listener ? 202 : 200
            try send("HTTP/1.1 \(code) Test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return code
        }

        let standalone = try await MihomoBridge(executable: core, expectedSHA256: digest).measurement(input, aliases: [:])
        do {
            guard let service = standalone.service else { throw RuntimeFailure.unavailable }
            var expected = target
            expected.expected = 202
            for i in [0, 1, 2] {
                let fd = i == 1 ? other : listener
                let server = Task.detached { try respond(fd) }
                let answer = try await service(ids[i], expected)
                guard answer.code == (try await server.value), (answer.state == .normal) == (i == 0),
                      await session.status?.revision == status.revision else { throw RuntimeFailure.mismatch }
            }
        } catch {
            await standalone.close()
            throw error
        }
        await standalone.close()
        print("PASS standalone service GET, expected status and fixed chain through loopback proxies")

        // A single acceptor per listener keeps poll's timeout effective even
        // if one of the expected requests never arrives.
        let firstServer = Task.detached { for _ in 0..<3 { _ = try respond(listener) } }
        let secondServer = Task.detached { try respond(other) }
        let requests = ids.map { id in Task { try await compare(.fixed(id)) } }
        var ordinary = target
        ordinary.outlet = ids[0]
        let check = try await session.checkService(ordinary, revision: status.revision)
        guard check.code == 202 else { throw RuntimeFailure.mismatch }
        for (i, task) in requests.enumerated() {
            let answer = try await task.value
            guard answer.result?.code == [202, 200, 204][i], answer.hops.map(\.identities) == [[ids[i]]],
                  await session.status?.revision == status.revision, DNSChannel.snapshot() == snapshot else {
                throw RuntimeFailure.mismatch
            }
        }
        try await firstServer.value
        _ = try await secondServer.value
        print("PASS concurrent loaded, unloaded, two-hop and ordinary requests with separate identities")

        // Occupy all shared service workers. A queued cancellation must finish
        // without waiting for, or sending anything after, the active CONNECTs.
        let pending = (0..<limit).map { _ in Task { _ = try await compare(.fixed(ids[1])) } }
            + (0..<limit).map { _ in Task { [ordinary] in _ = try await session.checkService(ordinary, revision: status.revision) } }
        defer { for task in pending { task.cancel() } }
        var peers = [Int32]()
        defer { for peer in peers { close(peer) } }
        for i in pending.indices {
            let peer = try connection(i < limit ? other : listener)
            peers.append(peer)
            guard try request(peer).hasPrefix("CONNECT 127.0.0.1:9 ") else { throw RuntimeFailure.mismatch }
        }
        let queued = Task { try await compare(.fixed(ids[1])) }
        try await Task.sleep(for: .milliseconds(80))
        let start = ContinuousClock.now
        queued.cancel()
        do { _ = try await queued.value; throw RuntimeFailure.mismatch } catch is CancellationError {}
        guard start.duration(to: .now) < .milliseconds(500) else { throw RuntimeFailure.mismatch }
        for task in pending { task.cancel() }
        for task in pending {
            do { _ = try await task.value; throw RuntimeFailure.mismatch } catch is CancellationError {}
        }
        let elapsed = start.duration(to: .now)
        let retries = pending.map { _ in Task { try await compare(.fixed(ids[1])) } }
        for peer in peers {
            var readable = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            var byte: UInt8 = 0
            guard poll(&readable, 1, 500) > 0, read(peer, &byte, 1) == 0 else { throw RuntimeFailure.mismatch }
        }
        for _ in retries { _ = try respond(other) }
        for task in retries {
            guard try await task.value.result?.code == 200 else { throw RuntimeFailure.mismatch }
        }
        var extra = pollfd(fd: other, events: Int16(POLLIN), revents: 0)
        guard elapsed < .seconds(2), poll(&extra, 1, 100) == 0, DNSChannel.snapshot() == snapshot,
              await session.status?.revision == status.revision else { throw RuntimeFailure.mismatch }
        print("PASS queued cancellation, \(capacity) disconnected CONNECTs and immediate slot reuse in \(elapsed)")
    }

    static func testServerProbe(_ probe: NodeMeasurement) async throws {
        let (listener, number) = try reserve()
        defer { close(listener) }
        let fields = ["server": "127.0.0.1", "type": "socks5", "port": String(number)]
        guard let endpoint = ServerEndpoint(fields) else { throw RuntimeFailure.invalid }
        let responder = Task.detached { () -> Bool in
            var poller = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 4000) > 0 else { return false }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return false }
            defer { close(client) }
            var greeting = [UInt8](repeating: 0, count: 4)
            guard recv(client, &greeting, 4, MSG_WAITALL) == 4, greeting == [5, 2, 0, 2] else { return false }
            return send(client, [UInt8(5), 2], 2, 0) == 2
        }
        let result = try await probe.connection(endpoint)
        guard await responder.value, result.state == .reachable, result.ip == "127.0.0.1" else {
            throw RuntimeFailure.mismatch
        }
        let timeout = try await probe.connection(endpoint)
        guard timeout.state == .timedOut else { throw RuntimeFailure.mismatch }
    }

    static func benchmarkProviders(_ session: RuntimeSession<MihomoBridge>, port: Int) async throws {
        let rows = (0..<500).map {
            "      - {name: N\($0), type: http, server: 127.0.0.1, port: 8080}"
        }.joined(separator: "\n")
        let text = """
        proxy-providers:
          Pool:
            type: inline
            filter: ^N
            payload:
        \(rows)
        proxy-groups:
          - {name: First, type: select, proxies: [DIRECT, REJECT], use: [Pool]}
          - {name: Second, type: select, use: [Pool]}
        rules: ['DOMAIN,a.example.org,Second', 'MATCH,First']
        """
        let id = UUID(), version = UUID()
        let start = ContinuousClock.now
        let doc = try SourceOverrides().merge(SourceYAML.document(text, id: id, version: version))
        print("parse", start.duration(to: .now))
        let source = ConfigurationCatalog(doc, label: "Test")
        let preview = source.preview(in: [source], personal: nil)
        func input(_ pin: ProxyMember) throws -> RuntimeConfiguration {
            var state = SessionState()
            state.mockProfile = source.key
            state.mockSelections[source.key] = [preview.groups[0].id: pin.id]
            let selection = ProxySelection(profile: source.key, groups: preview.groups, state: state)
            let route = GlobalRoute(selection: selection, sources: [source], library: nil, primary: source.defaultOutlet, pin: nil)
            let library = PersonalLibrary()
            let plan = try ConfigurationComposer.compose(route: route, preview: preview, rules: ConfigurationRules(doc),
                library: library, personal: nil, paused: false, mode: .rule)
            var settings = AppSettings()
            settings.proxy.mixedPort.port = port
            return RuntimeConfiguration(configuration: plan, documents: [doc.id:doc], library: library,
                                        settings: settings, target: .localOnly, login: nil)
        }
        let initial = try input(.direct), selected = try input(.reject)
        let compile = ContinuousClock.now
        let result = try MihomoCompiler.compile(initial)
        print("compile", compile.duration(to: .now), "bytes", result.yaml.count)
        do {
            let launch = ContinuousClock.now
            _ = try await session.apply(initial)
            print("start", launch.duration(to: .now))
            let change = ContinuousClock.now
            _ = try await session.apply(selected)
            print("select", change.duration(to: .now))
            await session.stop()
        } catch {
            await session.stop()
            throw error
        }
    }

    static func main() async throws {
        if CommandLine.arguments.contains("--benchmark-providers") {
            let (fd, port) = try reserve()
            close(fd)
            let core = URL(fileURLWithPath: CommandLine.arguments[1])
            let digest = Data(SHA256.hash(data: try Data(contentsOf: core)))
            try await benchmarkProviders(RuntimeSession(bridge: MihomoBridge(executable: core, expectedSHA256: digest)), port: port)
            return
        }
        let core = URL(fileURLWithPath: CommandLine.arguments[1])
        let digest = Data(SHA256.hash(data: try Data(contentsOf: core)))
        let locks = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: locks) }
        let session = RuntimeSession(bridge: MihomoBridge(executable: core, expectedSHA256: digest,
            lockDirectory: CommandLine.arguments.contains("--benchmark") ? nil : locks))
        let (blocker, unavailable) = try reserve()
        defer { close(blocker) }
        let (fd, port) = try reserve()
        close(fd)
        let raw = try SourceYAML.document("""
        proxy-groups: [{name: Pick, type: select, proxies: [DIRECT, REJECT]}]
        rules: ['MATCH,Pick']
        """, id: UUID(), version: UUID())
        let doc = try SourceOverrides().merge(raw)
        let chained = try SourceOverrides().merge(SourceYAML.document("""
        proxies:
          - { name: First, type: socks5, server: 127.0.0.1, port: \(unavailable) }
          - { name: Last, type: socks5, server: 127.0.0.1, port: \(unavailable), dialer-proxy: First }
        rules: ['MATCH,Last']
        """, id: UUID(), version: UUID()))
        let library = PersonalLibrary()
        let credentialID = UUID()
        func input(_ p: Int, _ mode: RoutingMode, _ member: String? = nil, lan: Bool = false, password: String? = nil,
                   chain: Bool = false, source override: SourceDocument? = nil,
                   network: UUID? = nil, interface: String = "", rules: [PersonalRule]? = nil) throws -> RuntimeConfiguration {
            let library = try rules.map { try library.replacingRules($0) } ?? library
            let doc = override ?? (chain ? chained : doc)
            let source = ConfigurationCatalog(doc, label: "Test")
            let preview = source.preview(in: [source], personal: nil)
            var state = SessionState()
            state.mockProfile = source.key
            if let member { state.mockSelections[source.key] = [preview.groups[0].id: member] }
            let selection = ProxySelection(profile: source.key, groups: preview.groups, state: state)
            let route = GlobalRoute(selection: selection, sources: [source], library: nil, primary: source.defaultOutlet, pin: nil)
            let plan = try ConfigurationComposer.compose(route: route, preview: preview, rules: ConfigurationRules(doc),
                library: library, personal: nil, paused: false, mode: mode)
            var settings = AppSettings()
            settings.proxy.allowLan = lan
            settings.kernel.interfaceName = interface
            settings.proxy.mixedPort.port = p
            let login = try password.map { try ProxyLogin(username: "test", password: $0) }
            if login != nil { settings.proxy.credentialID = credentialID }
            return RuntimeConfiguration(configuration: plan, documents: [doc.id:doc],
                library: library, settings: settings, target: .localOnly, login: login.map { (credentialID, $0) }, networkRevision: network, dnsPrimary: source.defaultOutlet)
        }
        do {
            if CommandLine.arguments.contains("--traffic") {
                _ = try await session.apply(input(port, .direct))
                try await verifyShortFlow(session, port: port)
                await session.stop()
                return
            }
            if CommandLine.arguments.contains("--benchmark") {
                let cases = try [("start", input(port, .rule)), ("select", input(port, .rule, ProxyMember.reject.id)),
                                 ("reload", input(port, .direct))]
                for round in 1...7 {
                    for (label, config) in cases {
                        let start = ContinuousClock.now
                        _ = try await session.apply(config)
                        print("round \(round) \(label) \(start.duration(to: .now))")
                    }
                    let start = ContinuousClock.now
                    await session.stop()
                    print("round \(round) stop \(start.duration(to: .now))")
                }
                return
            }
            // A controlled replacement must retain the verified listener while
            // release is unconfirmed. Full shutdown must still be possible.
            var guarded = MihomoBridge(executable: core, expectedSHA256: digest, lockDirectory: locks)
            guarded.beforeListenerStop = { throw CancellationError() }
            let retained = RuntimeSession(bridge: guarded)
            let retainedStatus = try await retained.apply(input(port, .direct))
            do {
                _ = try await retained.apply(input(port, .rule), restart: true)
                preconditionFailure("replacement ignored outstanding release")
            } catch RuntimeFailure.releasePending {}
            let survivor = try await retained.sample(eventsAfter: 0, session: retainedStatus.session)
            precondition(survivor.status.revision == retainedStatus.revision)
            await retained.stop()
            print("PASS retained previous listener until release, explicit shutdown")
            // Include an otherwise unused node in direct mode, with an occupied listener.
            let probeSource = ConfigurationCatalog(chained, label: "Probe")
            let probeSelection = ProxySelection(profile: probeSource.key, groups: [], state: SessionState())
            let probeRoute = GlobalRoute(selection: probeSelection, sources: [probeSource], library: nil,
                                         primary: nil, pin: nil)
            let node = probeSource.nodes[0]
            let probePlan = try ConfigurationComposer.compose(route: probeRoute, preview: nil, rules: nil,
                library: library, personal: nil, paused: true, mode: .direct, measurementNodes: [node.id])
            precondition(probePlan.dependencies[node.id] != nil)
            // Alias-only changes can compile to identical bytes. A superseded
            // preparation must not republish even a single DNS name.
            let link = PersonalLibrary.Link(source: chained.id, original: node.name, name: "Alias")
            let alias = PersonalLibrary.key(link.id)
            var linked = PersonalLibrary()
            linked.links = [link]
            let personal = try PersonalCatalog(linked, document: PersonalEditor.document(linked),
                external: [chained.id: probeSource.personalEndpoints])
            let linkedRoute = GlobalRoute(selection: probeSelection, sources: [probeSource], library: personal,
                                          primary: nil, pin: nil)
            func aliasInput(_ id: String) throws -> RuntimeConfiguration {
                let plan = try ConfigurationComposer.compose(route: linkedRoute, preview: nil, rules: nil,
                    library: linked, personal: personal, paused: true, mode: .direct, measurementNodes: [id])
                var settings = AppSettings()
                settings.proxy.mixedPort.port = port
                return .init(configuration: plan, documents: [chained.id: chained], library: linked,
                             settings: settings, target: .localOnly, dnsPrimary: alias)
            }
            let usingLink = try aliasInput(alias), usingNode = try aliasInput(node.id)
            guard try MihomoCompiler.compile(usingLink).yaml == MihomoCompiler.compile(usingNode).yaml else {
                throw RuntimeFailure.mismatch
            }
            let linkedState = try await session.apply(usingLink, labels: [alias: "Alias"])
            let linkedRoutes = DNSChannel.snapshot()
            guard linkedRoutes.names.count == 2, linkedRoutes.names["main"] == linkedRoutes.names[alias] else { throw RuntimeFailure.unavailable }
            do {
                _ = try await session.apply(usingNode, isCurrent: { false })
                throw RuntimeFailure.mismatch
            } catch is CancellationError {}
            guard DNSChannel.snapshot() == linkedRoutes else {
                print("FAIL superseded candidate withdrew live alias")
                throw RuntimeFailure.mismatch
            }
            let unlinked = try await session.apply(usingNode)
            let refreshed = DNSChannel.snapshot()
            guard unlinked.session == linkedState.session, refreshed.names.isEmpty,
                  refreshed.version != linkedRoutes.version else {
                print("FAIL accepted alias withdrawal retained old DNS version")
                throw RuntimeFailure.mismatch
            }
            await session.stop()
            print("PASS same YAML alias retained on cancellation, withdrawn on acceptance")
            var probeSettings = AppSettings()
            probeSettings.proxy.mixedPort.port = unavailable
            probeSettings.kernel.speedTest.url = "http://127.0.0.1:\(unavailable)/204"
            probeSettings.kernel.speedTest.timeout = 1
            let probeInput = RuntimeConfiguration(configuration: probePlan, documents: [chained.id:chained],
                library: library, settings: probeSettings, target: .localOnly)
            let probe = try await MihomoBridge(executable: core, expectedSHA256: digest)
                .measurement(probeInput, aliases: [:])
            try await testServerProbe(probe)
            let delay = try await probe.latency(node)
            await probe.close()
            precondition(delay == nil)
            // A real client, kept open through sampling, independent of the core's internal probes.
            let (server, destination) = try reserve(backlog: Int32(KernelSettings.SpeedTest.concurrencyRange.upperBound))
            defer { close(server) }
            var rule = PersonalRule()
            rule.name = "示例规则"
            rule.addresses = ["127.0.0.1"]
            rule.ports = "443"
            // The configuration repeats the predicate but targets the group's inner node.
            let localDoc = try SourceOverrides().merge(SourceYAML.document("""
            proxies: [{name: Sample, type: http, server: 127.0.0.1, port: \(destination)}]
            proxy-groups: [{name: Pick, type: select, proxies: [Sample]}]
            rules: ['AND,((IP-CIDR,127.0.0.1/32),(DST-PORT,443)),Sample', 'MATCH,DIRECT']
            """, id: UUID(), version: UUID()))
            rule.exit = .configurationGroup(source: localDoc.id, name: "Pick")
            let verification = try input(port, .rule, source: localDoc, rules: [rule])
            let nodeID = ConfigurationCatalog.identity(localDoc, localDoc[.nodes][0], .nodes)
            let installed = try await session.apply(verification, labels: [nodeID: "Sample"])
            try await comparePaths(session, installed, localDoc, server, core: core, digest: digest)
            try await verifyRouting(session, installed, rule, verification.configuration.personal[0].target, port, server)
            // Identical compiled text can retain the old native counters across an ID change.
            let replacement = rule.copy()
            let replaced = try input(port, .rule, source: localDoc, rules: [replacement])
            let reused = try await session.apply(replaced, labels: [nodeID: "Sample"])
            guard reused.session == installed.session else { throw RuntimeFailure.mismatch }
            try await verifyRouting(session, reused, replacement, replaced.configuration.personal[0].target,
                                    port, server, mixed: true)
            let returned = try await session.apply(verification, labels: [nodeID: "Sample"])
            let readings = try await session.ruleStatistics(revision: returned.revision)
            let counters = try await session.ruleHits(revision: returned.revision)
            guard readings[rule.id] == nil, readings[replacement.id] == nil,
                  let count = counters[rule.id], count >= 2 else { throw RuntimeFailure.mismatch }
            print("PASS A/B/A hides mixed totals and preserves verification deltas")
            var later = rule.copy()
            later.exit = .reject
            rule.exit = .unassigned
            let follow = try input(port, .rule, source: localDoc, rules: [rule, later])
            let updated = try await session.apply(follow, labels: [nodeID: "Sample"])
            try await verifyRouting(session, updated, rule, follow.configuration.personal[0].target, port, server, expectedExit: nodeID)
            let afterFollow = try await session.ruleStatistics(revision: updated.revision)
            guard afterFollow[later.id]?.count == 0, afterFollow[later.id]?.latest == nil else {
                throw RuntimeFailure.mismatch
            }
            await session.stop()
            let candidate = try input(port, .rule)
            let primary = candidate.configuration.fallback
            let labels = [primary: "Example", "builtin:DIRECT": "Unauthorized"]
            let initial = try await session.apply(candidate, labels: labels)
            let live = try await session.measurement(extra: nil, aliases: [:], test: probeSettings.kernel.speedTest,
                                                     revision: initial.revision)
            try await testServerProbe(live)
            await live.close()
            print("PASS main and temporary cores negotiate SOCKS5 and time out without a target")
            let originalRoutes = DNSChannel.snapshot()
            precondition(originalRoutes.names.count == 2 && originalRoutes.names[primary] != nil && originalRoutes.names["main"] == originalRoutes.names[primary])
            // The offline child must report the immutable source position and
            // leave both the serving session and its DNS tag untouched.
            let bad = try SourceOverrides().merge(SourceYAML.document("""
            sub-rules: {Part: ['DOMAIN,example.org,DIRECT', 'DOMAIN-REGEX,[marker,REJECT']}
            rules: ['SUB-RULE,(NETWORK,TCP),Part', 'MATCH,DIRECT']
            """, id: UUID(), version: UUID()))
            do {
                _ = try await session.apply(input(port, .rule, source: bad))
                fatalError("accepted malformed sub-rule")
            } catch let error as CompilationDiagnostic {
                guard error.code == "invalid_rule", let at = error.location, at.source == bad.id,
                      at.version == bad.version, at.kind == .subRule, at.group == 0, at.index == 1,
                      !error.message.contains("marker") else { throw RuntimeFailure.mismatch }
            }
            let unchangedAfterCheck = await session.status
            precondition(unchangedAfterCheck?.revision == initial.revision)
            precondition(DNSChannel.snapshot() == originalRoutes)
            print("PASS offline sub-rule rejection retains session, selection and DNS version")
            // An indeterminate match must not turn a source default into
            // DIRECT. The subsequent service check still uses this revision.
            let word = try NSRegularExpression(pattern: #"\w"#)
            let privateWords = ["\u{F870}", "\u{F871}", "\u{F884}", "\u{F89F}"].filter {
                word.firstMatch(in: $0, range: NSRange(location: 0, length: 1)) != nil
            }
            for name in ["A\u{200B}A", "A\u{2060}A", "A\u{24B6}A", "A\u{1F170}A"] + privateWords.map({ "A" + $0 + "A" }) {
                for (provider, group, code) in [
                    (#"override: {proxy-name: [{pattern: '^A\b.A$', target: Chosen}]}, "#, "default-selected: Chosen", "unsupported_pool"),
                    ("", #"filter: '^A\b.A$', default-selected: "# + name, "unsupported_filter"),
                    ("", #"exclude-filter: '^A\B.A$', default-selected: "# + name, "unsupported_filter")
                ] {
                    let uncertain = try SourceOverrides().merge(SourceYAML.document("""
                    proxy-providers:
                      P: {type: inline, \(provider)payload: [{name: \(name), type: http, server: 127.0.0.1, port: \(unavailable)}]}
                    proxy-groups: [{name: Pick, type: select, proxies: [DIRECT], use: [P], \(group)}]
                    rules: ['MATCH,Pick']
                    """, id: UUID(), version: UUID()))
                    do {
                        _ = try await session.apply(input(port, .rule, source: uncertain))
                        throw RuntimeFailure.mismatch
                    } catch let failure as CompilationDiagnostic {
                        guard failure.code == code, !failure.message.contains(name) else { throw RuntimeFailure.mismatch }
                    }
                    guard await session.status?.revision == initial.revision, DNSChannel.snapshot() == originalRoutes else {
                        throw RuntimeFailure.mismatch
                    }
                }
            }
            print("PASS rejected word-boundary candidates preserve the live graph and DNS authorization")
            let (web, number) = try reserve()
            defer { close(web) }
            let responder = Task.detached {
                let client = accept(web, nil, nil)
                guard client >= 0 else { return }
                defer { close(client) }
                var bytes = [UInt8](repeating: 0, count: 4096)
                _ = read(client, &bytes, 4096)
                let response = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
                _ = response.withCString { write(client, $0, response.utf8.count) }
            }
            var target = ServiceTarget("loopback", "http://127.0.0.1:\(number)/")
            let report = try await session.checkService(target, revision: initial.revision)
            guard report.code == 204, report.exit == "直连", report.state == .normal else {
                print("Service check failed", report)
                throw RuntimeFailure.mismatch
            }
            await responder.value
            target.outlet = "missing"
            let missing = try await session.checkService(target, revision: initial.revision)
            precondition(missing.state == .unavailable)
            let duplicate = try await session.apply(input(port, .rule), labels: labels)
            precondition(duplicate.revision == initial.revision)
            let changed = try await session.apply(input(port, .rule, ProxyMember.reject.id), labels: labels)
            precondition(initial.session == changed.session && initial.revision != changed.revision)
            let newRoutes = DNSChannel.snapshot()
            precondition(newRoutes.names == originalRoutes.names && newRoutes != originalRoutes)
            let selected = try await session.sample()
            precondition(selected.events.contains { $0.kind == .selectionChanged })
            let cursor = selected.events.last!.id
            let delta = try await session.sample(eventsAfter: cursor, session: selected.status.session)
            precondition(delta.events.allSatisfy { $0.id > cursor })
            let reset = try await session.sample(eventsAfter: cursor, session: UUID())
            precondition(reset.events.contains { $0.kind == .selectionChanged })
            let restricted = try await session.apply(input(port, .rule, ProxyMember.reject.id), labels: [:])
            let restrictedRoutes = DNSChannel.snapshot()
            precondition(restricted.session == changed.session && restrictedRoutes.names.isEmpty &&
                         restrictedRoutes.version != nil && restrictedRoutes.version != newRoutes.version)
            print("PASS same YAML and runtime identities, DNS authorization withdrawn")
            let direct = try await session.apply(input(port, .direct))
            precondition(initial.session == direct.session && direct.mode == .direct)
            let secret = UUID().uuidString
            let shared = try await session.apply(input(port, .rule, ProxyMember.reject.id, lan: true, password: secret))
            precondition(shared.listeners.allowLan && shared.udp && shared.session != direct.session)
            let local = try await session.apply(input(port, .rule, password: secret))
            precondition(!local.listeners.allowLan && local.session != shared.session)
            _ = try await session.apply(input(port, .direct))
            print("PASS shared Mixed listener and return to loopback on the same port")
            do {
                _ = try await session.apply(input(unavailable, .direct))
                fatalError("accepted occupied port")
            } catch RuntimeFailure.restored {}
            let restored = try await session.sample()
            precondition(restored.status.session != initial.session && restored.status.listeners.mixedPort.port == port)
            // An inline declaration can change even if the source ID and version stay fixed.
            let owner = UUID(), version = UUID()
            func provider(_ value: String) throws -> SourceDocument {
                try SourceOverrides().merge(SourceYAML.document("""
                rule-providers:
                  Set: {type: inline, behavior: classical, payload: ['DOMAIN,\(value)']}
                rules: ['RULE-SET,Set,REJECT', 'MATCH,DIRECT']
                """, id: owner, version: version))
            }
            let set = try provider("a.example.org")
            let withSet = try await session.apply(input(port, .rule, source: set))
            precondition(withSet.session != restored.status.session)
            do {
                _ = try await session.apply(input(unavailable, .rule, source: set))
                fatalError("accepted occupied port with rule provider")
            } catch RuntimeFailure.restored {}
            let afterRollback = try await session.sample()
            precondition(afterRollback.status.session != withSet.session)
            do {
                _ = try await session.apply(input(unavailable, .rule, source: provider("b.example.org")))
                fatalError("restored retired provider payload")
            } catch RuntimeFailure.failed {}
            let withdrawn = await session.status
            precondition(withdrawn == nil && DNSChannel.snapshot().version == nil)
            print("PASS provider restart, verified rollback, changed payload denied and DNS withdrawn")
            for (declaration, content) in [
                ("domain", "example.org\n"),
                ("classical, payload: ['DOMAIN-REGEX,[private-marker']", "DOMAIN,example.org\nNETWORK,icmp\n")
            ] {
                let external = try SourceOverrides().merge(SourceYAML.document("""
                rule-providers:
                  Unused: {type: inline, behavior: domain, payload: [example.org]}
                  Sites: {type: file, path: routes.txt, format: text, behavior: \(declaration)}
                rules: ['RULE-SET,Sites,REJECT', 'MATCH,DIRECT']
                """, id: owner, version: version))
                let files = SubscriptionFiles(data: locks, subscriptions: locks)
                let prepared = try await files.runtimeDocument(external, plan: input(port, .rule, source: external).configuration)
                let fileCandidate = try input(port, .rule, source: prepared)
                do {
                    _ = try await session.apply(fileCandidate)
                    fatalError("accepted missing rule file")
                } catch let failure as CompilationDiagnostic {
                    precondition(failure.code == "rule_provider" && failure.location?.source == owner &&
                                 failure.location?.version == version && failure.location?.group == 1 &&
                                 failure.location?.index == nil && !failure.message.contains("routes.txt") &&
                                 !failure.message.contains("private-marker"))
                }
                let base = locks.appending(path: owner.uuidString + "/Providers")
                try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
                try Data(content.utf8).write(to: base.appending(path: "routes.txt"))
                let started = try await session.apply(fileCandidate)
                let duplicate = try await session.apply(fileCandidate)
                precondition(started.session == duplicate.session && started.revision == duplicate.revision)
                let before = try await session.sample()
                let loads = before.events.filter { $0.message?.contains("#2") == true && $0.kind == .info }
                precondition(loads.count == 1)
                let file = base.appending(path: "routes.txt")
                try Data((content + (declaration == "domain" ? "other.example.org" : "DOMAIN,other.example.org")).utf8)
                    .write(to: file, options: .atomic)
                let tag = DNSChannel.snapshot().version
                do {
                    _ = try await session.apply(input(unavailable, .rule, source: prepared))
                    fatalError("occupied replacement accepted")
                } catch RuntimeFailure.restored {}
                let recovered = try await session.sample()
                precondition(recovered.status.session != started.session && DNSChannel.snapshot().version != tag)
                let reloaded = recovered.events.filter { $0.message?.contains("#2") == true && $0.kind == .info }
                precondition(reloaded.count == 1 && reloaded.first?.message != loads.first?.message)
                try FileManager.default.removeItem(at: file)
                do {
                    _ = try await session.apply(input(unavailable, .rule, source: prepared))
                    fatalError("missing file accepted during replacement")
                } catch let failure as CompilationDiagnostic {
                    precondition(failure.code == "rule_provider" && failure.location?.group == 1)
                }
                let stopped = await session.status
                precondition(stopped == nil && DNSChannel.snapshot().version == nil)
            }
            print("PASS missing rule file location and retry after repair, including unusable fallback")
            // Use the currentness check between stopping the candidate and
            // restoring the old session to change only external file bytes.
            let pair = try SourceOverrides().merge(SourceYAML.document("""
            rule-providers:
              First: {type: file, path: first.yaml, behavior: classical}
              Second: {type: file, path: second.yaml, behavior: classical}
            rules: ['RULE-SET,First,REJECT', 'RULE-SET,Second,REJECT', 'MATCH,DIRECT']
            """, id: owner, version: version))
            let pairFiles = SubscriptionFiles(data: locks, subscriptions: locks)
            let pairDoc = try await pairFiles.runtimeDocument(pair, plan: input(port, .rule, source: pair).configuration)
            let pairInput = try input(port, .rule, source: pairDoc)
            let pairDirectory = locks.appending(path: owner.uuidString + "/Providers")
            let candidateFile = pairDirectory.appending(path: "first.yaml")
            let recoveryFile = pairDirectory.appending(path: "second.yaml")
            let valid = Data("payload:\n  - DOMAIN,example.org\n".utf8)
            for (candidateFails, restoreFails) in [(true, true), (false, true), (true, false)] {
                try valid.write(to: candidateFile, options: .atomic)
                try valid.write(to: recoveryFile, options: .atomic)
                _ = try await session.apply(pairInput)
                if candidateFails { try Data("broken".utf8).write(to: candidateFile, options: .atomic) }
                do {
                    _ = try await session.apply(input(unavailable, .rule, source: pairDoc), isCurrent: {
                        if await session.status == nil {
                            do {
                                try valid.write(to: candidateFile, options: .atomic)
                                if restoreFails && FileManager.default.fileExists(atPath: recoveryFile.path) {
                                    try FileManager.default.removeItem(at: recoveryFile)
                                }
                            } catch { return false }
                        }
                        return true
                    })
                    fatalError("accepted failed rule set replacement")
                } catch let failure as CompilationDiagnostic {
                    let message = failure.message
                    precondition(failure.location?.source == owner && failure.location?.version == version &&
                                 failure.location?.group == (candidateFails ? 0 : 1))
                    precondition(message.contains("#1") == candidateFails && message.contains("#2") == restoreFails)
                    precondition(message.contains("内核无法解析规则集内容。") == candidateFails &&
                                 message.contains("无法加载配置所需的集合或规则集，请检查来源、权限和格式。") == restoreFails &&
                                 message.contains("本地代理已停止") == restoreFails)
                    if candidateFails && restoreFails {
                        precondition(message.range(of: "#1")!.lowerBound < message.range(of: "#2")!.lowerBound)
                    }
                }
                let current = await session.status
                precondition((current == nil) == restoreFails && (DNSChannel.snapshot().version == nil) == restoreFails)
                await session.stop()
            }
            print("PASS distinct candidate and restoration rule failures, single failures and DNS authorization")
            let network = UUID()
            for otherNetwork in [true, false] {
                _ = try await session.apply(input(port, .direct, network: network))
                do {
                    _ = try await session.apply(input(unavailable, .direct,
                        network: otherNetwork ? UUID() : network, interface: otherNetwork ? "" : "lo0"))
                    throw RuntimeFailure.mismatch
                } catch RuntimeFailure.failed {}
                let remaining = await session.status
                precondition(remaining == nil && DNSChannel.snapshot().version == nil)
            }
            print("PASS rollback denied across network and outbound interface changes")
            let pool = try SourceOverrides().merge(SourceYAML.document("""
            proxies: [{name: Static, type: direct}]
            proxy-providers: {Pool: {type: file, path: sample.yaml}}
            proxy-groups: [{name: Pick, type: select, include-all: true, filter: '^A`^S`^B'}]
            rules: ['MATCH,Pick']
            """, id: UUID(), version: UUID()))
            let directory = locks.appending(path: pool.id.uuidString + "/Providers")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let staged = try await SubscriptionFiles(data: locks, subscriptions: locks)
                .runtimeDocument(pool, plan: input(port, .rule, source: pool).configuration)
            let catalog = ConfigurationCatalog(staged, label: "A")
            let group = catalog.preview(in: [catalog], personal: nil).groups[0]
            let path = directory.appending(path: "sample.yaml")
            try Data("proxies: [{name: B, type: direct}, {name: A, type: direct}]".utf8).write(to: path)
            let started = try await session.apply(input(port, .rule, source: staged))
            guard let actual = try await session.providerGroup(group, revision: started.revision),
                  actual.members.map(\.name) == ["A", "Static", "B"], let choice = actual.members.last?.id else {
                throw RuntimeFailure.mismatch
            }
            let pinned = try await session.apply(input(port, .rule, choice, source: staged))
            let current = try await session.providerGroup(group, revision: pinned.revision)
            precondition(pinned.session == started.session && current?.currentID == choice)
            try Data("proxies: [{name: A, type: direct}]".utf8).write(to: path, options: .atomic)
            var observed = current
            for _ in 0..<50 where observed?.members.count != 2 {
                try await Task.sleep(for: .milliseconds(100))
                observed = try await session.providerGroup(group, revision: pinned.revision)
            }
            precondition(observed?.members.map(\.name) == ["A", "Static"] && observed?.currentID == actual.members[0].id)
            let providerReset = try await session.sample().status
            precondition(providerReset.removedChoices == [group.id: choice])
            await session.stop()
            let coldReset = try await session.apply(input(port, .rule, choice, source: staged))
            precondition(coldReset.removedChoices == providerReset.removedChoices)
            await session.stop()
            try Data("proxies: [{name: B, type: socks5, server: 127.0.0.1, port: 81}, {name: A, type: direct}]".utf8)
                .write(to: path, options: .atomic)
            let defaults = try await session.apply(input(port, .rule, source: staged))
            let again = try await session.providerGroup(group, revision: defaults.revision)
            precondition(again?.currentID == actual.members[0].id && defaults.removedChoices.isEmpty)
            await session.stop()
            let global = try await session.apply(input(port, .global, choice, source: staged))
            let restoredGroup = try await session.providerGroup(group, revision: global.revision)
            precondition(restoredGroup?.currentID == choice)
            let directChoice = actual.members[0].id
            do {
                _ = try await session.apply(input(port, .global, directChoice, source: staged))
                fatalError("switched global proxy to a named direct adapter")
            } catch RuntimeFailure.providerSelection {}
            let keptGlobal = try await session.providerGroup(group, revision: global.revision)
            precondition(keptGlobal?.currentID == choice)
            await session.stop()
            do {
                _ = try await session.apply(input(port, .global, directChoice, source: staged))
                fatalError("started global proxy with a named direct adapter")
            } catch RuntimeFailure.providerSelection {}
            var providerRule = PersonalRule()
            providerRule.name = "Example"
            providerRule.addresses = ["login.example.org"]
            providerRule.exit = .configurationGroup(source: staged.id, name: "Pick")
            let ruleStatus = try await session.apply(input(port, .direct, choice, source: staged, rules: [providerRule]))
            let routed = try await session.providerGroup(group, revision: ruleStatus.revision)
            precondition(routed?.currentID == choice)
            do {
                _ = try await session.apply(input(port, .direct, directChoice, source: staged, rules: [providerRule]))
                fatalError("switched a personal rule to a named direct adapter")
            } catch RuntimeFailure.providerSelection {}
            let keptRule = try await session.providerGroup(group, revision: ruleStatus.revision)
            precondition(keptRule?.currentID == choice)
            await session.stop()
            print("PASS live provider removal, default after restart, cold global and rule restoration")
            let unavailablePool = try SourceOverrides().merge(SourceYAML.document("""
            proxy-providers: {Pool: {type: file, path: missing.yaml}}
            proxy-groups:
              - {name: Pick, type: select, include-all: true}
              - {name: Parent, type: select, proxies: [Pick]}
            rules: ['MATCH,Parent']
            """, id: UUID(), version: UUID()))
            let missingSource = try await SubscriptionFiles(data: locks, subscriptions: locks)
                .runtimeDocument(unavailablePool, plan: input(port, .rule, source: unavailablePool).configuration)
            let missingCatalog = ConfigurationCatalog(missingSource, label: "Missing")
            let missingGroup = missingCatalog.preview(in: [missingCatalog], personal: nil).groups[0]
            let missingStatus = try await session.apply(input(port, .rule, source: missingSource))
            let missingState = try await session.providerGroup(missingGroup, revision: missingStatus.revision)
            precondition(missingState?.providerFailure == true && missingState?.members.isEmpty == true)
            await session.stop()
            print("PASS missing provider reported without stopping ordinary rules")
            let trace = RuntimeTrace()
            let required = try input(port, .global, source: missingSource)
            do {
                _ = try await RuntimeTrace.$current.withValue(trace) { try await session.apply(required) }
                fatalError("accepted missing required provider")
            } catch RuntimeFailure.providerFailed {}
            let journal = LogJournal()
            journal.append("运行配置未能应用", .configuration, level: .error, report: "configurationApplyFailed",
                           trace: trace, preferences: .init())
            let diagnostics = DiagnosticReport(events: journal.events, source: missingCatalog, groups: [:], settings: .init(),
                                          selected: .global, running: nil, systemProxy: false, tun: false, dns: false,
                                          coreVersion: MihomoBridge.descriptor.version).text
            precondition(diagnostics.contains("failed file_read") && diagnostics.contains("coreRejected · provider_failed"))
            precondition(!diagnostics.contains("missing.yaml") && !diagnostics.contains(missingSource.id.uuidString))
            print("PASS failed startup retains anonymous provider evidence before controller readiness")
            let spare = try SourceOverrides().merge(SourceYAML.document("""
            proxy-providers: {Pool: {type: file, path: sample.yaml}}
            proxy-groups:
              - {name: Pick, type: select, use: [Pool]}
              - {name: Parent, type: select, proxies: [DIRECT, Pick]}
            rules: ['MATCH,Parent']
            """, id: pool.id, version: UUID()))
            let spareSource = try await SubscriptionFiles(data: locks, subscriptions: locks)
                .runtimeDocument(spare, plan: input(port, .rule, source: spare).configuration)
            try Data("proxies: [{name: A, type: direct}]".utf8).write(to: path, options: .atomic)
            let stale = try input(port, .rule, choice, source: spareSource)
            let cold = try await session.apply(stale)
            precondition(cold.removedChoices == [group.id: choice])
            let repeated = try await session.apply(input(port, .rule, source: spareSource))
            let available = try await session.providerGroup(group, revision: repeated.revision)
            guard repeated.session == cold.session, available?.currentID == available?.members.first?.id,
                  let replacementID = available?.members.first?.id else { throw RuntimeFailure.mismatch }
            do {
                _ = try await session.apply(input(unavailable, .rule, choice, source: spareSource))
                fatalError("accepted occupied port with stale spare pin")
            } catch RuntimeFailure.restored {}
            let recovered = try await session.sample().status
            let spareGroup = try await session.providerGroup(group, revision: recovered.revision)
            guard recovered.session != cold.session, spareGroup?.currentID == replacementID,
                  spareGroup?.members.first?.id == replacementID else { throw RuntimeFailure.mismatch }
            let repaired = try await session.apply(input(port, .rule, replacementID, source: spareSource))
            let fixed = try await session.providerGroup(group, revision: repaired.revision)
            precondition(repaired.session == recovered.session && fixed?.currentID == replacementID)
            await session.stop()
            print("PASS unselected stale child, verified reapply, rollback and live re-selection")
            // Force a 409 on the first PUT by preventing DNS link rotation
            // only in this test process. Remove the requested member before
            // the replacement child loads the file. Both generations are 1.
            guard let links = Child.linkDirectory else { throw RuntimeFailure.failed }
            let refreshedPool = directory.appending(path: "refreshed.yaml")
            try Data("proxies: [{name: C, type: direct}, {name: B, type: direct}]".utf8).write(to: refreshedPool)
            var bridge = MihomoBridge(executable: core, expectedSHA256: digest, lockDirectory: locks)
            bridge.beforeListenerStop = {
                guard access(links, W_OK) != 0 else { return }
                precondition(chmod(links, 0o700) == 0)
                precondition(rename(refreshedPool.path, path.path) == 0)
            }
            let retry = RuntimeSession(bridge: bridge)
            let initialSpare = try await retry.apply(stale)
            guard chmod(links, 0o500) == 0 else { throw RuntimeFailure.failed }
            defer { _ = chmod(links, 0o700) }
            do {
                _ = try await retry.apply(input(port, .rule, replacementID, source: spareSource))
                await retry.stop()
                throw RuntimeFailure.mismatch
            } catch RuntimeFailure.restored {
                let rollback = try await retry.sample().status
                let result = try await retry.providerGroup(group, revision: rollback.revision)
                precondition(rollback.session != initialSpare.session && result?.currentID == result?.members.first?.id && result?.currentID != choice)
                precondition(result?.members.map(\.name) == ["C", "B"])
                await retry.stop()
                print("PASS rejected missing replacement after 409 and restored spare")
            }
            for fallback in ["REJECT", "DIRECT"] {
                let empty = try SourceOverrides().merge(SourceYAML.document("""
                proxy-providers:
                  Pool:
                    type: inline
                    health-check: {enable: true, url: http://127.0.0.1:\(unavailable)/health}
                    payload: [{name: Alpha, type: direct}]
                proxy-groups:
                  - {name: Spare, type: select, use: [Pool], filter: '^none', empty-fallback: \(fallback)}
                rules: ['MATCH,DIRECT']
                """, id: UUID(), version: UUID()))
                let config = try input(port, .rule, source: empty)
                _ = try await session.apply(config)
                _ = try await session.apply(config)
                await session.stop()
                print("PASS filtered inline spare with empty fallback", fallback)
            }
            let beforeChain = try await session.apply(input(port, .direct))
            let withChain = try await session.apply(input(port, .rule, chain: true))
            precondition(withChain.session != beforeChain.session)
            let withoutChain = try await session.apply(input(port, .direct))
            precondition(withoutChain.session != withChain.session)
            let update = Task { try await session.apply(input(port, .rule)) }
            try await Task.sleep(for: .milliseconds(30))
            await session.stop()
            _ = await update.result
            let stopped = await session.status
            precondition(stopped == nil)
            for lan in [false, true] {
                let protected = try await session.apply(input(port, .direct, lan: true, password: UUID().uuidString))
                precondition(protected.udp)
                do {
                    _ = try await session.apply(input(unavailable, .direct, lan: lan, password: "changed"))
                    fatalError("accepted invalid rotation")
                } catch let conflict as ListenerConflict where conflict.port == unavailable {}
                let revoked = await session.status
                precondition(revoked == nil)
            }
            _ = try await session.apply(input(port, .direct))
            try await verifyShortFlow(session, port: port)
            async let first: Void = session.stop()
            async let second: Void = session.stop()
            _ = await (first, second)
            let finalStatus = await session.status
            precondition(finalStatus == nil)
            precondition(DNSChannel.snapshot().names.isEmpty)
            print("PASS verified DNS route publication, refresh and withdrawal")
            print("PASS Swift compiler, offline check, selection, reload, LAN switching, rollback, stop during apply, restart")
        } catch {
            await session.stop()
            print("Runtime session failure", error)
            exit(1)
        }
    }
}
