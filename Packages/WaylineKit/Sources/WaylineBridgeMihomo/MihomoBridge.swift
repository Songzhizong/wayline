import Foundation
import Network
import Synchronization
import WaylineApplication
import WaylineCoreSPI
import WaylineRuntimeAPI
import WaylineDomain

private extension CoreProcessError {
    var failure: RuntimeFailure {
        switch self {
        case .alreadyRunning: .alreadyRunning
        case .untrustedCore: .untrustedCore
        case .unavailable: .environmentUnavailable
        case .timeout: .startupTimeout
        case .provider: .providerFailed
        case .providerSelection: .providerSelection
        case .failed: .startupFailed
        }
    }
}

public struct MihomoBridge: CoreBridge {
    /// Allow the host to detach consumers before a listener is replaced.
    public var beforeListenerStop: (@Sendable () async throws -> Void)?
    public static let descriptor = CoreDescriptor(name: "mihomo", version: CoreProcess.expectedVersion)

    public static func preview(_ rule: PersonalRule, target: String) -> String? {
        try? rule.expression(target: target)
    }

    public struct Candidate: Sendable, CustomStringConvertible {
        public var description: String { "MihomoBridge.Candidate(已隐藏)" }
        var output: MihomoCompilation
        var requested = Set<String>()
        let listeners: ProxySettings
        let login: ProxyLogin?
        let kernel: KernelSettings
        let networkRevision: UUID?
        let dnsNames: [String:String]
        let profile: String
        let labels: [String:String]
        let outletRegions: [String: ServerRegion]
        let personalNames: [UUID:String]
        private let ruleSetNames: [String:String]
        var pins: [String:String] { output.pins }
        let fallback: String

        private struct Dial: Hashable, Sendable {
            let relay: String
            let host: String
            let port: Int

            init(_ relay: String, _ host: String, _ port: Int) {
                self.relay = relay
                let name = host.lowercased()
                self.host = IPv6Address(name)?.debugDescription ?? (name.hasSuffix(".") ? String(name.dropLast()) : name)
                self.port = port
            }
        }
        private let paths: [Dial: [Connection.RelayPath]]

        init(_ input: RuntimeConfiguration, profile: String, labels: [String:String],
             previous: MihomoCompilation? = nil, loadCountry: () throws -> Data? = { nil }) throws {
            let result = try MihomoCompiler.compile(input, previous: previous, loadCountry: loadCountry)
            output = result
            for id in input.requestedGroups {
                guard result.names.removedChoices[id] == nil,
                      let name = result.names.forward["group:" + id], result.pins[name]?.isEmpty == false else {
                    throw RuntimeFailure.providerSelection
                }
                requested.insert(name)
            }
            listeners = input.settings.proxy
            login = input.login?.value
            kernel = input.settings.kernel.runtimeSettings
            networkRevision = input.networkRevision
            var routes = result.names.forward.filter {
                labels[$0.key] != nil && input.configuration.dependencies[$0.key] != nil
            }
            if let primary = input.dnsPrimary { routes["main"] = routes[primary] }
            dnsNames = routes
            self.profile = profile
            self.labels = labels
            self.outletRegions = input.outletRegions
            personalNames = Dictionary(input.library.rules.resolvedRules.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
            var sets = [String:String]()
            for doc in input.documents.values {
                for row in doc[.ruleProviders] {
                    let id = ConfigurationCatalog.identity(doc, row, .ruleProviders)
                    if let name = result.names.forward[id] { sets[name] = row.title }
                }
            }
            ruleSetNames = sets
            fallback = try result.names.route(input.configuration.fallback, requireProxy: input.configuration.mode == .global)
            // Index the exact dialer names and endpoints installed in this generation.
            // Keep collisions, including source nodes that also use dialer-proxy.
            let chains = Dictionary(uniqueKeysWithValues: input.library.chains.map { (PersonalLibrary.key($0.id), $0.name) })
            var paths = [Dial: [Connection.RelayPath]]()
            for endpoint in result.dialerEndpoints {
                let id = endpoint.id
                let chain = chains[id]
                let finalID = chain == nil ? id : input.configuration.dependencies[id]?.last
                let region = input.outletRegions[id] ?? finalID.flatMap { input.outletRegions[$0] }
                paths[Dial(endpoint.relay, endpoint.host, endpoint.port), default: []].append(
                    .init(chain: chain, finalNode: finalID.flatMap { labels[$0] }, region: region))
            }
            self.paths = paths
        }

        func relayPaths(_ item: MihomoController.Connection) -> [Connection.RelayPath] {
            let meta = item.metadata
            guard meta.type == "Inner", meta.inboundName.isEmpty, item.rule.isEmpty, item.rulePayload.isEmpty,
                  let dialer = item.chains?.last, let port = Int(meta.destinationPort), !paths.isEmpty else { return [] }
            let host = meta.host.isEmpty ? meta.destinationIP : meta.host
            return paths[Dial(dialer, host, port)] ?? []
        }

        func ruleDetail(_ item: MihomoController.Connection, known: Bool) -> String {
            guard known, item.rule == "RuleSet" else { return item.rulePayload }
            return ruleSetNames[item.rulePayload] ?? item.rulePayload
        }

        // Mihomo appends selectors as dialing unwinds, outermost last.
        func connectionExit(_ chain: [String], known: Bool) -> Connection.Exit {
            switch chain.first {
            case "DIRECT": return .direct
            case "REJECT", "REJECT-DROP": return .reject
            default: break
            }
            guard known, let first = chain.first, let ids = output.names.reverse[first],
                  let id = ids.first(where: { !$0.hasPrefix("group:") && labels[$0] != nil }), let name = labels[id] else { return .unknown }
            // An internal path and its parent group represent the same user-facing chain.
            let parent = output.names.chains[id] == nil ? nil : output.names.forward[id]
            let hops = chain.compactMap { key -> String? in
                if key == parent && key != first { return nil }
                return output.names.reverse[key]?.compactMap { labels[$0] }.first
            }
            // A subscription node can have several aliases. Never borrow a conflicting alias's flag.
            let regions = ids.compactMap { outletRegions[$0] }
            let region = regions.allSatisfy { $0 == regions.first } ? regions.first : .unknown
            let group = RuntimeNames.outlet(in: chain).flatMap { output.names.reverse[$0]?.first }
                .flatMap { $0.hasPrefix("group:") && labels[$0] != nil ? $0 : nil }
            return .init(.proxy, name, groupID: group.map { String($0.dropFirst("group:".count)) },
                         group: group.flatMap { labels[$0] }, hops: hops, region: region, identity: id)
        }
    }
    public struct Active: CoreState {
        public func sameAuthentication(_ input: RuntimeConfiguration) -> Bool {
            input.matchesAuthentication(listeners: candidate.listeners, login: candidate.login)
        }
        public func retiringChoices(_ removed: [String: String]) throws -> Self {
            var updated = self
            let changes = try updated.candidate.output.retire(removed)
            updated.status.removedChoices.merge(changes) { _, new in new }
            return updated
        }

