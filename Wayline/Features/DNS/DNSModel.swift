import Foundation
import Observation
import WaylineDomain
import WaylineApplication
import WaylineRuntimeAPI
import WaylinePersistence
import WaylineSystemProxy
import WaylineBridgeMihomo

struct DNSOutletUnavailable: LocalizedError {
    var errorDescription: String? { String(localized: "出口不可用") }
}

@MainActor @Observable
final class DNSModel {
    private let files: DNSFiles?
    private let helper: HelperClient?
    private(set) weak var overview: OverviewModel?
    let makeDNSMeasurement: @Sendable (RuntimeConfiguration) async throws -> DNSMeasurement
    var outletFilters = [String: DNSOutletFilter]()
    private func updateDependencies() {
        let ids = Set(settings.servers.filter(\.enabled).map(\.route) + settings.rules.filter(\.enabled).map(\.route))
        overview?.dnsOutlets = ids.subtracting(["", "main", "direct"])
    }
    let protectedCore: ProtectedCore?
    private let process: DNSProcess
    private var task: Task<Bool,Never>?
    private var pausedScope: String?
    private var restoring = false
    private var waitingForNetwork = false
    private var recoveryAllowed = true
    private var legacyScope = false
    var switchedOn: Bool { running || waitingForNetwork }
    var recoveryRequested: Bool { overview?.settings.state.dnsProtectionScope == settings.scope }
    private(set) var restoreFailed = false
    private(set) var unreadable = false
    private var clearPending = false
    private var erasePending = false
    private(set) var settings = DNSSettings()
    private(set) var running = false
    private(set) var busy = false
    private var independentNetwork = DNSNetwork()
    var network: DNSNetwork {
        readOnly ? (local?.verifiedTUNNetwork ?? DNSNetwork()) : independentNetwork
    }

    enum Protection {
        case off, starting, waiting, waitingForNetwork, enabled, stopping, restoring
        case startingTUN, managedByTUN, stoppingTUN, restoringTUN, waitingForTUN, uncertain

        var readOnly: Bool {
            switch self {
            case .off, .starting, .waiting, .waitingForNetwork, .enabled, .stopping, .restoring: false
            default: true
            }
        }
    }

    var protection: Protection {
        if local?.capture?.tunUncertain == true { return .uncertain }
        let power = overview?.power
        if local?.releasingTUN == true { return .stoppingTUN }
        if local?.verifiedTUNNetwork != nil || (local == nil && power?.usingTUN == true) {
            return .managedByTUN
        }
        if power?.waitingForTUN == true && power?.restoringTUN == false { return .waitingForTUN }
        if power?.usingTUN == true {
            return power?.stopping == true ? .stoppingTUN : .restoringTUN
        }
        if local?.usingTUN == true || pausedScope != nil || (power?.startingTUN == true && task == nil) {
            return power?.stopping == true ? .stoppingTUN : .startingTUN
        }
        if waitingForNetwork && !busy { return .waitingForNetwork }
        if restoring { return .restoring }
        if busy { return running || task?.isCancelled == true ? .stopping : .starting }
        guard running else { return .off }
        return settings.scope == "core" && local?.status == nil ? .waiting : .enabled
    }

    var readOnly: Bool { protection.readOnly }
    var resumeHint: String? {
        guard let pausedScope, let scope = dnsScopes[pausedScope] else { return nil }
        return String(localized: "关闭 TUN 后将自动恢复 DNS 保护（\(scope)）。", table: "DNS")
    }
    var restriction: String {
        switch protection {
        case .uncertain: String(localized: "DNS 恢复尚未确认，请检查系统服务。", table: "DNS")
        case .waitingForTUN: String(localized: "TUN 等待网络", table: "Runtime")
        case .managedByTUN:
            [resumeHint, String(localized: "关闭 TUN 后可编辑 DNS 设置、测速和诊断。", table: "DNS")]
                .compactMap { $0 }.joined(separator: " ")
        default: String(localized: "TUN 正在切换，DNS 设置暂时只读。", table: "DNS")
        }
    }
    var hasStatistics: Bool { running && !busy && !readOnly }
    var currentRecords: [DNSRecord] { hasStatistics ? records : [] }
    private var records: [DNSRecord] = []
    private(set) var total = 0
    private(set) var hits = 0
    private(set) var size = 0
    private(set) var trend: [(time: Date, count: Int)] = []
    private(set) var systemHosts = [DNSHost]()
    // Protection failures must survive unrelated actions, including a settings save.
    private(set) var protectionError: String?
    enum Notice: Equatable {
        case hosts, network, settings(String), measurement(String), outletUnavailable

