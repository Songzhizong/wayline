import Foundation
import WaylineApplication
import Observation
import WaylineDomain
import WaylineRuntimeAPI

@MainActor @Observable
final class OverviewModel {
    let core: any CoreDefinition.Type
    let personal = PersonalModel()
    let exitIP = ExitInspection()
    var geography: GeographyModel?
    var serviceLibrary: ServiceLibraryModel?
    let ruleApplications: RuleApplications
    let data: DashboardData
    let nodes: NodesViewModel
    var browsing: [String: String] = [:]
    var proxyJump: String?
    var nodeJump: ProxyNode?
    var serviceJump: String?
    struct SubscriptionJump: Equatable {
        let id: UUID
        let token: String?
    }
    var subscriptionJump: SubscriptionJump?
    var ruleJump: UUID?
    var verificationJump: VerificationRequest?
    var connectionJump: UUID?
    let settings: SettingsStore
    struct ExitRequest: Identifiable {
        let id = UUID()
        let profile: String
        let origin: String
        let route: GlobalRoute
        enum Scope { case current, all, nodes }
        var scope: Scope = .current
    }
    var exitRequest: ExitRequest?
    var mode: RoutingMode {
        get {
            if usingFiles && profile.isEmpty && settings.state.mockMode == RoutingMode.rule.rawValue { return .direct }
            return RoutingMode(rawValue: settings.state.mockMode) ?? .rule
        }
        set {
            if usingFiles && profile.isEmpty && newValue == .rule {
                settings.errorMessage = String(localized: "请先选择一份配置。", table: "Overview")
                return
            }
            if newValue == .global {
                switchGlobal(to: profile)
            } else {
                settings.updateState { $0.mockMode = newValue.rawValue }
            }
        }
    }
    var capture: CaptureMode {
        get { CaptureMode(rawValue: settings.settings.captureMode) ?? .system }
        set { settings.selectCapture(newValue) }
    }

    // A verified session keeps its switch while waiting for a network.
    // Effective capture is reported separately by the runtime.
    var acquiringProxy: Bool { local?.capture?.acquiring == true }
    var waitingForProxy: Bool { local?.capture?.waitingForProxy == true }
    var waitingForNetwork: Bool { local?.capture?.waitingForNetwork == true || power.waitingForTUN }

    func waitingForNetwork(_ mode: CaptureMode) -> Bool {
        mode == .system ? local?.capture?.waitingForNetwork == true : power.waitingForTUN
    }

    var systemProxyEnabled: Bool {
        get { settings.isActive(.system) }
        set { setCapture(.system, enabled: newValue) }
    }

    var tunEnabled: Bool {
        get { settings.isActive(.tun) }
        set { setCapture(.tun, enabled: newValue) }
    }

    private func setCapture(_ mode: CaptureMode, enabled: Bool) {
        guard canToggle(mode), enabled != settings.isActive(mode) else { return }
        if !enabled { settings.stopCapture(mode) }
        else if let serviceAccess { serviceAccess.request(.proxy(mode)) }
        else { settings.startCapture(mode) }
    }

    var canChangeCapture: Bool {
        if case .starting = power.phase { return false }
        return !power.stopping && !power.addingCapture && !settings.checkingPorts && settings.portRequest == nil && settings.loadError == nil
    }

    func canToggle(_ mode: CaptureMode) -> Bool {
        if power.restoringTUN { return !power.stopping && settings.isActive(mode) }
        guard canChangeCapture, local?.applying != true else { return false }
        if mode == .tun && local?.switchingDNS == true { return false }
        return !power.localRuntime || (power.supportsSystem && (mode == .system || power.supportsTUN))
    }

    var captureHelp: String {
        if power.localRuntime && !power.supportsTUN {
            return String(localized: "当前版本不支持 TUN。", table: "Overview")
        }
        return String(localized: "系统代理和 TUN 可同时开启，关闭其中一项不会关闭另一项。", table: "Overview")
    }
    private(set) var configurations = [ConfigurationCatalog]()
    private var loading: Task<Void, Never>?
    private(set) var generation = UUID()
    var installation: AppInstallation?
    var serviceAccess: ServiceAccess?

    var canChooseSetupMode: Bool {
        canChangeCapture && !running && !power.capturing && !power.retainingLocal
    }

