import Foundation
import Observation
import WaylineDomain

public struct SettingsFileChanged: LocalizedError {
    public let file: URL
    public init(file: URL) { self.file = file }

    public var errorDescription: String? {
        String(localized: "磁盘上的 settings.json 已发生变化。为避免覆盖外部修改，本次更改未保存。", table: "Settings")
    }
}

public enum SettingsReadFailure: Error {
    case incompatible
    case damaged(Data)
}

public protocol SettingsRecoveryRepository: SettingsRepository {
    func recover(_ settings: AppSettings, login: ProxyLogin?, replacing original: Data) throws -> URL
}

public protocol SettingsRepository: Sendable {
    func saveSettings(_ settings: AppSettings, login: ProxyLogin?, replacing expected: AppSettings) throws
    func verifySettings(_ expected: AppSettings) throws
    func loadSettings() throws -> AppSettings
    func loadState() throws -> SessionState
    func saveSettings(_ settings: AppSettings, login: ProxyLogin?) throws
    func saveState(_ state: SessionState) throws
    func login(_ id: UUID) throws -> ProxyLogin
    func login(_ id: UUID, interactive: Bool) throws -> ProxyLogin
    var needsCredentialCleanup: Bool { get }
    func retryCredentialCleanup()
}

extension SettingsRepository {
    public func verifySettings(_ expected: AppSettings) throws {
        guard try loadSettings() == expected else { throw CocoaError(.fileWriteUnknown) }
    }

    public var needsCredentialCleanup: Bool { false }
    public func retryCredentialCleanup() {}
    public func login(_ id: UUID, interactive: Bool) throws -> ProxyLogin {
        guard interactive else { throw CredentialFailure.unavailable }
        return try login(id)
    }

    public func saveSettings(_ settings: AppSettings, login: ProxyLogin?, replacing expected: AppSettings) throws {
        try saveSettings(settings, login: login)
    }
}

@Observable @MainActor
public final class SettingsStore {
    private let repository: (any SettingsRepository)?
    public private(set) var settings = AppSettings() {
        didSet {
            if oldValue.proxy.lanCredentialID != settings.proxy.lanCredentialID || (oldValue.proxy.allowLan && !settings.proxy.allowLan) {
                listenerAccessGeneration &+= 1
                listenerAccessRevoked?()
            }
            issues = settings.parameterIssues()
        }
    }
    public private(set) var listenerAccessGeneration: UInt64 = 0
    @ObservationIgnored public var listenerAccessRevoked: (() -> Void)?
    public private(set) var issues: [ParameterIssue] = []
    @ObservationIgnored public var logEvent: ((ApplicationEvent) -> Void)?
    @ObservationIgnored public var stateChanged: ((SessionState, SessionState) -> Void)?
    public private(set) var state = SessionState()
    @ObservationIgnored private var unsavedBaseline: SessionState?
    public private(set) var loadError: String?
    private var damaged: Data?
    public var canRecover: Bool { damaged != nil && repository is any SettingsRecoveryRepository }
    public private(set) var archivedFile: URL?
    public func dismissRecoveryNotice() { archivedFile = nil }
    public var awaitingStart: Bool { portRequest != nil && portRequest != .selectSystem }
    public enum StartupNotice: Sendable {
        case interrupted, missingListener, historyUnavailable

        public var message: String {
            switch self {
            case .interrupted: String(localized: "上次未正常退出，本次已暂停自动恢复。", table: "Settings")
            case .missingListener: String(localized: "没有启用的本地端口，未启动本地代理。", table: "Settings")
            case .historyUnavailable: String(localized: "无法安全记录运行状态，本次已暂停自动恢复。", table: "Settings")
            }
        }
    }
    public private(set) var startupNotice: StartupNotice?
    public private(set) var storageFailure: WriteFailure?
    public var errorMessage: String? {
        get { storageFailure?.message }
        set { storageFailure = newValue.map { WriteFailure(field: nil, message: $0) } }
    }
    private var previewLogin: ProxyLogin?
    public private(set) var stateReadable = true
    private let portInspector: PortInspector?
    @ObservationIgnored private var portRequestNumber: UInt64 = 0
    public var runningListeners: ListenerPorts?
    private var runningAuthenticated = false

    public func publishListeners(_ live: ProxySettings?) {
        runningAuthenticated = live?.lanCredentialID != nil
        runningListeners = live.map(ListenerPorts.init)
    }

    public enum LANState { case off, waiting, paused, authenticated, open }

    public var lanState: LANState {
        if runningListeners?.allowLan == true {
            return runningAuthenticated ? .authenticated : .open
        }
        guard settings.proxy.allowLan else { return .off }
        if case .failed = credentialStatus { return .paused }
        return .waiting
    }

    // Saved intent survives an unreadable credential. Only the runtime is narrowed.
    public var runtimeSettings: AppSettings {
        var value = settings
        if value.proxy.lanCredentialID != nil, case .failed = credentialStatus {
            value.proxy.allowLan = false
            value.proxy.credentialID = nil
        }
        return value
    }
    private var portResults = PortResults()

