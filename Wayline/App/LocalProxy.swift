import Foundation
import Observation
import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI
import WaylineSystemProxy
import WaylineBridgeMihomo

@MainActor @Observable
final class LocalProxy {
    let capture: SystemCapture?
    let engine: any RuntimeService
    private var tunBridge: MihomoBridge?
    private weak var dns: DNSModel?
    private var tunID: UUID?
    private var tunNetwork: DNSNetwork?
    private var tunDNSRegistration: String?
    private var tunInvalidation: TUNStartupFailure?
    private var tunIPv6 = false
    private var tunHeartbeat: Task<Void, Never>?
    private var retiringTUN: Task<Void, Never>?
    var usingTUN: Bool { tunID != nil }
    var switchingDNS: Bool { dns?.busy == true }
    var releasingTUN: Bool { retiringTUN != nil }
    // The heartbeat starts only after activation, both verifications and the final network check.
    var verifiedTUNNetwork: DNSNetwork? { tunHeartbeat == nil ? nil : tunNetwork }

    private weak var model: OverviewModel?
    private let sources: SubscriptionStore
    private let logs: LogJournal
    private(set) var managed = false
    private(set) var status: RuntimeStatus? {
        didSet {
            if status == nil { managed = false }
            if oldValue?.session != status?.session {
                model?.providerGroups.removeAll()
                recentIssues.removeAll()
                frozenIssues = paused ? [] : nil
            }
            if oldValue?.revision != status?.revision { model?.exitIP.invalidatePath() }
            if let status { model?.checks.applied(status.revision) }
        }
    }
    private(set) var message: String?
    // Unlike message, this is scoped to the latest configuration update. Connection
    // errors and capture warnings aren't evidence of a failed rule install.
    private(set) var configurationFailure: String?
    private(set) var applying = false
    @ObservationIgnored weak var traffic: TrafficMonitor?
    private var recentIssues = [DialIssue]()
    private var frozenIssues: [DialIssue]?
    var dialIssues: [DialIssue] { frozenIssues ?? recentIssues }
    var paused = false {
        didSet {
            if paused != oldValue { frozenIssues = paused ? recentIssues : nil }
        }
    }
    @ObservationIgnored weak var verification: VerificationRun?

    var verifiedRevision: UUID? {
        guard let model, measurementReady, !model.power.stopping,
              model.isCurrent(model.generation, store: sources), model.effective != nil else { return nil }
        return status?.revision
    }
    @ObservationIgnored private var update: Task<Void, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var revocation: Task<Void, Never>?
    private var appliedGeneration: UUID?
    private var updateGeneration: UUID?
    private var token = UUID()
    private var tearingDown = false
    private(set) var totals: (down: Int64, up: Int64) = (0, 0)
    private var baseline: (down: Int64, up: Int64) = (0, 0)
    private(set) var outlets: [String:String] = [:]
    private(set) var chainHops: [String:[String]] = [:]
    private(set) var outletRegions: [String: ServerRegion] = [:]

    func resetTraffic() {
        rates.removeAll()
        baseline = (baseline.down + totals.down, baseline.up + totals.up)
        totals = (0, 0)
    }

    private var rates = [Int: (down: Double, up: Double)]()

    init(_ engine: any RuntimeService, _ model: OverviewModel, _ sources: SubscriptionStore, _ logs: LogJournal, capture: SystemCapture? = nil) {
        self.capture = capture
        self.engine = engine
        self.model = model
        self.sources = sources
        self.logs = logs
        model.power.connectLocal { [weak self] in
            guard let self else { throw CancellationError() }
            try await start()
        } stop: { [weak self] in
            guard let self else { return }
            let failure = self.model?.power.stopping == true ? nil : message
            await stop()
            message = failure
        }
        if let capture {
            capture.connect(model, logs: logs)
            model.power.acquire = { [weak self, weak model] in
                guard let self, let model, !tearingDown, let status,
                      status.listeners.lanCredentialID == model.settings.runtimeSettings.proxy.lanCredentialID,
                      await engine.status?.revision == status.revision else {
                    throw RuntimeFailure.unavailable
                }
                try await capture.start(status.listeners)
            }
            model.power.release = { await capture.stopProxy() }
            model.power.releaseTUN = { [weak self] in await self?.detachTUN() }
        }
        model.settings.listenerAccessRevoked = { [weak self] in self?.revokeListenerAccess() }
        observePower(model)
        model.power.restartLocal = { [weak self] in self?.schedule(restart: true) }
        model.connections.requestClose = { [weak self] ids in
            Task {
                do { try await self?.engine.close(ids) }
                catch { self?.message = String(localized: "断开连接失败，请刷新后重试。", table: "Runtime") }
            }
        }
    }

    func connectTUN(_ bridge: MihomoBridge, dns: DNSModel) {
        tunBridge = bridge
        guard capture != nil else { return }
        self.dns = dns
        model?.power.launchTUN = { [weak self] in
            guard let self else { throw CancellationError() }
            do {
                if status == nil { try await start() }
                guard !tearingDown, !applying || model?.power.usingTUN == true, status != nil,
                      appliedGeneration == model?.generation else { throw RuntimeFailure.unavailable }
                try await attachTUN()
                message = nil
            } catch {
                if !Task.isCancelled {
                    message = (error is HelperFailure || error is SystemCapture.PendingCleanup) && capture?.warning != nil ? nil : reason(error)
                    if status != nil, let model {
                        logs.append("TUN 接管失败", .capture, source: .core, level: .error, report: "tunActivationFailed",
                                    code: Self.failureCode(error), state: diagnosticState(model), preferences: model.settings.settings.advanced)
                    }
                }
                throw error
            }
        }
    }

    private func verifyRemount(_ network: DNSNetwork) throws {
        guard let model, model.power.usingTUN, !model.settings.settings.systemProxy.reapplyOnChange else { return }
        guard let tunNetwork, network.sameUpstream(as: tunNetwork) else { throw TUNStartupFailure.network }
    }