    var guideChoice: CaptureMode? {
        if power.retainingLocal { return nil }
        if power.usingSystem != power.usingTUN { return power.usingTUN ? .tun : .system }
        return capture
    }

    func saveSetupPreference(_ mode: SetupMode, preferred: CaptureMode?) throws {
        if let preferred, capture != preferred, !settings.update({ $0.captureMode = preferred.rawValue }) {
            throw CocoaError(.fileWriteUnknown)
        }
        try installation?.remember(mode)
    }
    var local: LocalProxy?
    // A listening local proxy does not by itself route system traffic.
    var exitLookupPath: ExitLookupPath? {
        guard let local else { return .system } // Isolated preview fetch.
        guard !power.stopping, !local.applying, local.capture?.uncertain != true else { return nil }
        guard !waitingForNetwork else { return nil }
        let captured = local.capture?.hasLease == true
        switch power.phase {
        case .running:
            guard captured, let revision = local.status?.revision else { return nil }
            return .kernel(revision)
        case .localOnly:
            return !captured && local.status != nil ? .system : nil
        case .stopped:
            return !captured && local.status == nil ? .system : nil
        case .starting, .failed:
            return nil
        }
    }

    var runtimeNotice: String {
        guard let local else { return String(localized: "模拟 · 未接管网络", table: "Overview") }
        guard let capture = local.capture else { return String(localized: "未接管系统网络") }
        if power.waitingForTUN && !capture.uncertain {
            if capture.waitingForNetwork { return String(localized: "系统代理和 TUN 等待网络", table: "Runtime") }
            if power.restoringTUN || power.tunWait == .remount { return String(localized: "正在恢复 TUN", table: "Runtime") }
            return String(localized: "TUN 等待网络", table: "Runtime")
        }
        return capture.activeNotice
    }
    func traffic(_ tick: Int) -> (down: Double, up: Double) {
        local?.rate(tick) ?? data.traffic(tick)
    }

    func currentTraffic(at date: Date) -> (down: Double, up: Double) {
        guard let started, date >= started, date >= (trafficClearedAt ?? started) else { return (0, 0) }
        let tick = Int(date.timeIntervalSince(started))
        return local?.latestRate(at: tick) ?? data.traffic(tick)
    }

    private var usingFiles = false
    private(set) var recentProfiles: [UUID] = []

    var current: ConfigurationCatalog? { configurations.first { $0.key == profile } }
    private(set) var referenceIssues = [UUID: String]()
    var choices: [String] {
        usingFiles ? [""] + configurations.filter { $0.eligible && referenceIssues[$0.id] == nil }.map(\.key) : data.profiles.keys.sorted()
    }
    func label(_ key: String) -> String {
        if !usingFiles { return key }
        return configurations.first { $0.key == key }?.label ?? (key.isEmpty ? String(localized: "无当前配置", table: "Overview") : String(localized: "配置不可用"))
    }
    var profile: String {
        get {
            let key = settings.state.mockProfile
            return usingFiles && UUID(uuidString: key) == nil ? "" : key
        }
        set {
            guard choices.contains(newValue), newValue != profile else { return }
            if mode == .global && !newValue.isEmpty {
                switchGlobal(to: newValue)
                return
            }
            settings.updateState {
                $0.mockProfile = newValue
                if newValue.isEmpty { $0.mockMode = RoutingMode.direct.rawValue }
            }
        }
    }
    var global: GlobalRoute { route(for: profile, pin: settings.state.globalExits?[profile]) }

    private func route(for key: String, pin: String?) -> GlobalRoute {
        let source = configurations.first { $0.key == key }
        let selection: ProxySelection
        if key == profile {
            selection = proxies
        } else {
            let groups = usingFiles ? source?.preview(in: configurations, personal: personal.catalog).groups : data.groups[key]
            selection = ProxySelection(profile: key, groups: (groups ?? []) + personal.groups, state: settings.state)
        }
        return GlobalRoute(selection: selection, sources: configurations, library: personal.catalog,
                           primary: usingFiles ? source?.defaultOutlet : "group:" + Policy.primary.rawValue, pin: pin)
    }

    func globalID(for member: ProxyMember) -> String? {
        if member.id.hasPrefix("wl_pick_") || member.id.contains(":member:") { return nil }
        if let owner = personal.catalog?.dynamicOwners[member.id] {
            return configurations.first { $0.id == owner }?.node(named: member.name)?.id
        }
        return member.id
    }