        var message: String {
            switch self {
            case .hosts: String(localized: "无法读取系统 Hosts。", table: "DNS")
            case .network: String(localized: "无法读取系统 DNS 状态。", table: "DNS")
            case .settings(let message), .measurement(let message): message
            case .outletUnavailable: DNSOutletUnavailable().localizedDescription
            }
        }
    }
    var notice: Notice?

    func clearMeasurementNotice() {
        switch notice {
        case .measurement, .outletUnavailable: notice = nil
        default: break
        }
    }

    var preview: Bool { files == nil }
    var local: LocalProxy? { overview?.local }
    var outlets: [String:String] { local?.outlets ?? [:] }
    var routes: [String:String] {
        _ = local?.status // Refresh the displayed mapping when the session changes.
        return routeSnapshot.names
    }
    var routeSnapshot: DNSRoutes { DNSChannel.snapshot() }

    struct ProbeContext: Equatable {
        let network: DNSNetwork
        let networkRevision, runtimeRevision: UUID?
        let settings: DNSSettings
        let usingTUN: Bool
    }

    var probeContext: ProbeContext {
        .init(network: network, networkRevision: local?.networkRevision,
              runtimeRevision: local?.status?.revision, settings: settings, usingTUN: readOnly)
    }

    // Standalone probe processes have no session egress. Their port 53
    // traffic could be transparently answered by the running TUN resolver.
    func requireIndependentProbe() throws {
        guard !readOnly else { throw DNSIssue(restriction) }
    }

    // An editor may have opened before a protected suffix was learned.
    func protectedDraft(_ draft: DNSSettings) -> DNSSettings {
        var next = draft
        next.learned = Array(Set(settings.learned + draft.learned)).sorted()
        return next
    }

    func measurementSettings(_ draft: DNSSettings, network: DNSNetwork) throws -> DNSSettings {
        let config = protectedDraft(draft)
        try config.validate()
        guard !config.isProtected("example.com", network: network) else {
            throw DNSIssue(String(localized: "测速域名受内网保护，已跳过查询。", table: "DNS"))
        }
        return config
    }

    init(_ environment: AppEnvironment, overview: OverviewModel) {
        files = environment.dnsFiles
        helper = environment.dnsHelper
        self.overview = overview
        protectedCore = environment.protectedCore
        process = DNSProcess(protectedCore: environment.protectedCore)
        makeDNSMeasurement = environment.makeDNSMeasurement
        overview.power.finishTUN = { [weak self] resume in self?.finishTUN(resume: resume) }
        readSettings()
    }

    func readSettings() {
        guard let files, task == nil else { return }
        do {
            var saved = try files.read()
            // Legacy "off" never starts protection. Persist a scope only on an explicit save.
            legacyScope = saved.scope == "off"
            if legacyScope {
                saved.scope = DNSSettings().scope
                cancelRecovery()
            }
            settings = saved
            updateDependencies()
            unreadable = false
            if case .settings = notice { notice = nil }
        } catch { unreadable = true }
    }

    func reloadHosts() {
        guard !preview else { return }
        do {
            let source = try String(contentsOfFile: "/etc/hosts", encoding: .utf8)
            var index = [String:String]()
            for line in source.split(whereSeparator: \.isNewline) {
                let cols = String(line.prefix { $0 != "#" }).dnsWords
                guard let ip = cols.first, DNSSettings.ip(ip) else { continue }
                for key in cols.dropFirst() {
                    let name = DNSSettings.clean(key)
                    index[name] = [index[name],ip].compactMap { $0 }.joined(separator: " ")
                }
            }
            systemHosts = index.keys.sorted().map { name in
                var h = DNSHost()
                h.id = "readonly:" + name; h.name = name; h.addresses = index[name] ?? ""
                return h
            }
            if notice == .hosts { notice = nil }
        } catch { notice = .hosts }
    }

    // The app observer and the running resolver see the same snapshot at
    // different times. Invalidate once, independently of the displayed state.
    @ObservationIgnored private var observedNetwork: DNSNetwork?
    @ObservationIgnored private var connectionChanged = false

    func observeNetwork(_ value: DNSNetwork, pathChanged: Bool = false) {
        let previous = observedNetwork
        observedNetwork = value
        if pathChanged || (previous != nil && previous != value) {
            local?.networkChanged()
            DNSChannel.wake()
            if pathChanged || previous?.service != value.service || previous?.conflict != value.conflict {
                connectionChanged = true
                if !value.service.isEmpty && !value.conflict { restoreIfNeeded() }
            }
        }
    }