        var candidate: Candidate
        let controller: MihomoController
        public internal(set) var status: RuntimeStatus
        public let grantTermination: Task<Void, Never>?
        let generation: Int
        let dnsVersion: String?
        let rules: [String: [MihomoController.Rule]]
        // A reused native counter can span multiple personal rule IDs.
        let mixedCounters: Set<Int>
    }
    private let tunContext: (grant: TUNGrant, dns: DNSProcess, settings: DNSSettings, network: DNSNetwork)?
    public var tunGrant: TUNGrant? { tunContext?.grant }
    private let process: CoreProcess
    private let dnsOwner = UUID()
    private let publishesDNS: Bool
    let checker: CoreChecker
    // This bridge is bound to one pinned core binary. Keep only digests of
    // successful offline checks, never credentials, YAML or failed results.
    private final class ValidationCache: Sendable {
        struct Key: Equatable {
            let content: Data
            let country: Data?
        }
        let keys = Mutex<[Key]>([])
    }
    private let validated = ValidationCache()

    private let loadCountry: @Sendable () throws -> Data?

    public func countries(_ addresses: [String], data: Data) async throws -> [String] {
        try await checker.countries(addresses, data: data)
    }

    public func validateCountry(_ data: Data) async throws {
        try await checker.validateCountry(data)
    }

    public init(executable: URL, expectedSHA256: Data, lockDirectory: URL? = nil, tunGrant: (grant: TUNGrant, dns: DNSProcess, settings: DNSSettings, network: DNSNetwork)? = nil,
                managedLaunch: ManagedCoreLaunch? = nil,
                protectedCore: ProtectedCore? = nil,
                loadCountry: @escaping @Sendable () throws -> Data? = { nil }) {
        self.tunContext = tunGrant
        publishesDNS = lockDirectory != nil
        self.loadCountry = loadCountry
        process = CoreProcess(executable: executable, expectedSHA256: expectedSHA256, lockDirectory: lockDirectory,
                              managedLaunch: managedLaunch, protectedCore: protectedCore)
        checker = CoreChecker(executable: executable, expectedSHA256: expectedSHA256, protectedCore: protectedCore)
    }

    public func prepare(_ input: RuntimeConfiguration, profile: String, labels: [String:String],
                        reusing active: Active?) async throws -> Preparation<Candidate, Active> {
        do {
            guard input.target == (tunGrant.map(CompilationTarget.tun) ?? .localOnly) else {
                throw RuntimeFailure.scope
            }
            let previous = active?.candidate
            let canSelect = previous?.listeners == input.settings.proxy && previous?.kernel == input.settings.kernel.runtimeSettings
            let next = try Candidate(input, profile: profile, labels: labels,
                                     previous: canSelect ? previous?.output : nil) {
                if let current = active?.candidate.output.country { return current.data }
                return try loadCountry()
            }
            // Alias changes must retire the old DNS relay tag even when the YAML is identical.
            if let old = active, old.candidate.output.yaml == next.output.yaml,
               old.candidate.output.names.forward == next.output.names.forward,
               old.candidate.dnsNames == next.dnsNames,
               old.candidate.output.country?.digest == next.output.country?.digest {
                let verified = try await verify(next, old.controller, old.status.session, old.generation, previous: old)
                try Task.checkCancellation()
                if old.status.removedChoices == verified.status.removedChoices, old.candidate.kernel == next.kernel, old.candidate.listeners == next.listeners,
                   old.candidate.networkRevision == next.networkRevision,
                   old.candidate.output.revision.mode == next.output.revision.mode,
                   old.candidate.output.revision.sources == next.output.revision.sources,
                   old.candidate.output.revision.providers == next.output.revision.providers,
                   old.candidate.output.revision.library == next.output.revision.library,
                   old.candidate.output.revision.rules == next.output.revision.rules,
                   old.candidate.output.revision.services == next.output.revision.services,
                   old.candidate.profile == next.profile, old.candidate.labels == next.labels,
                   old.candidate.outletRegions == next.outletRegions {
                    return .verified(old)
                }
                return .verified(verified)
            }
            if next.output.selection == nil { try await validate(next.output) }
            try Task.checkCancellation()
            return .ready(next)
        } catch { throw RuntimeFailure.sanitized(error) }
    }