    func requestExit(_ route: GlobalRoute, scope: ExitRequest.Scope = .current) {
        exitRequest = ExitRequest(profile: route.profile, origin: profile, route: route, scope: scope)
    }

    private func switchGlobal(to key: String) {
        let candidate = route(for: key, pin: settings.state.globalExits?[key])
        guard candidate.result.usable else { requestExit(candidate); return }
        commit(candidate)
    }

    @discardableResult
    func chooseExit(_ pin: String?, for key: String, from origin: String) -> Bool {
        guard profile == origin, key == profile || choices.contains(key) else { return false }
        let candidate = route(for: key, pin: pin)
        guard candidate.result.usable else { return false }
        commit(candidate)
        return true
    }

    private func commit(_ route: GlobalRoute) {
        if route.profile != profile {
            configuredGroups = route.selection.groups.filter { !$0.id.hasPrefix("personal:") }
        }
        settings.updateState { _ = route.apply(to: &$0) }
    }

    private(set) var configuredGroups = [ProxyGroup]() {
        didSet { providerGroups.removeAll() }
    }
    var providerGroups = [String: ProxyGroup]()
    private(set) var configurationNotice: String?

    var primaryID: String {
        if !usingFiles { return Policy.primary.rawValue }
        return current?.primary ?? (configuredGroups.count == 1 ? configuredGroups[0].id : "")
    }

    var subscriptionImpactContext: SubscriptionImpactContext {
        .init(library: personal.value, document: personal.document, sources: configurations, favorites: nodes.favorites,
              profile: profile, state: settings.state, paused: personal.paused, global: mode == .global,
              unavailable: personal.failure != nil || personal.busy)
    }

    func connect(_ store: SubscriptionStore) {
        nodes.completedBatch = { [weak self, weak store] results, date in
            guard let self, let store else { return }
            do { try await store.recordCheck(results, date: date, catalogs: configurations) }
            catch { store.errorMessage = String(localized: "检测已完成，未能保存检测快照。", table: "Subscriptions") }
        }
        store.impactContext = { [weak self] in self?.subscriptionImpactContext ?? .init(unavailable: true) }
        guard store.canLoadDocuments || local != nil else { return }
        usingFiles = true
        store.resourceBlocker = { [weak self, weak store] token in
            guard let self, let store, store.items.filter({ $0.cacheID != nil }).allSatisfy({ item in
                configurations.contains { $0.id == item.id && $0.version == item.cacheID && $0.revision == store.revisions[item.id, default: 0] }
            }) else { return String(localized: "请等待配置载入后再删除资源。", table: "Overview") }
            if mode == .global && global.protects(token) { return String(localized: "此资源正在用作全局出口，请先更换出口或切换模式。", table: "Overview") }
            if let owner = configurations.first(where: { $0.savedLinks.uses(token) || $0.savedLinks.uses("group:" + token) }) {
                return String(localized: "「\(owner.label)」仍在使用此资源，请先调整关联规则或策略组。", table: "Overview")
            }
            return nil
        }
        store.configurationBlocker = { [weak self, weak store] id in
            guard let self else { return String(localized: "请等待配置加载。", table: "Overview") }
            guard let store, store.items.filter({ $0.cacheID != nil && $0.id != id }).allSatisfy({ item in
                configurations.contains { $0.id == item.id && $0.version == item.cacheID && $0.revision == store.revisions[item.id, default: 0] }
            }) else { return String(localized: "请等待其余配置载入后再删除。", table: "Overview") }
            if profile == id.uuidString { return String(localized: "请先切换或清除当前配置。", table: "Overview") }
            if mode == .global, global.target?.hasPrefix(id.uuidString + ":") == true {
                return String(localized: "全局出口正在使用此配置，请先更换出口或切换模式。", table: "Overview")
            }
            if let other = configurations.first(where: { $0.id != id && $0.savedLinks.dependencies.contains(id) }) {
                return String(localized: "「\(other.label)」仍使用此配置，请先调整关联规则、节点来源或组成员。", table: "Overview")
            }
            return nil
        }
        observeCatalog(store)
    }