    private func attachTUN() async throws {
        guard let tunBridge, let dns, let capture, let model, tunID == nil else { throw HelperFailure.tunRecovery }
        guard !capture.uncertain else { throw SystemCapture.PendingCleanup() }
        let alreadyManaged = await tunBridge.isManaged
        if !alreadyManaged { _ = try dns.tunSnapshot() }
        if !alreadyManaged || dns.running {
            try await capture.requireManagedService()
        }
        if !alreadyManaged {
            // The user may have just completed first authorization. Only
            // this transition needs to replace an already-running local Core.
            guard !model.power.usingTUN, !applying, !tearingDown else { throw RuntimeFailure.unavailable }
            applying = true
            defer { applying = false }
            do {
                try await apply(restart: true, generation: model.generation)
            } catch {
                // RuntimeSession can restore the previous unprivileged Core
                // if first-time promotion fails after suspending the listener.
                if !tearingDown, !model.power.stopping, let previous = await engine.status {
                    managed = await tunBridge.isManaged
                    status = previous
                    if model.power.usingSystem { await capture.reconcile(previous.listeners, rollback: true) }
                }
                throw error
            }
            guard await tunBridge.isManaged else { throw HelperFailure.unavailable }
        }
        try Task.checkCancellation()
        guard !tearingDown, !model.power.stopping, appliedGeneration == model.generation else { throw CancellationError() }
        let (settings, network) = try await dns.prepareForTUN()
        try Task.checkCancellation()
        guard !tearingDown, !model.power.stopping, appliedGeneration == model.generation else { throw CancellationError() }
        try verifyRemount(network)
        let grant = TUNGrant(id: UUID(), scope: .dailyTUN)
        tunID = grant.id
        tunNetwork = network
        tunIPv6 = model.settings.settings.kernel.ipv6
        // Results from before the route change cannot describe the new path.
        automaticTest?.cancel()
        model.nodes.cancelMeasurement()
        do {
            try await capture.prepareTUN(grant.id)
            try Task.checkCancellation()
            try await tunBridge.attachTUN(grant, settings: settings, network: network) { [self] in
                guard tunID == grant.id, retiringTUN == nil, !tearingDown else { throw CancellationError() }
                try verifyTUNNetwork()
            }
            try await capture.verifyTUN(grant.id)
            try Task.checkCancellation()
            guard tunID == grant.id, !tearingDown else { throw CancellationError() }
            try verifyTUNNetwork()
            tunHeartbeat = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard let self, self.tunID == grant.id else { return }
                    do {
                        try self.verifyTUNNetwork()
                        try await capture.verifyTUN(grant.id)
                    } catch {
                        guard !Task.isCancelled, self.tunID == grant.id else { return }
                        await self.interruptTUN(error)
                        return
                    }
                }
            }
            dns.observeTUNDNS(probe: { [weak self] paths, revision, query, proxy in
                guard let self else { throw CancellationError() }
                try await self.verifyTUNNetwork()
                let result = try await tunBridge.probeDNS(grant.id, routes: paths, revision: revision, query: query, proxy: proxy)
                try await self.verifyTUNNetwork()
                return result
            }) { paths, operation, cursor in
                try await tunBridge.tunDNS(grant.id, routes: paths, operation: operation, after: cursor)
            }
        } catch {
            throw await rollbackTUNStartup(grant.id, error: error)
        }
    }

    private func rollbackTUNStartup(_ id: UUID, error: Error) async -> Error {
        // Preserve a network change before detach clears the snapshot.
        // An upstream notification cannot downgrade an explicit authorization
        // or route failure into a retryable network change.
        let failure = tunID == id ? (error as? TUNStartupFailure) ??
            (error is HelperFailure || error is TUNRouteDiagnostic ? nil : tunInvalidation) : nil
        let retrying = model?.power.usingTUN == true && failure == .network &&
            model?.settings.settings.systemProxy.reapplyOnChange == true
        if !retrying && (error is HelperFailure || error is TUNRouteDiagnostic || error is DNSIssue ||
            failure.map({ [.network, .verify, .conflict, .leaseLost, .identity, .exitChanged, .guardExit].contains($0) }) == true) {
            dns?.finishTUN(resume: false)
        }
        await detachTUN()
        if let failure, !(error is CancellationError) { return failure }
        return error
    }

    func tunDNSChanged() async {
        // Before pinning, activation always reads a fresh snapshot. After
        // pinning, the Core may already be resolving while the Helper is renewing.
        guard let tunID, tunDNSRegistration != nil, tunInvalidation == nil, retiringTUN == nil else { return }
        do { try verifyTUNNetwork() }
        catch {
            if tunHeartbeat != nil {
                await interruptTUN(error)
            } else {
                tunInvalidation = error as? TUNStartupFailure ?? .verify
                await tunBridge?.detachTUN(tunID)
            }
        }
    }

    private func interruptTUN(_ error: Error) async {
        guard let model, retiringTUN == nil else { return }
        let wait = Self.tunWait(after: error, previous: nil, reapply: model.settings.settings.systemProxy.reapplyOnChange)
        if let wait { model.power.waitForTUN(wait) }
        await detachTUN()
        guard !tearingDown, model.power.usingTUN else { return }
        if wait != nil { return }
        model.power.lostTUN()
        message = String(localized: "TUN 已中断，请检查网络和系统服务后重新开启。", table: "Runtime")
        model.installation?.notifyFailure()
    }

    private func detachTUN() async {
        if let retiringTUN { await retiringTUN.value; return }
        guard let id = tunID else {
            await capture?.endTUN()
            return
        }
        dns?.stopTUNStatistics()
        tunHeartbeat?.cancel()
        tunHeartbeat = nil
        // Cancellation of an in-flight activation must not cancel shutdown.
        // Keep standalone DNS disabled until all session sockets are gone.
        let retirement = Task { [tunBridge, capture, tearingDown] in
            // Only a warm detach needs the controller to preserve local connections.
            // A full stop revokes through the Helper even when the Core is hung.
            if !tearingDown { await tunBridge?.detachTUN(id) }
            await capture?.endTUN()
        }
        retiringTUN = retirement
        await retirement.value
        retiringTUN = nil
        // A controlled Core restart retains the original upstream until reattachment.
        if model?.power.usingTUN != true { tunNetwork = nil }
        tunDNSRegistration = nil
        tunInvalidation = nil
        tunID = nil
    }

    private func observePower(_ model: OverviewModel) {
        let ready = withObservationTracking {
            let phase = model.power.phase
            return !model.power.stopping && !model.power.addingCapture && (phase == .localOnly || phase == .running)
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                if let self, let model { self.observePower(model) }
            }
        }
        // A config can finish composing while a warm takeover/release is busy.
        if ready, status != nil, model.effective != nil || model.compositionIssue != nil {
            schedule(generation: model.generation)
        }
    }

    // The display can refresh before this second's controller response arrives.
    private static let maxMissingTicks = 2

    func latestRate(at tick: Int) -> (down: Double, up: Double) {
        chartRate(at: tick, through: tick).rate
    }

    enum SampleKind { case measured, estimated, missing }

    func chartRate(at tick: Int, through end: Int) -> (rate: (down: Double, up: Double), kind: SampleKind) {
        if let sample = rates[tick] { return (sample, .measured) }
        for left in stride(from: tick - 1, through: max(0, tick - Self.maxMissingTicks), by: -1) {
            guard let before = rates[left] else { continue }
            // Only interpolate within a short gap bounded by two real samples.
            let limit = left + Self.maxMissingTicks
            for right in stride(from: tick + 1, through: min(end, limit + 1), by: 1) {
                guard let after = rates[right] else { continue }
                let fraction = Double(tick - left) / Double(right - left)
                return ((before.down + (after.down - before.down) * fraction,
                        before.up + (after.up - before.up) * fraction), .estimated)
            }
            return end <= limit ? (before, .estimated) : ((0, 0), .missing)
        }
        return ((0, 0), .missing)
    }

    func rate(_ tick: Int) -> (down: Double, up: Double) { rates[tick] ?? (0, 0) }

    var measurementReady: Bool {
        !tearingDown && !applying && (status == nil || appliedGeneration == model?.generation)
    }

    func measurement(_ nodes: [ProxyNode], test: KernelSettings.SpeedTest?, drafts: [PersonalLibrary.Chain] = [],
                     make: @Sendable (RuntimeConfiguration, [String: String]) async throws -> NodeMeasurement) async throws -> NodeMeasurement {
        // A rejected update can leave an older graph serving the same IDs.
        guard let model, measurementReady, !model.power.stopping else { throw RuntimeFailure.unavailable }
        let revision = status?.revision
        let speed = test ?? model.settings.settings.kernel.speedTest
        let aliases = Dictionary(uniqueKeysWithValues: nodes.compactMap { node -> (String, String)? in
            guard let key = model.globalID(for: .node(node)), key != node.id else { return nil }
            return (node.id, key)
        })
        let ids = Set(nodes.map { aliases[$0.id] ?? $0.id })
        guard let revision else {
            guard !usingTUN else { throw RuntimeFailure.unavailable }
            let input = try await measurementInput(ids, test: test, drafts: drafts)
            guard status == nil, measurementReady, !model.power.stopping else { throw CancellationError() }
            return try await make(input, aliases)
        }

        let missing = ids.subtracting(outlets.keys)
        if !missing.isEmpty {
            do {
                let input = try await measurementInput(missing, test: test, usingTUN: usingTUN, drafts: drafts)
                return try await engine.measurement(extra: input, aliases: aliases, test: speed, revision: revision)
            } catch {
                try Task.checkCancellation()
                guard !(error is CancellationError), missing.count < ids.count else { throw error }
                // An unavailable source must not prevent tests of installed nodes.
            }
        }
        return try await engine.measurement(extra: nil, aliases: aliases, test: speed, revision: revision)
    }

    func measurementInput(_ ids: Set<String>, test: KernelSettings.SpeedTest? = nil, usingTUN expectedTUN: Bool = false,
                          drafts: [PersonalLibrary.Chain] = []) async throws -> RuntimeConfiguration {
        guard let model, !tearingDown, usingTUN == expectedTUN else { throw RuntimeFailure.unavailable }
        let stamp = model.generation
        var snapshot = model.personal.value
        snapshot.chains.append(contentsOf: drafts)
        let library = snapshot, personal = model.personal.catalog
        let route = model.global, active = model.current, sources = model.configurations
        var settings = AppSettings()
        settings.kernel = model.settings.settings.kernel
        if let test { settings.kernel.speedTest = test }
        let plan = try await Task.detached {
            let preview = active?.preview(in: sources, personal: personal)
            return try ConfigurationComposer.compose(route: route, preview: preview, rules: nil,
                library: library, personal: personal, paused: true, mode: .direct, measurementNodes: ids)
        }.value
        var docs = [UUID: SourceDocument]()
        for id in plan.versions.keys {
            try Task.checkCancellation()
            guard let item = self.sources.items.first(where: { $0.id == id }) else { throw RuntimeFailure.invalid }
            docs[id] = try await self.sources.runtimeDocument(for: item, plan: plan)
        }
        try Task.checkCancellation()
        guard stamp == model.generation, usingTUN == expectedTUN else { throw CancellationError() }
        return RuntimeConfiguration(configuration: plan, documents: docs, library: library,
                                    settings: settings, target: .localOnly)
    }

    private func start() async throws {
        guard capture?.uncertain != true || capture?.lastFailure != .tunRecovery else {
            throw HelperFailure.tunRecovery
        }
        applying = true
        defer { applying = false }
        message = nil
        do {
            guard let model else { throw CancellationError() }
            model.nodes.cancelMeasurement()
            while true {
                try Task.checkCancellation()
                let generation = model.generation
                do {
                    if let services = model.serviceLibrary {
                        try await waitForConfiguration(generation, allowRepair: true)
                        await services.beforeStart()
                        guard generation == model.generation else { continue }
                    }
                    try await apply(restart: false, generation: generation)
                    if generation == model.generation { break }
                } catch {
                    if generation == model.generation { throw error }
                }
            }
            try Task.checkCancellation()
            monitor = Task { [weak self] in await self?.watch() }
        } catch {
            await stop()
            if !Task.isCancelled {
                message = reason(error)
                if let model {
                    logs.append("本地代理启动失败", .system, source: .core, level: .error, report: "proxyStartFailed",
                                code: Self.failureCode(error), preferences: model.settings.settings.advanced)
                }
            }
            throw error
        }
    }

    private enum ResourceFailure: Error { case unavailable }

    // Never use localized descriptions, resource names or wire strings as report fields.
    private static func failureCode(_ error: Error) -> StaticString {
        switch error {
        case is ListenerConflict: return "port_occupied"
        case is DNSIssue: return "dns"
        case is HelperFailure: return "helper"
        case is TUNProbeDiagnostic: return "tun_probe"
        case is TUNRouteDiagnostic: return "tun_route"
        case is TUNStartupFailure: return "tun_start"
        case ResourceFailure.unavailable: return "resource_unavailable"
        case is ConfigurationComposer.Issue: return "composition"
        case let issue as CompilationDiagnostic:
            return issue.logCode
        case let failure as RuntimeFailure:
            switch failure {
            case .scope: return "scope"
            case .invalid: return "invalid_configuration"
            case .mismatch: return "mismatch"
            case .unavailable: return "unavailable"
            case .releasePending: return "release_pending"
            case .restored: return "restored"
            case .failed: return "runtime_failed"
            case .alreadyRunning: return "already_running"
            case .untrustedCore: return "untrusted_core"
            case .environmentUnavailable: return "environment_unavailable"
            case .startupTimeout: return "startup_timeout"
            case .providerSelection: return "provider_selection"
            case .providerFailed: return "provider_failed"
            case .startupFailed: return "startup_failed"
            case .controllerUnavailable: return "controller_unavailable"
            case .communication: return "communication"
            }
        default: return "unknown"
        }
    }

    private func reason(_ error: Error) -> String {
        switch error {
        case let e as DNSIssue: e.localizedDescription
        case let e as HelperFailure: e.localizedDescription
        case let e as TUNProbeDiagnostic: e.localizedDescription
        case let e as TUNRouteDiagnostic: e.localizedDescription
        case let e as TUNStartupFailure: e.localizedDescription
        case ResourceFailure.unavailable: String(localized: "无法加载配置所需的集合或规则集，请检查来源、权限和格式。", table: "Runtime")
        case let e as CompilationDiagnostic: e.message
        case is ListenerConflict: RuntimeFailure.startupFailed.localizedDescription
        case let e as RuntimeFailure: e.localizedDescription
        case let e as ConfigurationComposer.Issue: e.message
        default: RuntimeFailure.communication.localizedDescription
        }
    }

    private func revokeListenerAccess() {
        guard let model, !tearingDown, model.power.started != nil || model.power.phase == .starting(1) else { return }
        applying = true
        // Revoke independently of a blocked composition or an in-flight install.
        // Each replacement joins this barrier before admitting new listeners.
        let previous = revocation
        revocation = Task {
            await previous?.value
            await capture?.suspend()
            await engine.stop()
            appliedGeneration = nil
            status = nil
            model.settings.publishListeners(nil)
        }
    }

    private func clearConfigurationFailure() {
        if let configurationFailure, message == configurationFailure { message = nil }
        configurationFailure = nil
    }

    func configurationChanged() {
        clearConfigurationFailure()
        if let model, model.power.started != nil, !tearingDown {
            applying = true
            model.checks.cancelBatch()
            model.nodes.cancelMeasurement()
        }
    }

    @discardableResult
    func schedule(restart: Bool = false, generation requested: UUID? = nil) -> Task<Void, Never>? {
        guard !tearingDown, let model, model.power.phase == .localOnly || model.power.capturing, !model.power.stopping, !model.power.addingCapture else { return nil }
        let generation = requested ?? model.generation
        if !restart, updateGeneration == generation, let update { return update }
        if requested != nil, appliedGeneration == generation, status != nil {
            applying = false
            return nil
        }
        let next = UUID()
        token = next
        if restart {
            update?.cancel()
            model.nodes.cancelMeasurement()
        }
        let previous = update
        updateGeneration = generation
        clearConfigurationFailure()
        model.checks.cancelBatch()
        applying = true
        update = Task {
            defer {
                if token == next {
                    applying = false
                    update = nil
                    updateGeneration = nil
                }
            }
            await previous?.value
            do {
                try Task.checkCancellation()
                try await apply(restart: restart, generation: generation)
                if model.isCurrent(generation, store: sources) { model.finishChoices(verified: true) }
            } catch {
                guard !Task.isCancelled, token == next, generation == model.generation else { return }
                await revocation?.value
                guard !Task.isCancelled, generation == model.generation else { return }
                let current = await engine.status
                guard !Task.isCancelled, token == next, model.isCurrent(generation, store: sources) else { return }
                if error as? RuntimeFailure == .releasePending, current != nil {
                    message = reason(error)
                    configurationFailure = message
                    resumeReplacement(next, restart: restart, generation: generation)
                    return
                }
                // Only a failure of the latest update can retire the requested capture.
                if !usingTUN && !model.power.waitingForTUN && !model.power.stopping { model.power.lostTUN() }
                if let current, current.listeners.lanCredentialID == model.settings.runtimeSettings.proxy.lanCredentialID {
                    managed = await tunBridge?.isManaged == true
                    status = current
                    await capture?.reconcile(current.listeners, rollback: true)
                    guard !Task.isCancelled, token == next, model.isCurrent(generation, store: sources) else { return }
                    model.settings.publishListeners(current.listeners)
                    message = reason(error) + String(localized: " 当前仍使用上次生效的配置（", table: "Runtime") + current.mode.localizedTitle + "）。"
                } else {
                    await stop()
                    model.power.terminated()
                    message = reason(error)
                }
                if model.isCurrent(generation, store: sources) { configurationFailure = message }
                if !model.requestedGroups.isEmpty { model.choiceFailure = reason(error) }
                model.finishChoices(verified: false)
                // Only the verified survivor can retire a saved choice. The next
                // sample may already have this revision and identical removals.
                if let current, current.revision == status?.revision {
                    model.reconcileChoices(current)
                }
                if status != nil {
                    logs.append("继续使用上次生效的配置", .configuration, source: .core, report: "previousConfigurationActive",
                                state: diagnosticState(model), preferences: model.settings.settings.advanced)
                }
            }
        }
        return update
    }

    // A veto leaves the previous graph intact. Reuse the update token to
    // discard an obsolete restart if a newer edit or shutdown arrived.
    private func resumeReplacement(_ id: UUID, restart: Bool, generation: UUID) {
        guard id == token, model?.generation == generation, !tearingDown else { return }
        let blocked = withObservationTracking {
            capture?.proxyUncertain == true
        } onChange: { [weak self] in
            Task { @MainActor in self?.resumeReplacement(id, restart: restart, generation: generation) }
        }
        if !blocked {
            Task { [weak self] in
                guard let self, token == id, model?.generation == generation else { return }
                schedule(restart: restart)
            }
        }
    }

    private func waitForConfiguration(_ stamp: UUID, allowRepair: Bool = false) async throws {
        guard let model else { throw CancellationError() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while model.effective == nil || model.personal.busy || !model.personal.checkingNodes.isEmpty {
            try Task.checkCancellation()
            guard model.generation == stamp else { throw CancellationError() }
            if let issue = model.compositionIssue, !model.personal.busy, model.personal.checkingNodes.isEmpty {
                if allowRepair { break }
                throw issue
            }
            guard ContinuousClock.now < deadline else { throw RuntimeFailure.unavailable }
            // All readiness changes run on the main actor. Register before suspending
            // so a composition that finishes on the next turn wakes us immediately.
            let (changes, signal) = AsyncStream<Void>.makeStream()
            withObservationTracking {
                _ = model.generation
                _ = model.effective
                _ = model.compositionIssue
                _ = model.personal.busy
                _ = model.personal.checkingNodes
            } onChange: { signal.finish() }
            let timeout = Task {
                try await Task.sleep(until: deadline, clock: .continuous)
                signal.finish()
            }
            for await _ in changes {}
            timeout.cancel()
        }
        try Task.checkCancellation()
        guard model.generation == stamp else { throw CancellationError() }
    }

    func loadGroup(_ group: ProxyGroup) async throws -> ProxyGroup {
        guard let model, let tunBridge else { throw RuntimeFailure.unavailable }
        if let status, status.profile == model.profile,
           let live = try await engine.providerGroup(group, revision: status.revision) {
            return live
        }
        let input = try await measurementInput(["group:" + group.id], usingTUN: usingTUN)
        return try await tunBridge.previewGroup(group, input: input)
    }

    func preflight(_ library: PersonalLibrary, generation stamp: UUID, using bridge: MihomoBridge) async throws {
        guard let model, status == nil else { throw SourceIssue.stale }
        let plan = try await model.servicePlan(library, sources: sources)
        let (input, labels) = try await runtimeInput(plan, library: library, generation: stamp)
        _ = try await bridge.prepare(input(networkRevision), profile: model.profile, labels: labels, reusing: nil)
    }

    private func runtimeInput(_ plan: EffectiveConfiguration, library: PersonalLibrary, generation stamp: UUID)
        async throws -> ((UUID) -> RuntimeConfiguration, [String: String]) {
        guard let model, model.settings.loadError == nil else { throw RuntimeFailure.invalid }
        let saved = model.settings.settings
        let primary = model.current?.defaultOutlet ?? "group:" + model.primaryID
        var docs = [UUID: SourceDocument]()
        var labels = [String:String]()
        for id in plan.versions.keys {
            try Task.checkCancellation()
            guard let item = sources.items.first(where: { $0.id == id }) else { throw RuntimeFailure.invalid }
            let doc: SourceDocument
            do { doc = try await sources.runtimeDocument(for: item, plan: plan) }
            catch is CancellationError { throw CancellationError() }
            catch {
                throw ResourceFailure.unavailable
            }
            docs[id] = doc
            for row in doc[.nodes] { labels[ConfigurationCatalog.identity(doc, row, .nodes)] = row.title }
        }
        var outletRegions = [String: ServerRegion]()
        for node in model.personal.catalog?.byID.values ?? [:].values {
            labels[node.id] = node.name
            if plan.dependencies[node.id] != nil {
                outletRegions[node.id] = model.personal.memberRegion(node)
            }
        }
        for group in model.proxies.groups { labels["group:" + group.id] = group.name }
        let login = try await model.settings.runtimeLogin()
        try Task.checkCancellation()
        guard model.generation == stamp, saved.proxy == model.settings.settings.proxy,
              (!usingTUN || saved.tun == model.settings.settings.tun),
              saved.kernel.runtimeSettings == model.settings.settings.kernel.runtimeSettings else { throw RuntimeFailure.invalid }
        let effectiveSettings = model.settings.runtimeSettings
        let dynamicTUN = tunBridge != nil && capture != nil
        let requested = model.requestedGroups
        return ({ network in
            RuntimeConfiguration(configuration: plan, documents: docs, library: library,
                settings: effectiveSettings, target: .localOnly, login: login, outletRegions: outletRegions,
                networkRevision: network, dnsPrimary: primary, dynamicTUN: dynamicTUN, requestedGroups: requested)
        }, labels)
    }

    private func refreshChoices(_ result: RuntimeStatus, generation: UUID, includeRequested: Bool = false) async {
        guard let model, model.isCurrent(generation, store: sources), result.profile == model.profile else { return }
        var ids = Set(result.removedChoices.keys)
        if includeRequested { ids.formUnion(model.requestedGroups) }
        guard !ids.isEmpty else { return }
        for group in model.configuredGroups where group.pendingProviders && ids.contains(group.id) {
            let current = try? await engine.providerGroup(group, revision: result.revision)
            guard status?.revision == result.revision, model.isCurrent(generation, store: sources),
                  !tearingDown, !model.power.stopping else { return }
            model.providerGroups[group.id] = current
        }
        model.reconcileChoices(result)
    }

    private func diagnosticState(_ model: OverviewModel) -> DiagnosticState {
        DiagnosticState(selected: UUID(uuidString: model.profile), verified: status.flatMap { UUID(uuidString: $0.profile) },
                        mode: model.mode, lastMode: status?.mode, system: model.power.usingSystem,
                        tun: usingTUN, dns: dns?.running == true)
    }

    private func apply(restart: Bool, generation stamp: UUID) async throws {
        guard let model else { throw CancellationError() }
        let trace = RuntimeTrace()
        let operation = UUID()
        logs.append("正在应用运行配置", .configuration, source: .core, operation: operation,
                    report: restart ? "restartRequested" : "configurationApplyStarted",
                    state: diagnosticState(model), preferences: model.settings.settings.advanced)
        do {
            try await RuntimeTrace.$current.withValue(trace) {
                try await applyConfiguration(restart: restart, generation: stamp)
            }
            logs.append("运行配置应用完成", .configuration, source: .core, operation: operation,
                        report: "configurationApplied", state: diagnosticState(model), trace: trace,
                        preferences: model.settings.settings.advanced)
        } catch {
            if Task.isCancelled || error is CancellationError || stamp != model.generation {
                logs.append("运行配置应用已取消", .configuration, source: .core, operation: operation,
                            report: "configurationApplyCancelled", trace: trace, preferences: model.settings.settings.advanced)
            } else {
                logs.append("运行配置未能应用", .configuration, source: .core, level: .error, operation: operation,
                            report: "configurationApplyFailed", code: Self.failureCode(error),
                            state: diagnosticState(model), trace: trace, preferences: model.settings.settings.advanced)
            }
            throw error
        }
    }

    private func applyConfiguration(restart: Bool, generation stamp: UUID) async throws {
        guard let model else { throw CancellationError() }
        try await waitForConfiguration(stamp)
        try Task.checkCancellation()
        await revocation?.value
        try Task.checkCancellation()
        guard model.generation == stamp else { throw CancellationError() }
        guard let plan = model.effective, model.settings.loadError == nil else { throw RuntimeFailure.invalid }
        let library = model.personal.value, saved = model.settings.settings, profile = model.profile
        let (makeInput, labels) = try await runtimeInput(plan, library: library, generation: stamp)
        // An issued write must finish verification. If only the network
        // changed, revalidate the same input on the new network before
        // accepting it. Never repeat a requested restart after it succeeded.
        // A compatible update keeps the same controller, TUN and DNS worker.
        // beforeListenerStop releases the old grant only on a real restart.
        let reattach = model.power.usingTUN
        var needsRestart = restart
        let result: RuntimeStatus
        while true {
            let network = networkRevision
            let input = makeInput(network)
            let verified: RuntimeStatus
            do {
                verified = try await engine.apply(input, profile: profile, labels: labels, restart: needsRestart) { @MainActor [weak self] in
                    guard let self else { return false }
                    return (usingTUN || networkRevision == network) && model.isCurrent(stamp, store: sources) &&
                        !tearingDown && !model.power.stopping
                }
            } catch is CancellationError where !usingTUN && network != networkRevision && !Task.isCancelled &&
                !tearingDown && !model.power.stopping && model.isCurrent(stamp, store: sources) {
                continue
            }
            try Task.checkCancellation()
            guard !tearingDown, !model.power.stopping,
                  saved.proxy.lanCredentialID == model.settings.settings.proxy.lanCredentialID else { throw CancellationError() }
            if usingTUN || network == networkRevision || !model.isCurrent(stamp, store: sources) {
                result = verified
                outletRegions = input.outletRegions
                break
            }
            needsRestart = false
        }
        appliedGeneration = stamp
        configurationFailure = nil
        outlets = labels.filter { plan.dependencies[$0.key] != nil }
        chainHops = [:]
        for chain in library.chains {
            let key = PersonalLibrary.key(chain.id)
            if let hops = plan.dependencies[key] {
                chainHops[key] = hops
            }
        }
        managed = await tunBridge?.isManaged == true
        status = result
        await refreshChoices(result, generation: stamp, includeRequested: true)
        model.settings.publishListeners(result.listeners)
        logs.append("内核已核验监听端口、路由模式和选择", .configuration, source: .core, report: "configurationVerified",
                    preferences: saved.advanced)
        if model.power.usingSystem { await capture?.reconcile(result.listeners) }
        if reattach, !usingTUN, !model.power.waitingForTUN, capture?.tunActive != true {
            try Task.checkCancellation()
            guard !tearingDown, model.power.usingTUN, !model.power.stopping,
                  model.isCurrent(stamp, store: sources) else { throw CancellationError() }
            do {
                if capture?.uncertain == true {
                    model.power.waitForTUN(.remount)
                    return
                }
                guard let launch = model.power.launchTUN else { throw RuntimeFailure.unavailable }
                try await launch()
            } catch {
                try Task.checkCancellation()
                guard !tearingDown, !model.power.stopping, model.isCurrent(stamp, store: sources) else {
                    throw CancellationError()
                }
                if let wait = Self.tunWait(after: error, previous: .remount, reapply: model.settings.settings.systemProxy.reapplyOnChange) {
                    model.power.waitForTUN(wait)
                    message = nil
                    return
                }
                // The new graph and selection have already been verified.
                // Losing only capture must not roll back a committed choice.
                model.power.lostTUN()
                message = String(localized: "配置已生效，但未能恢复 TUN。", table: "Runtime") + " " + reason(error)
                model.installation?.notifyFailure()
                return
            }
        }
        try Task.checkCancellation()
        message = nil
    }

    @ObservationIgnored private var speedSchedule = SpeedTestSchedule()
    @ObservationIgnored private var automaticTest: Task<Void, Never>?

    private(set) var networkRevision = UUID()

    // Adding our own utun changes the path revision. Recheck the actual
    // resolver bindings against the mounted profile, even during a settings edit.
    func verifyTUNNetwork() throws {
        if let tunInvalidation { throw tunInvalidation }
        guard tunID != nil, let tunNetwork else { throw TUNStartupFailure.verify }
        do {
            guard let key = try MacDNS.verifyTUN(tunNetwork, registration: tunDNSRegistration, ipv6: tunIPv6)
            else { throw TUNStartupFailure.verify }
            tunDNSRegistration = key
        } catch is MacDNS.UpstreamChanged {
            throw TUNStartupFailure.network
        }
    }

    // Reuse the normal listener/lease/DNS startup path, only after a
    // successful Core sample and complete retirement of the previous grant.
    static func tunWait(after error: Error, previous: PowerSession.TUNWait?, reapply: Bool) -> PowerSession.TUNWait? {
        if error is SystemCapture.PendingCleanup { return previous }
        guard reapply, let failure = error as? TUNStartupFailure else { return nil }
        if failure == .network || (failure == .defaultExit && (try? MacDNS.hasTUNUplink()) == false) { return .network }
        return nil
    }

    private func restoreTUNIfReady(_ model: OverviewModel) {
        guard model.power.waitingForTUN, !usingTUN, !applying, !tearingDown,
              appliedGeneration == model.generation, !model.power.stopping else { return }
        guard model.power.tunWait == .remount || model.settings.settings.systemProxy.reapplyOnChange else {
            model.power.lostTUN()
            return
        }
        // A pending cleanup only postpones a new grant. It does not cancel
        // the user's request to restore TUN after the network returns.
        guard capture?.uncertain == false else { return }
        do {
            if model.power.tunWait == .network, try !MacDNS.hasTUNUplink() { return }
        } catch {
            message = reason(error)
            model.power.lostTUN()
            return
        }
        model.power.restoreTUN { [weak self] error in
            guard let self else { return false }
            // Disabling only the system proxy can interrupt TUN preflight.
            if error is CancellationError && model.power.stopping { return true }
            if let wait = Self.tunWait(after: error, previous: model.power.tunWait, reapply: model.settings.settings.systemProxy.reapplyOnChange) {
                model.power.waitForTUN(wait)
                message = nil
                return true
            }
            model.installation?.notifyFailure()
            return false
        }
    }

    func networkChanged() {
        networkRevision = UUID()
        automaticTest?.cancel()
        model?.nodes.clearDelays()
        if status != nil { speedSchedule.networkChanged() }
    }

    private func checkMeasurements(_ model: OverviewModel) {
        guard !applying, !tearingDown, appliedGeneration == model.generation,
              automaticTest == nil, !model.nodes.measuring else { return }
        let test = model.settings.settings.kernel.speedTest
        guard speedSchedule.take(test) else { return }
        let generation = model.generation
        automaticTest = Task { [weak self, weak model] in
            defer { self?.automaticTest = nil }
            guard let self, let model else { return }
            if test.scope == .favorites && !model.nodes.ready { await model.nodes.load() }
            guard !Task.isCancelled, !applying, !tearingDown, status != nil,
                  generation == model.generation, !model.nodes.measuring else { return }
            let targets = model.measurementTargets(test)
            guard !targets.isEmpty else { return }
            _ = try? await model.nodes.measure(targets, concurrency: test.concurrency)
        }
    }

    private struct SampleFailures {
        private var last: RuntimeFailure?
        private var count = 0

        mutating func needsRecovery(_ error: Error, usingTUN: Bool) -> Bool {
            let failure = error as? RuntimeFailure
            if failure == .unavailable { return true }
            if usingTUN {
                guard failure == .controllerUnavailable || failure == .mismatch else {
                    self = Self()
                    return false
                }
                if failure != last { count = 0 }
            }
            last = usingTUN ? failure : nil
            count += 1
            return count >= 3
        }
    }

    private func watch() async {
        var previous: (UUID, Date, Int64, Int64)?
        var failures = SampleFailures()
        var nextCheck = ContinuousClock.now
        var retryAfter = ContinuousClock.now
        var eventID: UInt64 = 0
        while !Task.isCancelled, let model {
            if model.power.addingCapture || model.power.stopping || model.power.phase == .starting(1) {
                try? await Task.sleep(for: .milliseconds(200))
                continue
            }
            do {
                if let traffic, traffic.needsPreparation(status?.session) {
                    await traffic.prepare(status?.session, catalog: model.personal.value.services)
                }
                let interval = traffic?.epoch
                let sample = try await engine.sample(eventsAfter: eventID, session: previous?.0)
                guard !Task.isCancelled else { return }
                if interval != nil {
                    traffic?.receive(sample, started: interval, catalog: model.personal.value.services)
                }
                if model.power.capturing, !applying, ContinuousClock.now >= nextCheck {
                    nextCheck = .now.advanced(by: .seconds(3))
                    if model.power.usingSystem, sample.status.revision == status?.revision {
                        await capture?.reconcile(sample.status.listeners)
                    }
                    guard !Task.isCancelled else { return }
                    restoreTUNIfReady(model)
                }
                if previous?.0 != sample.status.session {
                    eventID = 0
                    baseline = (0, 0)
                }
                totals = (max(0, sample.download - baseline.down), max(0, sample.upload - baseline.up))
                if sample.status.revision == status?.revision {
                    if !applying, let stamp = appliedGeneration, sample.status.removedChoices != status?.removedChoices {
                        await refreshChoices(sample.status, generation: stamp)
                        if status?.revision == sample.status.revision { status = sample.status }
                    }
                    if !usingTUN { model.checks.refresh(model) }
                    if !usingTUN || (verifiedTUNNetwork != nil && !releasingTUN) { checkMeasurements(model) }
                }
                var issues = [DialIssue]()
                for event in sample.events where event.id > eventID {
                    eventID = event.id
                    let text, report: StaticString
                    switch event.kind {
                    case .dial(let issue):
                        issues.append(issue)
                        continue
                    case .listenersReady: (text, report) = ("监听端口握手通过", "listenersReady")
                    case .configurationReloaded: (text, report) = ("内核已重载配置", "configurationReloaded")
                    case .selectionChanged: (text, report) = ("内核已切换策略组成员", "selectionChanged")
                    case .connectionClosed: (text, report) = ("内核已处理断开请求", "connectionClosed")
                    case .debug, .info, .warning, .error:
                        let level: LogLevel = switch event.kind {
                        case .debug: .debug
                        case .warning: .warning
                        case .error: .error
                        default: .info
                        }
                        logs.recordMihomo(event.message ?? "[redacted]", level: level,
                                          preferences: model.settings.settings.advanced)
                        continue
                    }
                    logs.append(text, .system, source: .core, report: report, preferences: model.settings.settings.advanced)
                }
                let cutoff = Date.now.addingTimeInterval(-1800)
                if !issues.isEmpty || recentIssues.last.map({ $0.date < cutoff }) == true {
                    recentIssues = Array((issues + recentIssues).filter { $0.date >= cutoff }.sorted { $0.date > $1.date }.prefix(64))
                }
                verification?.receive(sample.rows, model: model, revision: sample.status.revision)
                if !paused { model.connections.publish(sample.rows) }
                if message == String(localized: "内核状态暂时不可用，正在复查。", table: "Runtime") { message = nil }
                failures = SampleFailures()
                let now = Date()
                if let before = previous, before.0 == sample.status.session, let start = model.started {
                    let elapsed = max(0.01, now.timeIntervalSince(before.1)) * 1_000_000
                    let tick = Int(now.timeIntervalSince(start))
                    rates[tick] = (Double(max(0, sample.download - before.2)) / elapsed,
                                   Double(max(0, sample.upload - before.3)) / elapsed)
                    if rates.count > 920 { rates = rates.filter { (tick - 900...tick).contains($0.key) } }
                }
                previous = (sample.status.session, now, sample.download, sample.upload)
            } catch is CancellationError {
                if Task.isCancelled { return }
            } catch {
                guard !Task.isCancelled else { return }
                verification?.missedSample()
                if applying || model.power.addingCapture || model.power.stopping {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                message = String(localized: "内核状态暂时不可用，正在复查。", table: "Runtime")
                if failures.needsRecovery(error, usingTUN: usingTUN) {
                    logs.append("内核状态复查失败", .system, source: .core, level: .error, report: "coreStatusCheckFailed",
                                code: Self.failureCode(error), state: diagnosticState(model), preferences: model.settings.settings.advanced)
                    if usingTUN {
                        dns?.finishTUN(resume: false)
                        await stop()
                        model.power.terminated()
                        message = String(localized: "TUN 已中断，请检查网络和系统服务后重新开启。", table: "Runtime")
                        model.installation?.notifyFailure()
                        return
                    }
                    if model.power.capturing, ContinuousClock.now >= retryAfter {
                        retryAfter = .now.advanced(by: .seconds(60))
                        await capture?.suspend()
                        guard !Task.isCancelled, !applying else { continue }
                        failures = SampleFailures()
                        schedule(restart: true)
                        continue
                    }
                    await stop()
                    model.power.terminated()
                    message = String(localized: "内核已退出或控制连接中断，本地代理已停止。", table: "Runtime")
                    model.installation?.notifyFailure()
                    return
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func stop() async {
        if let model, !tearingDown {
            logs.append("正在停止本地代理", .system, source: .core, report: "proxyStopRequested",
                        state: diagnosticState(model), preferences: model.settings.settings.advanced)
        }
        model?.checks.invalidate()
        model?.finishChoices(verified: false)
        appliedGeneration = nil
        tearingDown = true
        let stopID = UUID()
        token = stopID
        monitor?.cancel()
        monitor = nil
        automaticTest?.cancel()
        speedSchedule = SpeedTestSchedule()
        update?.cancel()
        update = nil
        applying = false
        await capture?.stopProxy()
        if let capture, let item = capture.replacement { capture.dismiss(item) }
        await detachTUN()
        await revocation?.value
        if let traffic { await traffic.stop { await engine.stop() } }
        else { await engine.stop() }
        guard token == stopID else { return }
        tearingDown = false
        model?.connections.publish([])
        model?.settings.publishListeners(nil)
        model?.nodes.clearDelays()
        rates.removeAll()
        totals = (0, 0)
        baseline = (0, 0)
        outlets = [:]
        chainHops = [:]
        outletRegions = [:]
        status = nil
        if let model {
            logs.append("本地代理已停止", .system, source: .core, report: "proxyStopCompleted",
                        state: diagnosticState(model), preferences: model.settings.settings.advanced)
        }
        configurationFailure = nil
        message = nil
    }
}