    private func validate(_ output: MihomoCompilation) async throws {
        let key = ValidationCache.Key(content: output.revision.contentDigest, country: output.country?.digest)
        if !validated.keys.withLock({ $0.contains(key) }) {
            let check = try await checker.check(output)
            guard check.valid else { throw check.failure(for: output) }
            validated.keys.withLock {
                if !$0.contains(key) {
                    if $0.count == 8 { $0.removeFirst() }
                    $0.append(key)
                }
            }
        }
    }

    public func install(_ next: Candidate, replacing old: Active?, restart: Bool) async throws -> Active {
        do {
            let api: MihomoController, session: UUID, generation: Int
            if !restart, let old, old.candidate.output.country?.digest == next.output.country?.digest,
               old.candidate.listeners == next.listeners, old.candidate.kernel == next.kernel {
                do {
                    if let selection = next.output.selection {
                        guard selection.base == old.candidate.output.revision.contentDigest else {
                            throw RuntimeFailure.mismatch
                        }
                        RuntimeTrace.current?.record("selectionRequested")
                        try await old.controller.select(group: selection.group, member: selection.member)
                    } else {
                        RuntimeTrace.current?.record("reloadRequested")
                        try await old.controller.reload(yaml: next.output.yaml)
                    }
                    api = old.controller
                    session = old.status.session
                    generation = old.generation + 1
                } catch ControllerError.rejected(409) {
                    // A refused selection now needs a full, validated launch.
                    if next.output.selection != nil {
                        do { try await validate(next.output) }
                        catch {
                            // No write took effect. Recheck the old runtime before retaining it.
                            throw ControllerError.rejected(409)
                        }
                    }
                    try Task.checkCancellation()
                    try await stopForReplacement()
                    api = try await process.start(yaml: next.output.yaml, tunGrant: tunGrant, country: next.output.country, timeout: next.output.startupTimeout)
                    session = tunGrant?.id ?? UUID()
                    generation = 1
                }
            } else {
                if next.output.selection != nil { try await validate(next.output) }
                if old != nil { try await stopForReplacement() }
                try Task.checkCancellation()
                api = try await process.start(yaml: next.output.yaml, tunGrant: tunGrant, country: next.output.country, timeout: next.output.startupTimeout)
                session = tunGrant?.id ?? UUID()
                generation = 1
            }
            RuntimeTrace.current?.record("verifyControllerAndListeners")
            let verified = try await verify(next, api, session, generation, previous: old,
                                            changedGroup: next.output.selection?.group)
            if let daily = await process.daily {
                // Core has retired the old graph and DNS pools. Republish
                // the policy for the verified graph before accepting it.
                guard let version = verified.dnsVersion, !version.isEmpty else { throw RuntimeFailure.mismatch }
                let routes = DNSRoutes(names: verified.candidate.dnsNames, version: version)
                try await api.installTUNDNS(daily.grant.id, settings: daily.settings, network: daily.network, routes: routes)
                try await verifyTUN(daily.grant.id)
            } else if let target = tunContext {
                guard let version = verified.dnsVersion, !version.isEmpty else { throw RuntimeFailure.mismatch }
                let routes = DNSRoutes(names: verified.candidate.dnsNames, version: version)
                var request = DNSRequest("start", config: target.settings, network: target.network, routes: routes)
                request.canary = "canary.example.org"
                let response = try await target.dns.send(request, tunGrant: target.grant)
                guard response.ok, response.port > 0, await process.isRunning else { throw RuntimeFailure.failed }
            }
            return verified
        } catch let rejection as CoreRejection {
            throw rejection
        } catch {
            switch error {
            case ControllerError.unavailable: RuntimeTrace.current?.record("controllerUnavailable")
            case ControllerError.invalidResponse: RuntimeTrace.current?.record("invalidResponse")
            case ControllerError.invalidRequest: RuntimeTrace.current?.record("invalidRequest")
            case ControllerError.descriptorLimit: RuntimeTrace.current?.record("descriptorLimit")
            case ControllerError.rejected(409): RuntimeTrace.current?.record("controllerRejected HTTP 409")
            case ControllerError.rejected(400): RuntimeTrace.current?.record("controllerRejected HTTP 400")
            case CoreProcessError.timeout: RuntimeTrace.current?.record("coreStartupTimeout")
            default: break
            }
            if let old, case ControllerError.rejected(let code) = error,
               [400, 409].contains(code),
               (try? await verify(old.candidate, old.controller, old.status.session, old.generation, previous: old)) != nil {
                if code == 400, next.output.selection != nil, !next.output.names.nativeGroups.isEmpty {
                    throw CoreRejection(.providerSelection)
                }
                throw CoreRejection(RuntimeFailure.invalid)
            }
            if let failure = error as? RuleLoadError { throw next.output.loadFailure(failure) }
            if let failure = error as? CoreProcessError { throw failure.failure }
            throw RuntimeFailure.sanitized(error)
        }
    }

    public func didActivate(_ state: Active) {
        guard publishesDNS else { return }
        DNSChannel.publish(state.candidate.dnsNames, version: state.dnsVersion, owner: dnsOwner)
    }

    public var isManaged: Bool { get async { await process.isManaged } }