    // Persisted DNS choices may need a node outside the active profile.
    var dnsOutlets = Set<String>()
    private struct CompositionInput: Equatable {
        let dnsOutlets: Set<String>
        let proxy: ProxySettings
        let bypass: BypassSettings?
        let listenerAccessGeneration: UInt64
        let kernel: KernelSettings
        let items: [Subscription]
        let revisions: [UUID: Int]
        let profile, mode: String
        let pin: String?
        let selections, shared: [String: String]?
        let personal: UUID?
        let library: UUID
        let ruleRevision: UUID
        let serviceRevision: UUID?
        let paused, failed, inaccessible: Bool
    }
    @ObservationIgnored private var lastInput: CompositionInput?
    private var pendingChoices = [String: [String: String]]()

    var requestedGroups: Set<String> {
        Set(pendingChoices.filter { $0.key == profile || $0.key == "personal" }.flatMap { $0.value.keys })
    }

    var choiceFailure: String?
    private var restoredDefaults = Set<String>()

    var selectionNotice: String? {
        guard running else { return nil }
        let live = proxies
        let results = live.groups.compactMap { group -> String? in
            guard restoredDefaults.contains(group.id) else { return nil }
            return group.name + " · " + live.selectionLabel(group)
        }
        guard !results.isEmpty else { return nil }
        return String(localized: "原手选成员已移除，已恢复默认选择。", table: "Nodes") + " " + results.joined(separator: " / ")
    }

    func reconcileChoices(_ status: RuntimeStatus) {
        guard status.profile == profile, !status.removedChoices.isEmpty else { return }
        let removed = status.removedChoices.filter { id, member in
            pendingChoices[profile]?[id] == nil && settings.state.mockSelections[profile]?[id] == member
        }
        guard !removed.isEmpty else { return }
        let live = proxies
        settings.updateState { live.clearRemoved(removed, state: &$0) }
        restoredDefaults.formUnion(removed.keys)
    }

    private var desiredState: SessionState {
        var state = settings.state
        for (scope, choices) in pendingChoices {
            state.mockSelections[scope, default: [:]].merge(choices) { _, latest in latest }
        }
        return state
    }

    func finishChoices(verified: Bool) {
        guard !pendingChoices.isEmpty else { return }
        if verified {
            let accepted = pendingChoices.filter { $0.key == profile || $0.key == "personal" }
            guard !accepted.isEmpty else { return }
            let live = proxies
            if settings.saveChoice({ state in
                for choices in accepted.values {
                    for (id, member) in choices { live.choose(member, in: id, state: &state) }
                }
            }) {
                restoredDefaults.subtract(requestedGroups)
            }
            // On write failure dropping the pending overlay recomposes the saved graph.
            for scope in accepted.keys { pendingChoices[scope] = nil }
        } else {
            pendingChoices.removeAll()
        }
    }
    private struct PreviewInput: Equatable {
        let sources: [UUID]
        let personal: UUID?
        let profile: String
    }
    @ObservationIgnored private var previewCache: (input: PreviewInput, result: ConfigurationCatalog.Preview?)?
    @ObservationIgnored private var ruleCache: ConfigurationRules?
    private(set) var effective: EffectiveConfiguration?
    @ObservationIgnored var checkedConfiguration: ((ConfigurationComposer.Issue?) -> Void)?
    private(set) var compositionIssue: ConfigurationComposer.Issue?

    func isCurrent(_ revision: UUID, store: SubscriptionStore) -> Bool {
        revision == generation && compositionInput(store) == lastInput
    }

    private func compositionInput(_ store: SubscriptionStore) -> CompositionInput {
        let state = desiredState
        return CompositionInput(dnsOutlets: dnsOutlets, proxy: settings.settings.proxy, bypass: power.supportsTUN ? settings.settings.bypass : nil, listenerAccessGeneration: settings.listenerAccessGeneration, kernel: settings.settings.kernel.runtimeSettings, items: store.items, revisions: store.revisions, profile: state.mockProfile,
                                mode: state.mockMode, pin: state.globalExits?[profile],
                                selections: state.mockSelections[profile], shared: state.mockSelections["personal"],
                                personal: personal.catalog?.snapshotID, library: personal.value.revision,
                                ruleRevision: personal.value.ruleSet.revision, serviceRevision: personal.value.services.revision,
                                paused: personal.paused, failed: store.loadFailed, inaccessible: personal.failure != nil)
    }