    public func latestPorts(for plan: ListenerPorts?) -> PortReport? {
        guard let plan else { return nil }
        return portResults.latest(for: plan)
    }

    // Snapshots are for display only. Each operation performs its own bind checks.
    @discardableResult
    public func inspectPorts(_ plan: ListenerPorts, suggest: Bool = false) async -> PortReport? {
        guard let portInspector, !plan.enabled.isEmpty, !Task.isCancelled else { return nil }
        portRequestNumber += 1
        let request = portRequestNumber
        var report = await portInspector.inspect(plan, suggest: suggest)
        if let owned = runningListeners {
            var results = report.results
            var suggestions = report.suggestions
            for kind in plan.enabled where owned.enabled.contains(kind) && owned.ports[kind] == plan.ports[kind] && results[kind] == .occupied {
                results[kind] = .available
                suggestions[kind] = nil
            }
            report = PortReport(listeners: plan, results: results, suggestions: suggestions)
        }
        guard !Task.isCancelled else { return nil }
        portResults.publish(report, request: request, saved: ListenerPorts(settings.proxy))
        if let block = portBlock, block.report.failedListener == nil, block.report.listeners == plan,
           let latest = latestPorts(for: plan), latest.results != block.report.results {
            if latest.issues.isEmpty {
                // Keep the original action available for explicit retry, without starting it.
                portBlock = nil
                startBlock = checkStart(block.target, automatic: true)
                if startBlock?.issues.isEmpty == true { logEvent?(.startupReady) }
            } else {
                portBlock = PortBlock(target: block.target, report: latest)
            }
        }
        return report
    }

    public enum StartTarget: Equatable, Sendable { case capture, local, restart, switchTo(CaptureMode), activate(CaptureMode) }

    public struct StartBlock: Identifiable, Sendable {
        public let id = UUID()
        public let target: StartTarget
        public let title: String
        public let issues: [ParameterIssue]
        public let automatic: Bool
        public var retryTitle: String {
            switch target {
            case .activate(let mode): String(localized: "重新检查并开启", table: "Settings") + mode.rawValue
            case .capture: String(localized: "重新检查并启动", table: "Settings")
            case .local: String(localized: "重新检查并启动本地代理", table: "Settings")
            case .switchTo(let mode): String(localized: "重新检查并切换到", table: "Settings") + mode.rawValue
            case .restart: String(localized: "重新检查并重启", table: "Settings")
            }
        }
        public var detail: String {
            let preview = issues.prefix(3).map(\.message).joined(separator: "\n")
            return preview + (issues.count > 3 ? String(localized: "\n另有 \(issues.count - 3) 项问题。", table: "Settings") : "")
        }
    }

    private let services: @Sendable () throws -> [ProxyNetworkService]
    private var automaticStart = false
    public private(set) var startBlock: StartBlock? {
        didSet {
            guard let block = startBlock else { return }
            if block.issues.isEmpty {
                if oldValue?.issues.isEmpty == false { logEvent?(.startupReady) }
            } else if oldValue?.target != block.target || oldValue?.issues != block.issues {
                logEvent?(.startupBlocked)
            }
        }
    }
    public func dismissStartBlock() {
        if startBlock?.target == .local { startupNotice = nil }
        startBlock = nil
    }

    public func retryStart() {
        guard let target = startBlock?.target else { return }
        startBlock = nil
        switch target {
        case .local: startLocal()
        case .capture: preflight(.capture)
        case .activate(let mode): startCapture(mode)
        case .switchTo(let mode): selectCapture(mode)
        case .restart: restartPower()
        }
    }

    private func permits(_ target: StartTarget) -> Bool {
        let result = checkStart(target, automatic: automaticStart)
        guard !result.issues.isEmpty else { return true }
        startBlock = result
        return false
    }

    private func captureMode(for target: StartTarget) -> CaptureMode? {
        switch target {
        case .activate(let mode), .switchTo(let mode): mode
        case .local: nil
        case .restart where power?.retainingLocal == true: nil
        default: CaptureMode(rawValue: settings.captureMode)
        }
    }

    private func requiresListener(_ target: StartTarget) -> Bool {
        settings.proxy.hasListener || captureMode(for: target) == .system
    }