    /// The managed Core opens its own interface under the service lease.
    /// Install DNS only after verifying the native system registration.
    public func attachTUN(_ grant: TUNGrant, settings: DNSSettings,
                          network: DNSNetwork, verifyNetwork: @escaping @MainActor @Sendable () throws -> Void) async throws {
        guard publishesDNS, tunGrant == nil, grant.scope == .dailyTUN, await process.isManaged else { throw RuntimeFailure.scope }
        var stage = TUNStartupFailure.snapshot
        do {
            let api = try await process.liveController()
            let routes = DNSChannel.snapshot()
            guard let version = routes.version, try await api.configs().dnsVersion == version else { throw stage }
            stage = .controller
            try await api.setTUN(grant.id, enabled: true)
            stage = .dnsStart
            try await verifyNetwork()
            try Task.checkCancellation()
            try await api.installTUNDNS(grant.id, settings: settings, network: network, routes: routes)
            stage = .verify
            try await verifyTUN(grant.id)
            try await process.record(.init(grant: grant, settings: settings, network: network), pid: api.pid)
        } catch is CancellationError {
            throw CancellationError()
        } catch let diagnostic as TUNProbeDiagnostic {
            throw diagnostic
        } catch let diagnostic as TUNRouteDiagnostic {
            throw diagnostic
        } catch let reason as TUNStartupFailure {
            throw reason
        } catch let issue as DNSIssue {
            throw issue
        } catch {
            throw stage
        }
    }

    private func verifyTUN(_ id: UUID) async throws {
        let config = try await process.liveController().configs()
        guard config.tun.enable, config.tun.session == id.uuidString else { throw RuntimeFailure.mismatch }
    }

    public func tunDNS(_ id: UUID, routes: DNSRoutes, operation: TUNDNSOperation, after: UInt64) async throws -> DNSResponse {
        guard await process.daily?.grant.id == id else { throw RuntimeFailure.unavailable }
        return try await process.liveController().tunDNS(id, routes: routes, operation: operation, after: after)
    }

    public func probeDNS(_ id: UUID?, routes: DNSRoutes, revision: UInt64,
                            query: DNSRequest, proxy: String?) async throws -> DNSResponse {
        guard await process.daily?.grant.id == id else { throw RuntimeFailure.unavailable }
        return try await process.liveController().probeDNS(id, routes: routes, revision: revision, query: query, proxy: proxy)
    }

    public func detachTUN(_ id: UUID) async {
        // Prefer the in-process close so local connections survive. The
        // service independently confirms detach, even after a lost reply.
        try? await process.liveController().setTUN(id, enabled: false)
        await process.forget(id)
    }

    public func stop() async {
        // Explicit shutdown and revocation must still stop the child.
        try? await beforeListenerStop?()
        await stopListeners()
        DNSChannel.withdraw(owner: dnsOwner)
    }

    // During a replacement the old tag is invalid on disk. Keep the mapping
    // until verification so a smart policy cannot treat this gap as standalone.
    private func stopForReplacement() async throws {
        do { try await beforeListenerStop?() }
        catch {
            guard await process.isRunning else { throw RuntimeFailure.unavailable }
            // No write took effect. RuntimeSession retains the active graph.
            throw CoreRejection(.releasePending)
        }
        await stopListeners()
    }

    private func stopListeners() async {
        await process.stop()
        await tunContext?.dns.stop()
    }

    public func restore(_ previous: Active, after failed: Candidate,
                        isCurrent: @Sendable () async -> Bool) async throws -> Active {
        let old = previous.candidate.output
        let current = failed.output.revision
        guard tunGrant == nil, previous.candidate.networkRevision == failed.networkRevision,
              previous.candidate.kernel.interfaceName == failed.kernel.interfaceName,
              old.revision.library == current.library, old.revision.rules == current.rules,
              old.revision.services == current.services,
              old.revision.sources.allSatisfy({ current.sources[$0.key] == $0.value }),
              old.revision.providers.allSatisfy({ current.providers[$0.key] == $0.value }) else {
            throw RuntimeFailure.failed
        }
        do {
            // Recheck the declaration and country snapshot outside the cache.
            // The new process loads external resources again and gets a fresh DNS tag.
            guard try await checker.check(old).valid, await isCurrent() else { throw RuntimeFailure.failed }
            try Task.checkCancellation()
            let api = try await process.start(yaml: previous.candidate.output.yaml, country: previous.candidate.output.country,
                                              preferManaged: previous.controller.managed, timeout: previous.candidate.output.startupTimeout)
            return try await verify(previous.candidate, api, UUID(), 1, previous: nil)
        } catch let failure as RuleLoadError {
            throw old.loadFailure(failure)
        } catch { throw RuntimeFailure.sanitized(error) }
    }