    func refreshServicePlan(_ store: SubscriptionStore) {
        updateComposition(compositionInput(store), store: store)
    }

    func servicePlan(_ library: PersonalLibrary, sources: SubscriptionStore) async throws -> EffectiveConfiguration {
        guard let catalog = personal.catalog, catalog.revision == library.revision, personal.failure == nil,
              !personal.busy, let input = lastInput, isCurrent(generation, store: sources) else { throw SourceIssue.stale }
        return try await makePlan(library, catalog: catalog, input: input, store: sources, token: generation)
    }

    private func makePlan(_ library: PersonalLibrary, catalog: PersonalCatalog, input: CompositionInput,
                          store: SubscriptionStore, token: UUID) async throws -> EffectiveConfiguration {
        let active = current, result = previewCache?.result
        let selectedMode = self.mode
        let route = GlobalRoute(selection: selection(desiredState, display: false), sources: configurations, library: catalog,
                                primary: active?.defaultOutlet, pin: input.pin)
        if let active, mode == .rule, ruleCache?.matches(active) != true,
           let item = input.items.first(where: { $0.id == active.id }) {
            let doc = try await store.document(for: item, cacheForEditing: false)
            try Task.checkCancellation()
            let index = try await Task.detached { try ConfigurationRules(doc) }.value
            guard !Task.isCancelled, generation == token else { throw CancellationError() }
            guard index.matches(active) else { throw SourceIssue.stale }
            ruleCache = index
        }
        if active?.id != ruleCache?.source { ruleCache = nil }
        let rules = ruleCache
        return try await Task.detached {
            try ConfigurationComposer.compose(route: route, preview: result, rules: rules,
                library: library, personal: catalog, paused: input.paused, mode: selectedMode,
                measurementNodes: DNSOutlet.additional(input.dnsOutlets, in: route.sources,
                                                      personal: catalog, selection: route.selection))
        }.value
    }

    private func observeCatalog(_ store: SubscriptionStore) {
        let input = withObservationTracking {
            compositionInput(store)
        } onChange: { [weak self, weak store] in
            Task { @MainActor in
                if let self, let store { self.observeCatalog(store) }
            }
        }
        updateComposition(input, store: store)
    }

    private func updateComposition(_ input: CompositionInput, store: SubscriptionStore) {
        // Session state also changes on selection history, layout and power updates. Re-arm observation
        // without invalidating an in-flight composition for these unrelated changes.
        guard input != lastInput else { return }
        if let old = lastInput,
           !old.items.elementsEqual(input.items, by: { $0.id == $1.id && $0.cacheID == $1.cacheID }) ||
           old.revisions != input.revisions ||
           old.failed != input.failed || !old.kernel.hasSameMeasurementSettings(as: input.kernel) {
            nodes.clearDelays()
        } else if let old = lastInput, old.profile != input.profile {
            // A late response cannot describe the newly selected profile.
            nodes.cancelMeasurement()
        }
        if let previous = lastInput?.profile, previous != input.profile, let id = UUID(uuidString: previous) {
            restoredDefaults.removeAll()
            choiceFailure = nil
            pendingChoices[previous] = nil
            recentProfiles = [id] + recentProfiles.filter { $0 != id }.prefix(1)
        }
        lastInput = input
        generation = UUID()
        effective = nil
        compositionIssue = nil
        local?.configurationChanged()
        guard loading == nil else { return }
        loading = Task { [weak self] in
            guard let self else { return }
            defer { loading = nil }
            repeat {
                let token = generation
                guard let latest = lastInput else { return }
                await compose(latest, store: store, token: token)
                if generation == token, effective != nil || compositionIssue != nil {
                    await local?.schedule(generation: token)?.value
                }
                if generation == token { return }
            } while !Task.isCancelled
        }
    }