    private func checkStart(_ target: StartTarget, automatic: Bool) -> StartBlock {
        let local = target == .local || (target == .restart && power?.retainingLocal == true)
        let mode = captureMode(for: target)
        var problems = issues.filter { $0.blocks(mode) }
        if power?.supportsSystem == true, !local {
            if case .switchTo = target, power?.capturing == true {
                problems.append(.init(.capture, String(localized: "请先停止接管，再切换接管方式。", table: "Settings"), .capture))
            }
            if mode == .tun {
                if power?.supportsTUN != true || (automatic && target == .capture) {
                    problems.append(.init(.capture, String(localized: "基础 TUN 仅支持手动开启。", table: "Settings"), .tun))
                } else if settings.tun != TUNSettings() || !settings.kernel.interfaceName.isEmpty {
                    problems.append(.init(.capture, String(localized: "基础 TUN 只支持默认 TUN 参数和自动选择出站网卡。", table: "Settings"), .tun))
                } else if !settings.proxy.hasListener {
                    problems.append(.init(.ports, String(localized: "请至少启用一个本地监听端口。", table: "Settings"), .tun))
                }
            }
        }
        if local && !settings.proxy.hasListener {
            problems.append(.init(.ports, String(localized: "请至少启用一个本地监听端口。", table: "Settings"), .all))
        }
        if !local && mode == nil, let invalid = issues.first(where: { $0.id == .capture }) {
            problems.append(invalid)
        }
        let system = settings.systemProxy
        if !local, mode == .system, !system.automatic, !system.serviceIDs.isEmpty {
            do {
                let available = try services().map(\.id)
                if Set(system.serviceIDs).isDisjoint(with: available) {
                    problems.append(.init(.services, String(localized: "已选网络服务均不可用，请重新选择。", table: "Settings"), .system))
                }
            } catch {
                problems.append(.init(.services, String(localized: "无法读取网络服务，请重新检测。", table: "Settings"), .system))
            }
        }
        let name = local ? String(localized: "本地代理") : mode.map { NSLocalizedString($0.rawValue, comment: "") } ?? String(localized: "代理")
        let title = switch target {
        case .switchTo: String(localized: "无法切换到\(name)", table: "Settings")
        case .restart: String(localized: "无法重启\(name)", table: "Settings")
        default: String(localized: "无法启动\(name)", table: "Settings")
        }
        return StartBlock(target: target, title: title, issues: problems, automatic: automatic)
    }

    public struct PortBlock: Identifiable, Sendable {
        public let id = UUID()
        public let target: StartTarget
        public let report: PortReport
    }
    public private(set) var portBlock: PortBlock? {
        didSet {
            guard let block = portBlock else { return }
            if block.target != oldValue?.target || block.report.listeners != oldValue?.report.listeners ||
                block.report.results != oldValue?.report.results { logEvent?(.portBlocked) }
        }
    }
    public private(set) var checkingPorts = false
    @ObservationIgnored private var pendingCheck: Task<Void, Never>?
    private weak var power: PowerSession?
    public enum PortRequest: Sendable { case selectSystem, start, startSystem }
    public var portRequest: PortRequest?

    public func attach(_ session: PowerSession) {
        power = session
        if let mode = CaptureMode(rawValue: settings.captureMode) { session.previewCapture(mode) }
    }

    public enum StartupTiming: Sendable { case immediate, afterAuthorization, disabled }

    private struct StartupHistory {
        let cleanExit: Bool?
        let lastProxyState: SessionState.ProxyState?
        let marked: Bool
    }
    @ObservationIgnored private var deferredStartup: StartupHistory?

    func beginSession(timing: StartupTiming = .immediate) {
        let previous = state
        if !stateReadable { logEvent?(.stateReadFailed) }
        if previous.cleanExit == false && settings.general.proxyStartup != .restorePrevious { logEvent?(.previousExit) }
        // Mark the session before starting the engine. Only a normal exit may mark it clean.
        let marked = updateState { $0.cleanExit = false }
        guard loadError == nil, power?.phase == .stopped else { return }
        let history = StartupHistory(cleanExit: previous.cleanExit, lastProxyState: previous.lastProxyState, marked: marked)
        switch timing {
        case .immediate: applyStartup(history)
        case .afterAuthorization: deferredStartup = history
        case .disabled: break
        }
    }

    public func cancelDeferredStartup() { deferredStartup = nil }

    public func completeAuthorization() {
        guard let history = deferredStartup else { return }
        deferredStartup = nil
        guard loadError == nil, power?.phase == .stopped, !checkingPorts, portRequest == nil else { return }
        applyStartup(history)
    }

    private func applyStartup(_ previous: StartupHistory) {
        automaticStart = true
        defer { automaticStart = false }
        if power?.supportsSystem == true && settings.general.proxyStartup == .automatic {
            guard previous.marked else { startupNotice = .historyUnavailable; return }
            guard previous.cleanExit != false else { startupNotice = .interrupted; return }
        }
        switch settings.general.proxyStartup {
        case .stopped: break
        case .automatic where power?.localRuntime == true && power?.supportsSystem != true: break
        case .automatic: logEvent?(.startupAuto); togglePower()
        case .localOnly: logEvent?(.startupLocal); startLocal()
        case .restorePrevious:
            guard previous.marked else { startupNotice = .historyUnavailable; return }
            guard previous.cleanExit != false else { startupNotice = .interrupted; return }
            guard previous.cleanExit == true else { return }
            switch previous.lastProxyState {
            case .running where power?.localRuntime == true && power?.supportsSystem != true: break
            case .running:
                logEvent?(.startupRestore)
                if power?.supportsSystem == true { preflight(.activate(.system)) }
                else { togglePower() }
            case .tun, .systemAndTUN:
                guard power?.supportsSystem == true else { return }
                logEvent?(.startupRestore)
                preflight(.activate(previous.lastProxyState == .tun ? .tun : .system))
            case .localOnly:
                if !settings.proxy.hasListener { startupNotice = .missingListener }
                else { logEvent?(.startupRestore); startLocal() }
            case .stopped, nil: break
            }
        }
    }