    private func verify(_ candidate: Candidate, _ api: MihomoController, _ session: UUID, _ generation: Int, previous: Active?,
                        changedGroup: String? = nil) async throws -> Active {
        let listener = candidate.listeners
        func port(_ item: ProxyPort) -> Int { item.enabled ? item.port : 0 }
        async let version = api.version()
        async let ruleReport = api.rules()
        let daily = await process.daily
        let expectedTUN = tunGrant?.id ?? daily?.grant.id
        let config = try await api.configs()
        let expectedUDP = listener.mixedPort.enabled || listener.socksPort.enabled
        guard (!publishesDNS || config.dnsVersion?.isEmpty == false),
              config.mode.lowercased() == "rule", config.allowLan == listener.allowLan,
              config.tun.enable == (expectedTUN != nil), (config.tun.session ?? "") == (expectedTUN?.uuidString ?? ""),
              config.bindAddress == (listener.allowLan ? "*" : "127.0.0.1"), config.generation == generation, config.udp == expectedUDP,
              config.port == port(listener.httpPort), config.socksPort == port(listener.socksPort),
              config.mixedPort == port(listener.mixedPort), try await version == CoreProcess.expectedVersion
        else { throw RuntimeFailure.mismatch }
        var accepted = candidate
        var removed = candidate.output.names.removedChoices
        if !candidate.pins.isEmpty || !candidate.output.names.nativeGroups.isEmpty {
            // Read defaults and the identities they replaced under the same lock.
            let report: MihomoController.Selections
            do { report = try await api.selections() }
            catch ControllerError.rejected(400) { throw RuntimeFailure.providerSelection }
            let resets = report.resets ?? [:]
            for (name, member) in candidate.pins {
                guard let actual = report.current[name] else { throw RuntimeFailure.mismatch }
                let reset = resets[name] == member
                if !reset && (actual == member || (member.hasPrefix("wl_pick_") && actual.hasPrefix(member + "."))) { continue }
                guard changedGroup != name, !candidate.requested.contains(name) else { throw RuntimeFailure.providerSelection }
                guard (actual.isEmpty || reset), candidate.output.names.nativeGroups.contains(name) else { throw RuntimeFailure.mismatch }
            }
            removed.merge(try accepted.output.retire(resets)) { _, new in new }
            accepted.requested.removeAll()
        }
        let rules = try await ruleReport
        guard rules.count == candidate.output.rules.count, rules.last?.proxy == candidate.fallback,
              rules.enumerated().allSatisfy({ $0.offset == $0.element.index }),
              await process.isRunning else { throw RuntimeFailure.mismatch }
        var status = RuntimeStatus(session: session, revision: UUID(), mode: candidate.output.revision.mode,
            listeners: listener, udp: config.udp, profile: candidate.profile, since: .now,
            sessionStarted: previous.flatMap { $0.status.session == session ? $0.status.sessionStarted : nil } ?? .now)
        status.removedChoices = removed
        let termination = tunGrant == nil ? nil : await process.termination
        guard tunGrant == nil || termination != nil else { throw RuntimeFailure.mismatch }
        var mixedCounters = Set<Int>()
        if let previous, previous.status.session == session,
           previous.generation == generation || candidate.output.selection != nil {
            // Changing back to the original ID cannot undo hits during the intervening revision.
            mixedCounters = previous.mixedCounters
            let old = previous.candidate.output.rules
            for (index, origin) in candidate.output.rules.enumerated() {
                switch origin {
                case .personal, .otherTraffic:
                    if !old.indices.contains(index) || origin != old[index] { mixedCounters.insert(index) }
                default: continue
                }
            }
        }
        return Active(candidate: accepted, controller: api, status: status,
                      grantTermination: termination, generation: generation,
                      dnsVersion: config.dnsVersion, rules: Dictionary(grouping: rules, by: \.payload),
                      mixedCounters: mixedCounters)
    }

    /// Only the explicitly selected, independent source nodes are compiled.
    public func dnsMeasurement(_ input: RuntimeConfiguration) async throws -> DNSMeasurement {
        guard input.target == .localOnly, input.configuration.mode == .direct,
              input.configuration.personal.isEmpty, input.settings.proxy.credentialID == nil else {
            throw RuntimeFailure.invalid
        }
        let output = try MihomoCompiler.compile(input)
        let controller = try await process.start(yaml: output.yaml, delayOnly: true, measureDNS: true, timeout: output.startupTimeout)
        do {
            let state = try await controller.configs()
            guard state.port == 0, state.mixedPort == 0, state.socksPort == 0, !state.tun.enable else {
                throw RuntimeFailure.mismatch
            }
            let directory = URL(fileURLWithPath: controller.socketPath).deletingLastPathComponent().path
            guard let version = state.dnsVersion, !version.isEmpty else { throw RuntimeFailure.mismatch }
            return DNSMeasurement(routes: output.names.forward, directory: directory, version: version,
                                  protectedCore: process.protectedCore, close: { [process] in await process.stop() })
        } catch {
            await process.stop()
            throw RuntimeFailure.sanitized(error)
        }
    }

    static func measurementPlan(_ input: RuntimeConfiguration) throws -> MihomoCompilation {
        guard input.target == .localOnly, input.configuration.mode == .direct,
              input.configuration.personal.isEmpty, input.settings.proxy.credentialID == nil else {
            throw RuntimeFailure.invalid
        }
        return try MihomoCompiler.compile(input, measurement: true)
    }

    /// Only used when the main session is stopped.
    public func measurement(_ input: RuntimeConfiguration, aliases: [String: String]) async throws -> NodeMeasurement {
        let output = try Self.measurementPlan(input)
        let controller = try await process.start(yaml: output.yaml, delayOnly: true, timeout: output.startupTimeout)
        do {
            let state = try await controller.configs()
            guard state.port == 0, state.mixedPort == 0, state.socksPort == 0, !state.tun.enable else {
                throw RuntimeFailure.mismatch
            }
            return try Self.batch(controller, generation: state.generation, names: output.names, aliases: aliases,
                                  test: input.settings.kernel.speedTest, service: { [names = output.names, generation = state.generation] id, target in
                guard let name = names.forward[aliases[id] ?? id], name.hasPrefix("wl_"),
                      target.outlet.isEmpty, ServiceSelection.host(target) != nil else { throw RuntimeFailure.invalid }
                let report = try await Self.probe {
                    try await controller.compare(.init(address: target.address, method: target.method, proxy: name,
                        timeout: target.timeout, generation: generation, follow: target.follow))
                }
                return Self.serviceResult(report, target: target, outlet: .unknown, rule: nil)
            }, close: { [process] in await process.stop() })
        } catch {
            await process.stop()
            throw RuntimeFailure.sanitized(error)
        }
    }

    public func measurement(extra: RuntimeConfiguration?, aliases: [String: String], test: KernelSettings.SpeedTest,
                            in live: Active) async throws -> NodeMeasurement {
        let adapters = try extra.map { try MeasurementAdapters(Self.measurementPlan($0), live: live.candidate.output.names) }
        return try Self.batch(live.controller, generation: live.generation, names: live.candidate.output.names,
                              aliases: aliases, test: test, extra: adapters)
    }