    private func compose(_ input: CompositionInput, store: SubscriptionStore, token: UUID) async {
        let library = personal.value
        let catalog = personal.catalog
        let cached = configurations
        var all = [ConfigurationCatalog]()
        for item in input.items where item.cacheID != nil && !input.failed {
            guard generation == token else { return }
            let label = store.displayLabel(for: item)
            if let old = cached.first(where: { $0.id == item.id && $0.version == item.cacheID && $0.label == label && $0.revision == input.revisions[item.id, default: 0] }) {
                all.append(old)
            } else if let catalog = try? await store.catalog(for: item) {
                all.append(catalog)
            }
        }
        guard !Task.isCancelled, generation == token else { return }
        let sourceIDs = all.map(\.snapshotID)
        let previewInput = PreviewInput(sources: sourceIDs, personal: catalog?.snapshotID, profile: profile)
        if previewCache?.input.sources != sourceIDs || previewCache?.input.personal != previewInput.personal {
            let issues = await Task.detached { [all] in
                ConfigurationCatalog.referenceIssues(in: all, personal: catalog)
            }.value
            guard !Task.isCancelled, generation == token else { return }
            previewCache = nil
            if referenceIssues != issues { referenceIssues = issues }
        }
        if configurations.map(\.snapshotID) != sourceIDs { configurations = all }
        let issues = referenceIssues
        if !input.profile.isEmpty && UUID(uuidString: input.profile) == nil {
            if !running, let first = all.first(where: { $0.eligible && issues[$0.id] == nil && ($0.nodes.count > 0 || $0.primary != nil) }) {
                profile = first.key
                if profile == first.key { return }
            }
        }
        let active = current
        let result: ConfigurationCatalog.Preview?
        if let cached = previewCache, cached.input == previewInput {
            result = cached.result
        } else {
            result = await Task.detached { [all] in active?.preview(in: all, personal: catalog) }.value
            guard !Task.isCancelled, generation == token else { return }
            previewCache = (previewInput, result)
        }
        let groups = result?.groups ?? []
        if !configuredGroups.elementsEqual(groups, by: { $0 === $1 }) { configuredGroups = groups }
        configurationNotice = mode == .rule ? (active.flatMap { issues[$0.id] } ?? result?.issues.first) : nil
        if input.inaccessible {
            compositionIssue = .library
            checkedConfiguration?(.library)
            return
        }
        guard let catalog, catalog.revision == library.revision else { return }
        do {
            let output = try await makePlan(library, catalog: catalog, input: input, store: store, token: token)
            guard !Task.isCancelled, generation == token else { return }
            effective = output
            checkedConfiguration?(nil)
        } catch {
            guard !Task.isCancelled, generation == token else { return }
            compositionIssue = error as? ConfigurationComposer.Issue ?? .configuration
            checkedConfiguration?(compositionIssue)
        }
    }
    let connections: ConnectionStore
    let power: PowerSession
    let checks = ServiceChecks()
    var trafficClearedAt: Date? { didSet { local?.resetTraffic() } }
    var started: Date? { power.started }

    init(core: any CoreDefinition.Type, data: DashboardData, nodes: NodesViewModel, connections: ConnectionStore, power: PowerSession, settings: SettingsStore, ruleApplications: RuleApplications) {
        self.core = core
        self.ruleApplications = ruleApplications
        self.connections = connections
        self.power = power
        self.data = data
        self.nodes = nodes
        self.settings = settings
        nodes.personal = personal
        nodes.globalTestAddress = { [weak settings] in settings?.settings.kernel.speedTest.effectiveURL ?? KernelSettings.SpeedTest.defaultURL }
        personal.invalidateDelays = { [weak nodes] in nodes?.clearPersonalDelays() }

    }

    var statusTitle: String { runtimeStatus.title }

    var runtimeStatus: WaylineStatus {
        if power.stopping { return .init(String(localized: "停止中"), .progress) }
        if let capture = local?.capture, capture.recoveryNeedsAttention {
            return .init(capture.activeNotice, .warning)
        }
        if acquiringProxy { return .init(String(localized: "正在接管", table: "Runtime"), .progress) }
        if waitingForProxy {
            return .init(String(localized: "等待恢复接管", table: "Runtime"), .warning)
        }
        if waitingForNetwork {
            if power.restoringTUN || power.tunWait == .remount { return .init(String(localized: "正在恢复 TUN", table: "Runtime"), .progress) }
            return .init(String(localized: "等待网络连接", table: "Runtime"), .warning)
        }
        if local?.applying == true { return .init(String(localized: "正在应用配置", table: "Overview"), .progress) }
        if local?.message != nil && running { return .init(String(localized: "请检查运行状态", table: "Overview"), .warning) }
        if let block = settings.startBlock, !block.issues.isEmpty {
            return .init(running ? block.title + String(localized: "，当前会话保持运行", table: "Overview") : String(localized: "启动受阻"), .warning)
        }
        if let block = settings.portBlock {
            if case .switchTo = block.target { return .init(String(localized: "切换受阻", table: "Overview"), .warning) }
            if block.target == .restart { return .init(String(localized: "重启受阻", table: "Overview"), .warning) }
            if power.phase == .localOnly { return .init(String(localized: "接管受阻", table: "Overview"), .warning) }
            return .init(String(localized: "启动受阻"), .warning)
        }
        if settings.checkingPorts { return .init(String(localized: "检测端口中"), .progress) }
        if settings.awaitingStart { return .init(String(localized: "等待确认", table: "Overview"), .warning) }
        return power.phase.badgeStatus
    }