    // Capture before teardown. A clean exit is committed only after network recovery.
    public var proxyStateAtExit: SessionState.ProxyState {
        guard let power, !power.stopping, portRequest != .start else { return .stopped }
        if power.phase == .stopped, let history = deferredStartup, history.cleanExit == true, history.marked {
            return history.lastProxyState ?? .stopped
        }
        return switch power.phase {
        case .running where power.localRuntime && power.usingTUN: power.bothActive ? .systemAndTUN : .tun
        case .running: .running
        case .localOnly: .localOnly
        case .stopped, .starting, .failed: .stopped
        }
    }

    public func recordNormalExit(_ previous: SessionState.ProxyState? = nil) {
        guard power != nil else { return }
        let last = previous ?? proxyStateAtExit
        updateState {
            $0.cleanExit = true
            $0.lastProxyState = last
        }
    }

    public func dismissStartupNotice() { startupNotice = nil }

    public var activeCapture: CaptureMode? {
        guard let power, power.capturing else { return nil }
        return power.usingSystem ? .system : .tun
    }

    public func isActive(_ mode: CaptureMode) -> Bool {
        mode == .system ? power?.usingSystem == true : power?.usingTUN == true
    }

    /// Unlike selectCapture, this explicitly requests immediate capture from the menu.
    public func startCapture(_ mode: CaptureMode) {
        guard power?.localRuntime != true || power?.supportsSystem == true else { errorMessage = String(localized: "当前仅支持本地代理。", table: "Settings"); return }
        guard let power, loadError == nil else { return }
        if case .starting = power.phase { return }
        guard !isActive(mode) else {
            // A newer request to stay in the current mode supersedes an in-flight switch.
            if checkingPorts { cancelPortCheck() }
            return
        }
        startupNotice = nil
        portRequest = nil
        preflight(.activate(mode))
    }

    public func stopCapture(_ mode: CaptureMode? = nil) {
        cancelPortCheck()
        startBlock = nil
        portRequest = nil
        guard let power, power.capturing else { return }
        if let mode, !isActive(mode) { return }
        power.disable(mode, keepLocal: settings.proxy.hasListener && (settings.proxy.keepRunningWhenDisabled || settings.proxy.allowLan))
    }

    public func startLocal() {
        guard let power, power.phase == .stopped || power.phase == .failed else { return }
        startupNotice = nil
        portRequest = nil
        if !settings.proxy.hasListener { startupNotice = .missingListener }
        preflight(.local)
    }

    public func cancelPortCheck() {
        pendingCheck?.cancel()
        pendingCheck = nil
        checkingPorts = false
        portBlock = nil
    }

    public func retryPortCheck() {
        guard let target = portBlock?.target else { return }
        preflight(target)
    }

    public func restartPower() {
        guard power?.started != nil, loadError == nil else { return }
        preflight(.restart)
    }

    public func stopPower() {
        deferredStartup = nil
        startBlock = nil
        cancelPortCheck()
        portRequest = nil
        power?.stop()
    }

    private func preflight(_ target: StartTarget) {
        deferredStartup = nil
        cancelPortCheck()
        startBlock = nil
        if requiresListener(target) { afterCredentialCheck { $0.checkPorts(target) } }
        else { checkPorts(target) }
    }

    private func afterCredentialCheck(_ proceed: @escaping @MainActor (SettingsStore) -> Void) {
        guard let power, loadError == nil else { return }
        guard settings.proxy.lanCredentialID != nil, repository != nil else { proceed(self); return }
        let phase = power.phase
        let automatic = automaticStart
        checkingPorts = true
        pendingCheck = Task { [weak self] in
            guard let self else { return }
            await refreshCredentials()
            guard !Task.isCancelled else { return }
            checkingPorts = false
            pendingCheck = nil
            guard phase == power.phase, loadError == nil else { return }
            automaticStart = automatic
            defer { automaticStart = false }
            proceed(self)
        }
    }