    public func latencyMilliseconds(for node: ProxyNode, in live: Active) async throws -> Int? {
        let batch = try await measurement(extra: nil, aliases: [:], test: live.candidate.kernel.speedTest, in: live)
        return try await batch.latency(node)
    }

    private static func batch(_ controller: MihomoController, generation: Int, names: RuntimeNames,
                              aliases: [String: String], test: KernelSettings.SpeedTest,
                              extra: MeasurementAdapters? = nil, service: NodeMeasurement.ServiceCheck? = nil,
                              close: @escaping @Sendable () async -> Void = {}) throws -> NodeMeasurement {
        guard (1...60).contains(test.timeout), let url = URL(string: test.effectiveURL) else { throw RuntimeFailure.invalid }
        @Sendable func latency(_ node: ProxyNode, _ target: URL) async throws -> Int? {
            let id = aliases[node.id] ?? node.id
            let installed = names.forward[id]
            guard let name = installed ?? extra?.names.forward[id], name.hasPrefix("wl_") else { throw RuntimeFailure.unavailable }
            let adapters = installed == nil ? try extra?.path(name) : nil
            return try await probe {
                do {
                    return try await controller.delay(name: name, url: target, generation: generation,
                                                      timeout: test.timeout * 1000, adapters: adapters)
                } catch ControllerError.rejected(504) { return nil }
            }
        }
        return NodeMeasurement(latency: { try await latency($0, url) }, connection: { endpoint in
            try await probe {
                try await controller.connection(endpoint, generation: generation, timeout: test.timeout)
            }
        }, custom: { node, address in
            guard ServiceTarget("测速", address).valid, let target = URL(string: address) else { throw RuntimeFailure.invalid }
            return try await latency(node, target)
        }, chain: { node, address, kind in
            let id = aliases[node.id] ?? node.id
            let isolated = names.forward[id] == nil ? extra : nil
            guard let target = URL(string: address) else { throw RuntimeFailure.invalid }
            return try await (isolated?.names ?? names).measureChain(id, address: address) { path in
                let adapters = try isolated?.path(path)
                return try await probe {
                    if kind == .hops {
                        let report = try await controller.check(.init(address: address, method: "HEAD", proxy: path,
                            timeout: test.timeout, generation: generation, follow: false, adapters: adapters), measurement: true)
                        return ChainMeasurement(relayMS: report.relayMS, exitMS: report.exitMS,
                            responseMS: report.failure.isEmpty && report.code > 0 ? report.milliseconds : nil,
                            timedOut: report.failure == "timeout")
                    }
                    do {
                        let ms = try await controller.delay(name: path, url: target, generation: generation,
                                                            timeout: test.timeout * 1000, adapters: adapters)
                        return ChainMeasurement(relayMS: nil, exitMS: nil, responseMS: ms)
                    } catch ControllerError.rejected(502) {
                        // Failure of one path must not suppress the other relays.
                        return ChainMeasurement(relayMS: nil, exitMS: nil, responseMS: nil)
                    } catch ControllerError.rejected(504) {
                        return ChainMeasurement(relayMS: nil, exitMS: nil, responseMS: nil, timedOut: true)
                    }
                }
            }
        }, service: service, close: close)
    }

    private static func probe<T>(_ request: () async throws -> T) async throws -> T {
        do { return try await request() }
        // These controller rejections precede the actual request through the proxy.
        catch ControllerError.invalidRequest, ControllerError.rejected(400), ControllerError.rejected(403) {
            throw RuntimeFailure.invalid
        } catch ControllerError.descriptorLimit, ControllerError.rejected(404), ControllerError.rejected(503) {
            throw RuntimeFailure.unavailable
        } catch { throw RuntimeFailure.sanitized(error) }
    }

    public func exitLookup(_ query: ExitQuery, in live: Active) async throws -> ExitReply {
        guard let url = query.url else { throw RuntimeFailure.unavailable }
        let report = try await live.controller.check(.init(address: url.absoluteString, method: "GET", proxy: "",
            timeout: 8, generation: live.generation, follow: false, exitLookup: true))
        guard report.code == 200, let data = report.body else { throw RuntimeFailure.unavailable }
        let names = live.candidate.output.names
        let chain = (report.chain ?? []).reversed().compactMap { item in
            item == "DIRECT" ? "直连" : names.reverse[item]?.compactMap { live.candidate.labels[$0] }.first
        }
        return ExitReply(data, route: chain.isEmpty ? nil : chain.joined(separator: " → "))
    }

    public func checkService(_ target: ServiceTarget, in live: Active) async throws -> ServiceResult {
        let names = live.candidate.output.names
        let proxy: String
        if target.outlet.isEmpty { proxy = "" }
        else if let value = names.forward[target.outlet],
                value == "DIRECT" || live.candidate.labels[target.outlet] != nil { proxy = value }
        else { return ServiceResult(.unavailable) }
        let report: MihomoController.Report
        do {
            report = try await live.controller.check(.init(address: target.address, method: target.method,
                proxy: proxy, timeout: target.timeout, generation: live.generation, follow: target.follow))
        } catch ControllerError.descriptorLimit {
            return ServiceResult(.localResource)
        }
        let outlet = live.candidate.connectionExit([report.exit], known: true)
        return Self.serviceResult(report, target: target, outlet: outlet, rule: Self.checkedRule(report.rule, report.payload, report.chain, live))
    }

    static func serviceResult(_ report: MihomoController.Report, target: ServiceTarget,
                              outlet: Connection.Exit, rule: String?) -> ServiceResult {
        let state: ServiceResult.State = switch report.failure {
        case "timeout": .timeout
        case "tls": .tls
        case "redirect": .redirect
        case "": ServiceResult.classify(code: report.code, expected: target.expected)
        default: .connection
        }
        return ServiceResult(state, milliseconds: report.milliseconds, code: report.code,
                             outlet: outlet, rule: rule, samples: report.samples ?? [])
    }