    func refresh() {
        guard !preview, !unreadable, task == nil, !readOnly else { return }
        do {
            independentNetwork = try MacDNS.current()
            if notice == .network { notice = nil }
        } catch { notice = .network }
    }

    func save(_ draft: DNSSettings) throws {
        guard !readOnly else { throw DNSIssue(restriction) }
        guard !unreadable else { throw DNSIssue(String(localized: "请先恢复损坏的 DNS 配置。", table: "DNS")) }
        if task != nil && draft.scope != settings.scope { throw DNSIssue(String(localized: "请先关闭 DNS 保护，再更改范围。", table: "DNS")) }
        let next = protectedDraft(draft)
        try next.validate()
        try files?.save(next)
        legacyScope = false
        if settings.protected != next.protected || settings.learned != next.learned ||
           settings.local != next.local || settings.vpnDNS != next.vpnDNS {
            local?.networkChanged()
        }
        if next.scope != settings.scope { cancelRecovery() }
        let stoppedRecording = settings.record && !next.record
        settings = next
        updateDependencies()
        if stoppedRecording { erase() }
        if case .settings = notice { notice = nil }
    }

    func change(_ update: (inout DNSSettings) -> Void) {
        var draft = settings
        update(&draft)
        do { try save(draft) } catch { notice = .settings(error.localizedDescription) }
    }
    func clear() {
        guard hasStatistics else { return }
        clearPending = true
        DNSChannel.wake()
    }

    func erase() {
        records = []
        guard hasStatistics else { return }
        erasePending = true
        DNSChannel.wake()
    }

    var tunIPv6Resolution: Bool { settings.ipv6 && overview?.settings.settings.kernel.ipv6 == true }

    func tunSnapshot() throws -> (DNSSettings, DNSNetwork) {
        guard !unreadable else { throw DNSIssue(String(localized: "无法读取 DNS 配置", table: "DNS")) }
        guard !busy else {
            throw DNSIssue(String(localized: "DNS 保护正在切换，请稍后重试。", table: "DNS"))
        }
        guard !settings.fake else {
            throw DNSIssue(String(localized: "请先在 DNS 高级设置中关闭 Fake-IP，再开启 TUN。", table: "DNS"))
        }
        var config = settings
        config.scope = "core"
        config.ipv6 = tunIPv6Resolution
        try config.validate()
        return (config, try snapshot())
    }

    // Called after the Core and service are ready. Keep the old resolver
    // serving through preflight, then wait for both lease and worker to exit.
    func prepareForTUN() async throws -> (DNSSettings, DNSNetwork) {
        let (config, baseline) = try tunSnapshot()
        guard let task else { return (config, baseline) }
        try Task.checkCancellation()
        pausedScope = settings.scope
        busy = true
        task.cancel()
        guard await task.value else {
            pausedScope = nil
            throw DNSIssue(protectionError ?? HelperFailure.recovery.localizedDescription)
        }
        guard pausedScope != nil else { throw CancellationError() }
        // Settings stay read-only during release. Only the network needs a
        // fresh snapshot, and it must no longer contain an external conflict.
        do { return (config, try snapshot()) }
        catch {
            finishTUN(resume: false)
            throw error
        }
    }

    func finishTUN(resume: Bool) {
        guard let scope = pausedScope else { return }
        pausedScope = nil
        guard resume, local?.capture?.uncertain != true, !readOnly, settings.scope == scope else {
            protectionError = String(localized: "独立 DNS 保护已停止，请检查网络和系统服务后重新开启。", table: "DNS")
            return
        }
        start(restoring: true)
    }

    var canToggle: Bool {
        !readOnly && !busy && !unreadable && helper != nil && overview?.power.startingTUN != true
    }

    func toggle() {
        guard canToggle else { return }
        if switchedOn {
            cancelRecovery()
            busy = true
            task?.cancel()
        } else {
            // Write the effective scope even when upgrading a legacy "off" configuration.
            if legacyScope {
                do { try save(settings) }
                catch { notice = .settings(error.localizedDescription); return }
            }
            recoveryAllowed = true
            start(restoring: false)
        }
    }

    func cancelRecovery() {
        overview?.settings.updateState { $0.dnsProtectionScope = nil }
    }

    // Startup can restore system proxy and then TUN in two steps. Let TUN
    // claim DNS first, including when it is waiting for an uplink.
    func restoreIfNeeded() {
        guard recoveryAllowed, recoveryRequested, !unreadable, task == nil, pausedScope == nil,
              let overview, overview.installation?.presenting != true, helper != nil else { return }
        let power = overview.power
        var switching: Bool {
            if case .starting = power.phase { return true }
            return overview.settings.checkingPorts || power.addingCapture || power.stopping
        }
        if switching {
            withObservationTracking {
                _ = switching
            } onChange: { [weak self] in
                Task { @MainActor in self?.restoreIfNeeded() }
            }
            return
        }
        guard local?.capture?.uncertain != true else { return }
        if power.usingTUN || power.waitingForTUN || local?.usingTUN == true {
            pausedScope = settings.scope
        } else if !readOnly {
            start(restoring: true)
        }
    }