    private func checkPorts(_ target: StartTarget) {
        guard let power, loadError == nil, permits(target) else { return }
        if target == .activate(.system) && settings.requiresMixedPort {
            portRequest = .startSystem
            return
        }
        if target == .capture && settings.captureMode == CaptureMode.system.rawValue && settings.requiresMixedPort {
            portRequest = .start
            return
        }
        if target == .switchTo(.system) && settings.requiresMixedPort {
            portRequest = .selectSystem
            return
        }
        let listeners = ListenerPorts(runtimeSettings.proxy)
        // Only the actual Core binds under the correct user identity. A GUI bind
        // can collide with a retired managed connection even after Core exited.
        if power.localRuntime, power.phase == .stopped || power.phase == .failed {
            switch target {
            case .local, .capture, .activate:
                performStart(target)
                return
            case .switchTo, .restart: break
            }
        }
        // A warm takeover does not bind anything. The runtime revision and the
        // signed listener owner are still checked before changing system settings.
        if power.supportsSystem, power.phase == .localOnly || power.capturing, !power.stopping,
           target == .activate(.system) || target == .activate(.tun) || target == .capture,
           !listeners.enabled.isEmpty, runningListeners == listeners {
            performStart(target)
            return
        }
        guard portInspector != nil, !listeners.enabled.isEmpty else {
            performStart(target)
            return
        }
        let phase = power.phase
        let automatic = automaticStart
        checkingPorts = true
        pendingCheck = Task { [weak self] in
            guard let self, let report = await self.inspectPorts(listeners), !Task.isCancelled else { return }
            checkingPorts = false
            pendingCheck = nil
            guard phase == power.phase, listeners == ListenerPorts(runtimeSettings.proxy) else { return }
            automaticStart = automatic
            defer { automaticStart = false }
            guard permits(target) else { return }
            // A newer conflicting result may have reached the main actor first.
            if let latest = latestPorts(for: listeners), latest.results != report.results {
                preflight(target)
                return
            }
            if report.issues.isEmpty { performStart(target) }
            else { portBlock = PortBlock(target: target, report: report) }
        }
    }

    private func performStart(_ target: StartTarget) {
        let listeners = ListenerPorts(runtimeSettings.proxy)
        let onConflict: (ListenerConflict) -> Void = { [weak self] conflict in
            guard let self, listeners == ListenerPorts(runtimeSettings.proxy),
                  let report = PortReport(listeners: listeners, conflict: conflict) else { return }
            portBlock = PortBlock(target: target, report: report)
        }
        switch target {
        case .activate(let mode):
            let restoreBoth = automaticStart && state.lastProxyState == .systemAndTUN
            power?.activate(tun: mode == .tun, onConflict: onConflict, onReady: { [weak self] in
                guard let self, restoreBoth, mode == .system else { return }
                // A proxy conflict can leave TUN as the only restored mode.
                // Restoring the pair must still preserve the preferred mode.
                automaticStart = true
                defer { automaticStart = false }
                startCapture(.tun)
            }) { [weak self] in
                guard let self, loadError == nil, listeners == ListenerPorts(runtimeSettings.proxy),
                      permits(target), mode != .system || !settings.requiresMixedPort else { return false }
                if restoreBoth || power?.capturing == true { return true }
                var next = settings
                next.captureMode = mode.rawValue
                return commit(next, login: nil)
            }
        case .capture:
            if (power?.supportsTUN == true || power?.localRuntime == false), captureMode(for: target) == .tun {
                performStart(.activate(.tun))
            } else if power?.supportsSystem == true {
                power?.activate(onConflict: onConflict) { true }
            } else { power?.toggle() }
        case .local: power?.startLocal(onConflict: onConflict)
        case .restart: power?.restart()
        case .switchTo(let mode):
            if update({ $0.captureMode = mode.rawValue }) { power?.previewCapture(mode) }
        }
    }

    public func selectCapture(_ mode: CaptureMode) {
        guard loadError == nil else { return }
        cancelPortCheck()
        portRequest = nil
        guard settings.captureMode != mode.rawValue else { return }
        startBlock = nil
        if let power, !power.retainingLocal, case .starting = power.phase {
            errorMessage = String(localized: "代理正在启动，请在启动完成后切换接管方式。", table: "Settings")
            return
        }
        if power?.capturing == true {
            preflight(.switchTo(mode))
            return
        }
        if mode == .system && settings.requiresMixedPort {
            afterCredentialCheck { store in
                if store.permits(.switchTo(mode)) { store.portRequest = .selectSystem }
            }
            return
        }
        update { $0.captureMode = mode.rawValue }
    }

    public func togglePower() {
        guard loadError == nil, let power else { return }
        startupNotice = nil
        if checkingPorts { cancelPortCheck(); return }

        if portBlock != nil, !power.capturing { retryPortCheck(); return }
        if startBlock?.target == .local { retryStart(); return }
        startBlock = nil
        if power.localRuntime && !power.supportsSystem {
            if power.phase == .localOnly || power.retainingLocal { stopPower() }
            else { startLocal() }
            return
        }
        if power.failedLocalStart {
            startLocal()
            return
        }
        switch power.phase {
        case .starting: power.stop()
        case .running: stopCapture()
        case .stopped, .failed, .localOnly:
            preflight(.capture)
        }
    }

    public func enableMixedPort(for request: PortRequest, editor: ProxyEditor? = nil) {
        guard loadError == nil, settings.requiresMixedPort,
              request == .startSystem || (request == .start) == (settings.captureMode == CaptureMode.system.rawValue) else { return }
        portRequest = nil
        cancelPortCheck()
        let confirmed = settings.proxy
        afterCredentialCheck { store in
            // A credential check may complete after the user has begun a new edit.
            guard store.settings.proxy == confirmed, editor?.changed != true else { return }
            store.applyMixedPort(request, editor: editor)
        }
    }