    var powerAction: String {
        if settings.checkingPorts { return String(localized: "取消检测") }
        if power.localRuntime && !power.supportsSystem {
            if power.retainingLocal { return running ? String(localized: "停止本地代理") : String(localized: "取消启动") }
            return String(localized: "启动本地代理")
        }
        if power.capturing { return String(localized: "关闭接管", table: "Overview") }
        if settings.portBlock != nil { return String(localized: "重新检测") }
        if power.phase == .stopped || power.phase == .localOnly { return String(localized: "开启\(capture.localizedTitle)接管", table: "Overview") }
        return power.phase.action
    }

    var running: Bool { started != nil }
    func measurementTargets(_ test: KernelSettings.SpeedTest) -> [ProxyNode] {
        let proxies = self.proxies
        let selected = Set(proxies.groups.compactMap { proxies.resolved($0.id)?.node?.id })
        let pool = local == nil ? nodes.nodes : proxies.groups.flatMap { $0.members.compactMap(\.node) }
        var seen = Set<String>()
        return pool.filter { seen.insert($0.id).inserted }.filter { node in
            switch test.scope {
            case .profile: selected.contains(node.id)
            case .all: true
            case .favorites: nodes.favorites.contains(node.id)
            }
        }
    }

    func togglePower() {
        guard let serviceAccess, power.supportsSystem, !power.capturing, canChangeCapture,
              !power.failedLocalStart, settings.startBlock?.target != .local else {
            settings.togglePower()
            return
        }
        switch settings.portBlock?.target {
        case .local, .restart, .switchTo: settings.togglePower()
        case .activate(let mode): serviceAccess.request(.proxy(mode))
        case .capture, nil: serviceAccess.request(.proxy(capture))
        }
    }

    var proxies: ProxySelection { selection(settings.state) }

    private func selection(_ state: SessionState, display: Bool = true) -> ProxySelection {
        let key = profile
        let prefix = key + ":"
        let groups = usingFiles ? (key.isEmpty ? [] : configuredGroups.filter { $0.id.hasPrefix(prefix) }) : data.groups[key] ?? []
        let visible = display ? groups.map { providerGroups[$0.id] ?? $0 } : groups
        return ProxySelection(profile: key, groups: visible + personal.groups, state: state)
    }

    func select(_ member: ProxyMember, in group: ProxyGroup, using snapshot: ProxySelection) {
        guard snapshot.profile == profile else { return }
        let live = proxies
        guard !power.stopping else { return }
        guard live.canChoose(member.id, in: group.id, state: settings.state) else {
            choiceFailure = RuntimeFailure.providerSelection.localizedDescription
            return
        }
        choiceFailure = nil
        if local == nil || !running {
            if settings.saveChoice({ live.choose(member.id, in: group.id, state: &$0) }) {
                restoredDefaults.remove(group.id)
            }
            return
        }
        let scope = live.scope(for: group.id)
        guard desiredState.mockSelections[scope]?[group.id] != member.id else { return }
        pendingChoices[scope, default: [:]][group.id] = member.id
    }

    func exit(_ policy: Policy) -> ProxyMember? {
        if policy == .primary, mode == .global {
            if case .available(let value) = global.result { return value }
            return nil
        }
        if policy == .primary, let id = current?.defaultOutlet, !id.hasPrefix("group:") { return global.member(id) }
        return proxies.resolved(policy == .primary ? primaryID : policy.rawValue)
    }

    var connectionCount: Int { running ? ConnectionFilter().tabCount(connections.active) : 0 }
}