    static func checkedRule(_ rule: String, _ payload: String, _ chain: [String]?, _ live: Active) -> String? {
        guard !rule.isEmpty else { return nil }
        let matches = matchingRules(live, type: rule, payload: payload, chain: chain ?? [])
        guard matches.count == 1, let index = matches.first?.index else { return rule }
        switch live.candidate.output.rules[index] {
        case .personal(let id), .otherTraffic(let id), .personalProtection(let id):
            let name = live.candidate.personalNames[id] ?? ""
            return name.isEmpty ? String(localized: "分流规则") : String(localized: "分流规则 · ", table: "Runtime") + name
        case .configuration, .configurationProtection: return String(localized: "配置规则 · ", table: "Runtime") + rule
        case .fallback, .fallbackProtection: return String(localized: "默认分流", table: "Runtime")
        default: return rule
        }
    }

    private static func matchingRules(_ live: Active, type: String, payload: String, chain: [String],
                                      specialRules: String? = nil) -> [MihomoController.Rule] {
        // /rules indexes the main table only. An empty specialRules selects that table
        // even when the configuration also declares named sub-rules.
        // Inner adapters can be targets of different rules with identical payloads.
        guard specialRules != "wl_other", live.candidate.output.subrules.isEmpty || specialRules == "", let outer = chain.last else { return [] }
        return (live.rules[payload] ?? []).filter { $0.type == type && $0.proxy == outer }
    }

    public func close(_ id: UUID, in live: Active) async throws {
        do { try await live.controller.close(id: id) }
        catch { throw RuntimeFailure.sanitized(error) }
    }

    public func ruleStatistics(in live: Active) async throws -> [UUID: RuleHits] {
        try await readRuleCounters(live) { index, extra in
            live.mixedCounters.contains(index) ? nil : extra.reading
        }
    }

    public func ruleHits(in live: Active) async throws -> [UUID: UInt64] {
        // Verification compares two samples from the same revision, independent of earlier hits.
        try await readRuleCounters(live) { _, extra in extra.hitCount }
    }

    private func readRuleCounters<Value>(_ live: Active,
                                         value: (Int, MihomoController.Rule.Extra) -> Value?) async throws -> [UUID: Value] {
        let rows = try await live.controller.rules()
        let origins = live.candidate.output.rules
        guard rows.count == origins.count, try await live.controller.configs().generation == live.generation else {
            throw RuntimeFailure.mismatch
        }
        var hits = [UUID: Value]()
        for (index, row) in rows.enumerated() {
            guard row.index == index else { throw RuntimeFailure.mismatch }
            // A protection rule has the same owner, but does not use its configured outlet.
            switch origins[index] {
            case .personal(let id), .otherTraffic(let id):
                if let extra = row.extra { hits[id] = value(index, extra) }
            default: break
            }
        }
        return hits
    }

    public func resetTraffic(_ token: UUID?, in live: Active) async throws {
        try await live.controller.resetTraffic(token)
    }

    public func closedTraffic(_ token: UUID, after cursor: UInt64, in live: Active) async throws -> ClosedTraffic {
        let batch = try await live.controller.closedTraffic(token, after: cursor)
        // A closed socket may already have a different owner.
        let processes = ConnectionProcesses()
        let sources = ConnectionSources()
        return try ClosedTraffic(cursor: batch.cursor, rows: batch.rows.map { item in
            guard let ended = item.ended.flatMap(Self.connectionStart) else { throw RuntimeFailure.communication }
            let flow = CoreObservation(id: item.id, uploaded: Int(item.upload), downloaded: Int(item.download)) {
                Self.observe(item, live, date: ended, processes: processes, sources: sources)
            }
            return (flow, ended)
        })
    }

    public func snapshot(_ live: Active, eventsAfter eventID: UInt64) async throws -> CoreSnapshot {
        do {
            guard await process.isRunning else { throw RuntimeFailure.unavailable }
            // Only transport failure of the existing control read is evidence
            // of an unresponsive Core. Telemetry errors stay observational.
            let config: MihomoController.Config
            do { config = try await live.controller.configs() }
            catch ControllerError.unavailable { throw RuntimeFailure.controllerUnavailable }
            guard config.generation == live.generation else { throw RuntimeFailure.mismatch }
            let snapshot = try await live.controller.connections()
            let events = try await live.controller.events(after: eventID)
            let date = Date()
            let processes = ConnectionProcesses()
            let sources = ConnectionSources()
            let rows = snapshot.connections.map { item in
                CoreObservation(id: item.id, uploaded: Int(item.upload), downloaded: Int(item.download)) {
                    Self.observe(item, live, date: date, processes: processes, sources: sources)
                }
            }
            var result = CoreSnapshot(rows: rows, events: events.compactMap { event in
                if let dial = event.dial, let at = Self.connectionStart(dial.at) {
                    let meta = dial.metadata
                    let candidate = live.candidate
                    let source = sources.resolve(meta, listeners: candidate.listeners)
                    let process = source.kind == .local ? processes.resolve(meta, mode: candidate.kernel.processMode) : nil
                    let label = process?.label ?? source.ip ?? String(localized: "来源未知", table: "Connections")
                    let host = meta.host.isEmpty ? meta.destinationIP : meta.host
                    let target = (host.contains(":") ? "[\(host)]" : host) + ":" + meta.destinationPort
                    let labels = (candidate.output.names.reverse[dial.outlet] ?? []).compactMap { candidate.labels[$0] }
                    let outlet = dial.outlet == "DIRECT" ? String(localized: "直连") : Set(labels).count == 1 ? labels.first : nil
                    let issue = DialIssue(id: event.id, date: at, source: label, target: target,
                                          outlet: at >= live.status.since ? outlet : nil, attempts: dial.attempts,
                                          reason: .init(rawValue: dial.failure) ?? .failed, retried: dial.retried,
                                          process: process, isLAN: source.kind == .lan)
                    return CoreEvent(id: event.id, kind: .dial(issue))
                }
                return Self.event(event) ?? live.candidate.output.ruleEvent(event)
            },
                                upload: snapshot.uploadTotal, download: snapshot.downloadTotal)
            result.removedChoices = (config.resets ?? [:]).filter { live.candidate.pins[$0.key] == $0.value }
            return result
        } catch { throw RuntimeFailure.sanitized(error) }
    }