    private func applyMixedPort(_ request: PortRequest, editor: ProxyEditor?) {
        var next = settings
        next.proxy.mixedPort = ProxyPort(enabled: true, port: settings.suggestedMixedPort)
        let target: StartTarget = request == .startSystem ? .activate(.system) :
            (request == .start ? .capture : .switchTo(.system))
        guard permits(target) else { return }
        guard commit(next, login: nil) else { return }
        editor?.load(settings.proxy)
        if request == .startSystem {
            startCapture(.system)
        } else if request == .selectSystem {
            selectCapture(.system)
        } else if let power {
            switch power.phase {
            case .stopped, .failed, .localOnly: togglePower()
            case .running, .starting: break
            }
        }
    }

    public init(repository: (any SettingsRepository)? = nil, checker: (any PortAvailabilityChecking)? = nil,
                services: @escaping @Sendable () throws -> [ProxyNetworkService] = { [] }) {
        self.services = services
        portInspector = checker.map(PortInspector.init)
        self.repository = repository
        guard let repository else { return }
        reloadSettings()
        do { state = try repository.loadState() }
        catch {
            stateReadable = false
            errorMessage = String(localized: "无法读取 state.json，本次会话不会覆盖原文件。", table: "Settings")
        }
    }

    // Reflect the system registration without writing over an unreadable file.
    func reflectLoginRegistration(_ registered: Bool) {
        if loadError != nil { settings.general.launchAtLogin = registered }
        else { update { $0.general.launchAtLogin = registered } }
    }

    public func reloadSettings() {
        startBlock = nil
        guard let repository else { return }
        cancelPortCheck()
        damaged = nil
        errorMessage = nil
        portRequest = nil
        do {
            settings = try repository.loadSettings()
            loadError = nil
            resetCredentialStatus()
            logEvent?(.settingsReloaded)
        } catch SettingsReadFailure.damaged(let bytes) {
            damaged = bytes
            loadError = String(localized: "设置文件损坏，暂用只读默认设置。恢复时会单独保留原件。", table: "Settings")
        } catch SettingsReadFailure.incompatible {
            loadError = String(localized: "设置文件版本不兼容。请使用兼容版本打开，或修复文件后重新读取。", table: "Settings")
        } catch {
            loadError = String(localized: "无法读取 settings.json，请检查文件权限后重新读取。", table: "Settings")
        }
        if loadError != nil { logEvent?(.settingsReadFailed) }
    }

    public private(set) var credentialStatus: CredentialStatus = .disabled
    public private(set) var needsCredentialCleanup = false
    public var proxyRunning: Bool { power?.started != nil }
    @ObservationIgnored private var verification: Task<CredentialStatus, Never>?
    @ObservationIgnored private var revision = 0

    public func retryCredentialCleanup() {
        repository?.retryCredentialCleanup()
        let wasPending = needsCredentialCleanup
        needsCredentialCleanup = repository?.needsCredentialCleanup == true
        if needsCredentialCleanup { logEvent?(.credentialCleanupFailed) }
        else if wasPending { logEvent?(.credentialCleanupDone) }
    }

    private func invalidateVerification() {
        revision += 1
        verification?.cancel()
        verification = nil
    }

    @ObservationIgnored private var credentialsFailed = false

    private func resetCredentialStatus(verified: Bool = false) {
        invalidateVerification()
        guard settings.proxy.credentialID != nil else { credentialStatus = .disabled; credentialsFailed = false; return }
        if verified { record(.valid); return }
        credentialStatus = .unchecked
        Task { [weak self] in await self?.refreshCredentials() }
    }

    private func record(_ status: CredentialStatus, applying: Bool = false) {
        guard credentialStatus != status else { return }
        if credentialsFailed && status == .valid { logEvent?(.credentialsRestored); credentialsFailed = false }
        let wasShared = runtimeSettings.proxy.allowLan
        credentialStatus = status
        if !applying, runningListeners != nil, wasShared != runtimeSettings.proxy.allowLan {
            listenerAccessGeneration &+= 1
            if !runtimeSettings.proxy.allowLan { listenerAccessRevoked?() }
        }
        if case .failed = status { logEvent?(.credentialsFailed); credentialsFailed = true }
    }

    public func refreshCredentials() async {
        guard loadError == nil, let id = settings.proxy.credentialID, let repository else { return }
        let token = revision
        let check = verification ?? Task.detached(priority: .userInitiated) { () -> CredentialStatus in
            do {
                _ = try repository.login(id, interactive: false)
                return .valid
            } catch {
                return .failed(error as? CredentialFailure ?? .unavailable)
            }
        }
        verification = check
        let result = await check.value
        guard token == revision, id == settings.proxy.credentialID, loadError == nil else { return }
        invalidateVerification()
        record(result)
    }

