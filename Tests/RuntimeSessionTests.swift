import CryptoKit
import Darwin
import Foundation
import WaylineApplication
import WaylineBridgeMihomo
import WaylineRuntimeAPI
import WaylineDomain
import WaylineRuntime
@testable import WaylinePersistence

@main enum SessionTests {
    static func reserve() throws -> (Int32, Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout.size(ofValue: a))
        let bound = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 && listen(fd, 1) == 0
            }
        }
        guard bound else { throw RuntimeFailure.unavailable }
        return (fd, Int(UInt16(bigEndian: a.sin_port)))
    }

    static func testServerProbe() async throws {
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
        let result = await ServerProbe.connect(endpoint, timeout: 3)
        guard await responder.value, result.state == .reachable, result.ip == "127.0.0.1" else {
            throw RuntimeFailure.mismatch
        }
        let timeout = await ServerProbe.connect(endpoint, timeout: 1)
        guard timeout.state == .timedOut else { throw RuntimeFailure.mismatch }
    }

    static func main() async throws {
        try await testServerProbe()
        print("PASS SOCKS5 negotiation and timeout without a target")
        let core = URL(fileURLWithPath: CommandLine.arguments[1])
        let digest = Data(SHA256.hash(data: try Data(contentsOf: core)))
        let session = RuntimeSession(bridge: MihomoBridge(executable: core, expectedSHA256: digest))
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
                   chain: Bool = false) throws -> RuntimeConfiguration {
            let doc = chain ? chained : doc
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
            settings.proxy.mixedPort.port = p
            let login = try password.map { try ProxyLogin(username: "test", password: $0) }
            if login != nil { settings.proxy.credentialID = credentialID }
            return RuntimeConfiguration(configuration: plan, documents: [doc.id:doc],
                library: library, settings: settings, target: .localOnly, login: login.map { (credentialID, $0) })
        }
        do {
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
            // Include an otherwise unused node in direct mode, with an occupied listener.
            let probeSource = ConfigurationCatalog(chained, label: "Probe")
            let probeSelection = ProxySelection(profile: probeSource.key, groups: [], state: SessionState())
            let probeRoute = GlobalRoute(selection: probeSelection, sources: [probeSource], library: nil,
                                         primary: nil, pin: nil)
            let node = probeSource.nodes[0]
            let probePlan = try ConfigurationComposer.compose(route: probeRoute, preview: nil, rules: nil,
                library: library, personal: nil, paused: true, mode: .direct, measurementNodes: [node.id])
            precondition(probePlan.dependencies[node.id] != nil)
            var probeSettings = AppSettings()
            probeSettings.proxy.mixedPort.port = unavailable
            probeSettings.kernel.speedTest.url = "http://127.0.0.1:\(unavailable)/204"
            probeSettings.kernel.speedTest.timeout = 1
            let probeInput = RuntimeConfiguration(configuration: probePlan, documents: [chained.id:chained],
                library: library, settings: probeSettings, target: .localOnly)
            let probe = try await MihomoBridge(executable: core, expectedSHA256: digest)
                .measurement(probeInput, aliases: [:])
            let delay = try await probe.latency(node)
            await probe.close()
            precondition(delay == nil)
            let initial = try await session.apply(input(port, .rule))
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
            let duplicate = try await session.apply(input(port, .rule))
            precondition(duplicate.revision == initial.revision)
            let changed = try await session.apply(input(port, .rule, ProxyMember.reject.id))
            precondition(initial.session == changed.session && initial.revision != changed.revision)
            let selected = try await session.sample()
            precondition(selected.events.contains { $0.kind == .selectionChanged })
            let direct = try await session.apply(input(port, .direct))
            precondition(initial.session == direct.session && direct.mode == .direct)
            do {
                _ = try await session.apply(input(port, .direct, lan: true))
                fatalError("accepted LAN")
            } catch RuntimeFailure.scope {}
            let unchanged = try await session.sample()
            precondition(unchanged.status.revision == direct.revision)
            do {
                _ = try await session.apply(input(unavailable, .direct))
                fatalError("accepted occupied port")
            } catch RuntimeFailure.restored {}
            let restored = try await session.sample()
            precondition(restored.status.session != initial.session && restored.status.listeners.mixedPort.port == port)
            let withChain = try await session.apply(input(port, .rule, chain: true))
            precondition(withChain.session != restored.status.session)
            let withoutChain = try await session.apply(input(port, .direct))
            precondition(withoutChain.session != withChain.session)
            let update = Task { try await session.apply(input(port, .rule)) }
            try await Task.sleep(for: .milliseconds(30))
            await session.stop()
            _ = await update.result
            let stopped = await session.status
            precondition(stopped == nil)
            for invalid in [false, true] {
                let protected = try await session.apply(input(port, .direct, password: "dummy"))
                precondition(!protected.udp)
                do {
                    _ = try await session.apply(input(unavailable, .direct, lan: invalid, password: "changed"))
                    fatalError("accepted invalid rotation")
                } catch RuntimeFailure.scope where invalid {
                } catch RuntimeFailure.startupFailed where !invalid {}
                let revoked = await session.status
                precondition(revoked == nil)
            }
            _ = try await session.apply(input(port, .direct))
            async let first: Void = session.stop()
            async let second: Void = session.stop()
            _ = await (first, second)
            let finalStatus = await session.status
            precondition(finalStatus == nil)
            print("PASS Swift compiler, offline check, selection, reload, LAN rejection, rollback, stop during apply, restart")
        } catch {
            await session.stop()
            print("Runtime session failure", error)
            exit(1)
        }
    }
}