    private func start(restoring: Bool) {
        guard let helper, task == nil else { return }
        self.restoring = restoring
        restoreFailed = false
        protectionError = nil
        busy = true
        task = Task { await self.run(helper) }
    }

    func stop() async {
        recoveryAllowed = false
        pausedScope = nil
        guard let task else { return }
        busy = true
        task.cancel()
        _ = await task.value
    }

    func snapshot(resumed: Bool = false) throws -> DNSNetwork {
        let value = try MacDNS.current()
        observeNetwork(value, pathChanged: resumed)
        if value.conflict {
            throw DNSIssue(String(localized: "检测到 VPN 或其他服务接管了默认 DNS，已让系统继续解析。请检查 VPN 分域配置。", table: "DNS"))
        }
        return value
    }

    private func run(_ helper: HelperClient) async -> Bool {
        let session = UUID(), system = settings.scope == "system"
        connectionChanged = false
        var published = false
        var previous: DNSSettings?
        var lastRoutes: DNSRoutes?
        var lastNetwork: UUID?
        var lastPoll = ContinuousClock.now
        var canary = ""
        var verified = Date.distantPast
        do {
            while !Task.isCancelled {
                let resumed = lastPoll.duration(to: .now) > .seconds(10)
                lastPoll = .now
                let state = try snapshot(resumed: resumed)
                connectionChanged = false
                if state.service.isEmpty && !running {
                    waitForConnection()
                    await DNSChannel.wait(after: routeSnapshot)
                    continue
                }
                if !Set(state.protected).isSubset(of: settings.learned) {
                    var next = settings
                    next.learned += state.protected
                    try save(next)
                }
                // Authorization, primary and version belong to the verified graph,
                // including while the main actor is still applying its labels.
                let paths = routeSnapshot
                let config = settings
                let starting = previous == nil
                let revision = local?.networkRevision
                let changed = resumed || state != network || revision != lastNetwork
                let verify = system && (!published || changed || Date.now.timeIntervalSince(verified) > 60)
                let update = changed || config != previous || paths != lastRoutes
                if verify || starting { canary = UUID().uuidString.lowercased() + ".example.com" }
                // A policy update has priority. Clearing the cache and erasing the
                // query log are independent operations on the same resolver.
                let op: String
                if starting { op = "start" }
                else if update { op = "update" }
                else if erasePending { op = "erase"; erasePending = false }
                else if clearPending { op = "clear"; clearPending = false }
                else { op = "stats" }
                var req = DNSRequest(op, config: config, network: state, routes: paths)
                req.canary = canary
                let data = try await process.send(req)
                try Task.checkCancellation()
                guard data.port > 1023 else { throw DNSIssue(String(localized: "本地 DNS 监听失败。", table: "DNS")) }
                if system {
                    if !published {
                        let check = DNSRequest("check", config: config, network: state, routes: paths)
                        let health = try await process.send(check)
                        try Task.checkCancellation()
                        // Routes and the primary interface may settle after the first
                        // network notification. Update the same worker before publishing.
                        previous = config
                        lastRoutes = paths
                        lastNetwork = revision
                        independentNetwork = state
                        guard try snapshot() == state, revision == local?.networkRevision,
                              config == settings, paths == routeSnapshot else { continue }
                        if !health.ok {
                            let issue = DNSIssue(String(localized: "默认 DNS 无法解析 example.com，未接管系统。请先测速，检查加密服务器和查询出口。", table: "DNS"))
                            guard restoring || waitingForNetwork else { throw issue }
                            protectionError = issue.localizedDescription
                            waitForConnection()
                            await DNSChannel.wait(after: paths)
                            continue
                        }
                    }
                    let pid = await process.pid
                    try Task.checkCancellation()
                    do {
                        try await helper.dns(session, pid: pid, port: data.port)
                        published = true
                    } catch {
                        if let reason = error as? HelperFailure, reason == .timeout || reason == .unavailable { published = true }
                        throw error
                    }
                    if verify {
                        try await Task.sleep(for: .milliseconds(450))
                        guard await MacDNS.verify(canary) else {
                            throw DNSIssue(String(localized: "系统查询未通过 Wayline，已停止接管。请检查其他 DNS 工具或配置描述文件。", table: "DNS"))
                        }
                        verified = .now
                    }
                }
                try Task.checkCancellation()
                independentNetwork = state; previous = config; lastRoutes = paths; lastNetwork = revision
                if !running {
                    rememberScope()
                    restoring = false
                    protectionError = nil
                    if notice == .network { notice = nil }
                }
                if settings.record && !erasePending {
                    if let batch = data.records, !batch.isEmpty {
                        records = Array((batch.reversed() + records).prefix(2000))
                    }
                    if settings.retention > 0 {
                        let cutoff = Int(Date.now.timeIntervalSince1970 - Double(settings.retention)) * 1000
                        records.removeAll { $0.time < cutoff }
                    }
                }
                trend = Array((trend + [(.now, max(0, data.count - total))]).suffix(60))
                total = data.count; hits = data.hits; size = data.size
                waitingForNetwork = state.service.isEmpty
                running = true; busy = false
                if !clearPending && !erasePending && revision == local?.networkRevision && config == settings {
                    await DNSChannel.wait(after: paths)
                }
            }
        } catch {
            if !Task.isCancelled {
                if let failure = error as? HelperFailure, failure != .conflict { recoveryAllowed = false }
                restoreFailed = restoring
                protectionError = Self.describe(error)
            }
        }
        // A failed preflight never held a system lease and must not block a TUN handoff.
        if Task.isCancelled { protectionError = nil }
        let reconnecting = running && (waitingForNetwork || observedNetwork?.service.isEmpty == true)
        restoring = false
        busy = true; running = false; waitingForNetwork = false
        if published {
            do { try await helper.dns(session, pid: 0, port: 0) }
            catch {
                recoveryAllowed = false
                protectionError = (protectionError ?? "") + String(localized: " 未确认系统服务已撤销配置，租约到期后会自动释放。", table: "DNS")
            }
        }
        await process.stop()
        total = 0; hits = 0; size = 0; trend = []; records = []
        clearPending = false; erasePending = false; busy = false; task = nil
        let released = protectionError == nil
        // A reconnect may have arrived during the last request or teardown.
        if !Task.isCancelled, observedNetwork?.conflict == false, reconnecting || connectionChanged {
            restoreIfNeeded()
        }
        return released
    }