    public func runtimeLogin() async throws -> (UUID, ProxyLogin)? {
        guard let id = settings.proxy.lanCredentialID else { return nil }
        let result = await Task.detached { [repository] in
            Result {
                guard let repository else { throw CredentialFailure.unavailable }
                return try repository.login(id, interactive: false)
            }
        }.value
        try Task.checkCancellation()
        guard settings.proxy.lanCredentialID == id else { throw CancellationError() }
        invalidateVerification()
        switch result {
        case .success(let login):
            record(.valid, applying: true)
            return (id, login)
        case .failure(let error):
            record(.failed(error as? CredentialFailure ?? .unavailable), applying: true)
            return nil
        }
    }

    // Only explicit user actions may request an interactive read.
    public func login() throws -> ProxyLogin? {
        guard let id = settings.proxy.credentialID else { return nil }
        guard let repository else { return previewLogin }
        invalidateVerification()
        do {
            let login = try repository.login(id, interactive: true)
            record(.valid)
            return login
        } catch {
            let failure = error as? CredentialFailure ?? .unavailable
            record(.failed(failure))
            throw failure
        }
    }

    public func retryCredentials() { _ = try? login() }

    @discardableResult
    public func saveProxy(_ proxy: ProxySettings, newLogin: ProxyLogin?) -> Bool {
        var next = settings
        next.proxy = proxy
        if newLogin != nil { next.proxy.credentialID = UUID() }
        return commit(next, login: newLogin)
    }

    /// True only when a changed preference was successfully committed.
    @discardableResult
    public func update(_ change: (inout AppSettings) -> Void) -> Bool {
        var next = settings
        change(&next)
        return next != settings && commit(next, login: nil)
    }

    public var needsSystemListeners: Bool {
        guard let power, !power.retainingLocal else { return false }
        switch power.phase {
        case .running: return isActive(.system)
        case .starting: return settings.captureMode == CaptureMode.system.rawValue
        default: return false
        }
    }

    public struct WriteFailure: Error {
        public let field: SettingID?
        public let message: String
        public internal(set) var conflictingFile: URL?
    }

    private func commit(_ next: AppSettings, login: ProxyLogin?, recovering: Bool = false) -> Bool {
        do {
            try write(next, login: login, recovering: recovering)
            return true
        } catch {
            storageFailure = error
            return false
        }
    }

    func listenerIssue(for next: AppSettings) -> ParameterIssue? {
        if power?.supportsSystem == true, power?.capturing == true, next.captureMode != settings.captureMode {
            return ParameterIssue(.capture, String(localized: "请先停止接管，再切换接管方式。", table: "Settings"), .capture)
        }
        if power?.localRuntime == true, power?.usingTUN == true, next.tun != settings.tun || next.kernel.interfaceName != settings.kernel.interfaceName || !next.proxy.hasListener {
            return ParameterIssue(.capture, String(localized: "请先停止 TUN，再更改接管参数、出站网卡或关闭全部端口。", table: "Settings"), .tun)
        }
        guard let power, !power.retainingLocal, (power.capturing ? isActive(.system) : next.captureMode == CaptureMode.system.rawValue),
              next.requiresMixedPort else { return nil }
        switch power.phase {
        case .running, .starting:
            return ParameterIssue(.ports, String(localized: "系统代理运行时需要对应的本地端口。请先关闭接管。", table: "Settings"), .system)
        default: return nil
        }
    }

    func write(_ next: AppSettings, login: ProxyLogin?, recovering: Bool = false) throws(WriteFailure) {
        do {
            try persist(next, login: login, recovering: recovering)
        } catch {
            logEvent?(error.conflictingFile == nil ? .settingsSaveFailed : .settingsConflict)
            throw error
        }
    }