    static func event(_ item: MihomoController.Event) -> CoreEvent? {
        let kind: CoreEvent.Kind
        switch item.code {
        case "listeners_ready": kind = .listenersReady
        case "reload": kind = .configurationReloaded
        case "selected": kind = .selectionChanged
        case "close": kind = .connectionClosed
        case "debug": kind = .debug
        case "info": kind = .info
        case "warning": kind = .warning
        case "error": kind = .error
        default: return nil
        }
        return CoreEvent(id: item.id, kind: kind, message: item.message)
    }

    static func connectionStart(_ stamp: String) -> Date? {
        // Go emits RFC 3339 with optional fractional seconds. On macOS 15
        // .iso8601.time(...) selects just the time and drops the date fields.
        try? Date.ISO8601FormatStyle(includingFractionalSeconds: stamp.contains(".")).parse(stamp)
    }

    static func observe(_ item: MihomoController.Connection, _ live: Active, date: Date,
                        processes: ConnectionProcesses, sources: ConnectionSources = .init()) -> Connection {
        let meta = item.metadata
        let start = connectionStart(item.start)
        let c = live.candidate
        // The first poll can see old flows. Only resolve against a version known to
        // predate the flow. Never reinterpret an observed ID on a later refresh.
        let known = start.map { $0 >= live.status.since } == true
        let chain = item.chains ?? []
        let internalFlow = meta.type == "Inner"
        let paths = known ? c.relayPaths(item) : []
        let matches = known && !item.rule.isEmpty ? matchingRules(live, type: item.rule, payload: item.rulePayload,
                                                                 chain: chain, specialRules: meta.specialRules) : []
        var origin = Connection.Origin.unknown
        var ruleID: UUID?
        // A native rematch reports the final rule and chain. Only the paired
        // metadata from this generation identifies the original personal rule.
        if known, meta.specialRules == "wl_other", let marker = meta.rematchName,
           let index = Int(marker.dropFirst("wl_follow_".count)), marker == "wl_follow_\(index)",
           c.output.rules.indices.contains(index), case .otherTraffic(let id) = c.output.rules[index] {
            origin = .personal
            ruleID = id
        } else if matches.count == 1, let index = matches.first?.index {
            switch c.output.rules[index] {
            case .personal(let id), .otherTraffic(let id), .personalProtection(let id): origin = .personal; ruleID = id
            case .configuration, .configurationProtection: origin = .configuration
            case .fallback, .fallbackProtection: origin = .fallback
            case .tunPreference: origin = .preference
            case .subRule: break
            }
        } else if matches.count > 1, matches.allSatisfy({ match in
            switch c.output.rules[match.index] {
            case .configuration, .configurationProtection: true
            default: false
            }
        }) {
            origin = .configuration
        }
        var rule = item.rule
        if let ruleID {
            let name = c.personalNames[ruleID] ?? ""
            rule = name.isEmpty ? String(localized: "分流规则") : name
        } else if rule.isEmpty {
            if internalFlow { origin = .kernel }
            rule = internalFlow ? (paths.isEmpty ? String(localized: "内部连接", table: "Connections") : String(localized: "代理链中转", table: "Connections")) : String(localized: "未知")
        }
        let exit = c.connectionExit(chain, known: known)
        let source = sources.resolve(meta, listeners: c.listeners)
        var row = Connection(id: item.id, session: live.status.sessionStarted, started: start ?? date,
            process: source.kind == .lan ? .init() : processes.resolve(meta, mode: c.kernel.processMode),
            host: meta.host.isEmpty ? nil : meta.host, ip: meta.destinationIP.isEmpty ? nil : meta.destinationIP,
            port: Int(meta.destinationPort) ?? 0, transport: meta.network.uppercased(), inbound: meta.type,
            capture: internalFlow ? "内核内部" : source.kind == .lan ? "局域网共享" : meta.type == "Tun" ? "TUN" : "仅本地代理",
            domainSource: nil, origin: origin,
            rule: rule, ruleID: ruleID, ruleDetail: c.ruleDetail(item, known: known),
            exit: exit, revision: known ? live.status.revision : UUID(), profile: known ? live.status.profile : "",
            relayPaths: paths, source: source)
        row.sniffHost = meta.sniffHost.isEmpty ? nil : meta.sniffHost
        if known, let outer = RuntimeNames.outlet(in: chain) { row.outletIDs = c.output.names.reverse[outer] ?? [] }
        if let match = matches.first, matches.count == 1, case .personalProtection = c.output.rules[match.index] {
            row.protection = true
        }
        for match in matches where matches.count > 1 {
            switch c.output.rules[match.index] {
            case .personal(let id), .otherTraffic(let id), .personalProtection(let id): row.candidateRuleIDs.insert(id)
            default: break
            }
        }
        if matches.count > 1 { row.candidates = matches.prefix(32).map { String(localized: "运行规则 #\($0.index + 1)", table: "Connections") } }
        return row
    }
}