    private func rememberScope() {
        if !recoveryRequested {
            overview?.settings.updateState { $0.dnsProtectionScope = settings.scope }
        }
    }

    private func waitForConnection() {
        rememberScope()
        waitingForNetwork = true
        busy = false
    }

    private static func describe(_ error: Error) -> String {
        if error is DNSIssue || error is HelperFailure { return error.localizedDescription }
        return String(localized: "无法启动或更新 DNS，请检查配置、内核签名和系统服务版本。", table: "DNS")
    }

    func probe(_ value: String, kind: String = "A", servers: [DNSServer], https: Bool = false,
               draft: DNSSettings? = nil, testingServers: Bool = false) async throws -> [DNSRecord] {
        let name = DNSSettings.clean(value)
        guard !preview else { throw DNSIssue(String(localized: "模拟模式未接管网络，无法执行真实查询。", table: "DNS")) }
        try requireIndependentProbe()
        guard DNSSettings.domain(name), name.contains(".") else { throw DNSIssue(String(localized: "请输入完整域名。", table: "DNS")) }
        let state = try snapshot()
        let context = probeContext
        let cfg: DNSSettings
        if testingServers {
            guard name == "example.com", !servers.isEmpty, servers.allSatisfy({ !$0.address.isEmpty }) else {
                throw DNSIssue(String(localized: "没有可用的测试结果。", table: "DNS"))
            }
            cfg = try measurementSettings(draft ?? settings, network: state)
        } else {
            cfg = protectedDraft(draft ?? settings)
            try cfg.validate()
        }
        guard local?.applying != true else { throw DNSOutletUnavailable() }
        let paths = routeSnapshot
        var request = DNSRequest("probe", config: cfg, network: state, routes: paths)
        request.domain = name; request.kind = kind; request.tests = servers; request.https = https
        let worker = DNSProcess(protectedCore: protectedCore)
        do {
            let result = try await worker.send(request)
            await worker.stop()
            try Task.checkCancellation()
            guard context == probeContext, paths == routeSnapshot, try snapshot() == state,
                  let rows = result.records, !rows.isEmpty,
                  !testingServers || (rows.count == servers.count && rows.allSatisfy { $0.builtinRule != true }) else {
                throw DNSIssue(String(localized: "没有可用的测试结果。", table: "DNS"))
            }
            return rows
        } catch {
            await worker.stop()
            throw DNSIssue(Self.describe(error))
        }
    }
}