    private func persist(_ next: AppSettings, login: ProxyLogin?, recovering: Bool) throws(WriteFailure) {
        if !recovering, let loadError { throw WriteFailure(field: nil, message: loadError) }
        defer {
            let pending = repository?.needsCredentialCleanup == true
            if pending != needsCredentialCleanup { logEvent?(pending ? .credentialCleanupFailed : .credentialCleanupDone) }
            needsCredentialCleanup = pending
        }
        do {
            if !recovering && next == settings {
                // An explicit restore can also carry state, even when preferences match.
                try repository?.verifySettings(settings)
                return
            }
            if let issue = next.parameterIssues(preserving: recovering ? nil : settings).first {
                throw issue
            }
            if let issue = listenerIssue(for: next) { throw issue }
            if recovering {
                guard let damaged, let files = repository as? any SettingsRecoveryRepository else {
                    throw CocoaError(.fileWriteUnknown)
                }
                archivedFile = try files.recover(next, login: login, replacing: damaged)
                self.damaged = nil
                loadError = nil
                errorMessage = nil
            } else {
                try repository?.saveSettings(next, login: login, replacing: settings)
            }
            if next.captureMode != settings.captureMode || next.proxy != settings.proxy ||
                next.systemProxy != settings.systemProxy {
                cancelPortCheck()
                portRequest = nil
            }
            if repository == nil {
                if next.proxy.credentialID == nil { previewLogin = nil }
                else if let login { previewLogin = login }
            }
            if next.captureMode != settings.captureMode { startBlock = nil }
            let disabledRetention = settings.proxy.keepRunningWhenDisabled && !next.proxy.keepRunningWhenDisabled
            let changedLogin = next.proxy.credentialID != settings.proxy.credentialID
            // Once preflight has finished, the engine task owns the pending start.
            // Never publish it against listeners or credentials it did not check.
            if case .starting = power?.phase,
               next.proxy.lanCredentialID != settings.proxy.lanCredentialID || ListenerPorts(next.proxy).differsFrom(ListenerPorts(settings.proxy)) {
                stopPower()
            }
            let old = settings
            settings = next
            if old.advanced != next.advanced { logEvent?(.preferencesSaved) }
            if old.general != next.general { logEvent?(.generalSaved) }
            if old.appearance != next.appearance { logEvent?(.appearanceSaved) }
            if old.proxy != next.proxy { logEvent?(.listenersSaved) }
            if old.kernel != next.kernel { logEvent?(.kernelSettingsSaved) }
            if old.captureMode != next.captureMode || old.bypass != next.bypass ||
                old.systemProxy != next.systemProxy || old.tun != next.tun { logEvent?(.captureSaved) }
            if recovering { logEvent?(.settingsRepaired) }
            if changedLogin {
                logEvent?(next.proxy.credentialID == nil ? .authDisabled : old.proxy.credentialID == nil ? .authEnabled : .authUpdated)
                resetCredentialStatus(verified: login != nil)
            }
            if startupNotice == .missingListener && next.proxy.hasListener { startupNotice = nil }
            if power?.retainingLocal == true && ((disabledRetention && !next.proxy.allowLan) || !next.proxy.hasListener) {
                stopPower()
            } else if let target = startBlock?.target {
                startBlock = checkStart(target, automatic: true)
            }
        } catch let conflict as SettingsFileChanged {
            throw WriteFailure(field: nil, message: conflict.localizedDescription, conflictingFile: conflict.file)
        } catch let issue as ParameterIssue {
            throw WriteFailure(field: issue.id, message: issue.message)
        } catch ProxyError.unavailable {
            throw WriteFailure(field: .auth, message: ProxyError.unavailable.localizedDescription)
        } catch {
            throw WriteFailure(field: nil, message: recovering
                ? String(localized: "无法安全恢复。请重新读取设置，并检查原文件、目录权限和可用空间。", table: "Settings")
                : String(localized: "保存设置失败，请检查目录权限和可用空间。", table: "Settings"))
        }
    }

    @discardableResult
    public func replaceSettings(_ value: AppSettings, login: ProxyLogin? = nil, clearLogin: Bool = false) -> Bool {
        if let issue = value.parameterIssues().first {
            errorMessage = issue.message
            return false
        }
        var next = value
        // Local registration and credential identifiers never come from a file.
        next.general.launchAtLogin = settings.general.launchAtLogin
        next.proxy.credentialID = login == nil ? (canRecover || clearLogin ? nil : settings.proxy.credentialID) : UUID()
        let saved = commit(next, login: login, recovering: canRecover)
        if saved {
            cancelPortCheck()
            portRequest = nil
            if login == nil { Task { [weak self] in await self?.refreshCredentials() } }
            startBlock = nil
        }
        return saved
    }

    public func reloadState() throws {
        if let repository { state = try repository.loadState() }
        if !stateReadable || unsavedBaseline != nil { logEvent?(.stateRecovered) }
        stateReadable = true
        unsavedBaseline = nil
    }

    @discardableResult
    public func updateState(_ change: (inout SessionState) -> Void) -> Bool {
        updateState(requireSave: false, change)
    }

    /// A failed manual choice must not leak into the next unrelated state write.
    @discardableResult
    public func saveChoice(_ change: (inout SessionState) -> Void) -> Bool {
        updateState(requireSave: true, change)
    }

    private func updateState(requireSave: Bool, _ change: (inout SessionState) -> Void) -> Bool {
        var next = state
        change(&next)
        guard next != state || unsavedBaseline != nil else { return stateReadable }
        let old = state
        if !requireSave { state = next }
        guard stateReadable else {
            if requireSave { errorMessage = String(localized: "本次运行状态未能保存。", table: "Settings") }
            logEvent?(.stateTemporary)
            return false
        }
        do {
            try repository?.saveState(next)
            if requireSave { state = next }
            let baseline = unsavedBaseline ?? old
            if unsavedBaseline != nil { logEvent?(.stateRecovered); unsavedBaseline = nil }
            if baseline != next { stateChanged?(baseline, next) }
            return true
        } catch {
            if unsavedBaseline == nil {
                if !requireSave { unsavedBaseline = old }
                logEvent?(.stateSaveFailed)
            }
            errorMessage = String(localized: "本次运行状态未能保存。", table: "Settings")
            return false
        }
    }
}
