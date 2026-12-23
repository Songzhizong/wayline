import Foundation
import Observation
import WaylineDomain

public enum LoginItemStatus: Sendable {
    case disabled, enabled, requiresApproval, unavailable

    public var registered: Bool { self == .enabled || self == .requiresApproval }
}

@MainActor public protocol LoginItemService: AnyObject, Sendable {
    var status: LoginItemStatus { get }
    func readStatus() async -> LoginItemStatus
    func setRegistered(_ registered: Bool) throws
    func openLoginItems()
}

public extension LoginItemService {
    func readStatus() async -> LoginItemStatus { status }
}

@MainActor @Observable
public final class StartupPreferences {
    public let store: SettingsStore
    private let service: any LoginItemService
    public private(set) var loginStatus: LoginItemStatus
    public private(set) var loginError: String?
    @ObservationIgnored private var pendingRead: Task<LoginItemStatus, Never>?
    @ObservationIgnored private var generation = 0
    public let silentLaunch: Bool

    public init(store: SettingsStore, service: any LoginItemService, power: PowerSession, allowAutomatic: Bool = true,
                resumeUpdatedSystem: Bool = false) {
        self.store = store
        self.service = service
        loginStatus = service.status
        // Changing a preference must never close the current window or toggle a running session.
        silentLaunch = store.settings.general.silentLaunch
        store.attach(power)
        store.beginSession(allowAutomatic: allowAutomatic, resumeUpdatedSystem: resumeUpdatedSystem)
        reflect(loginStatus)
    }

    // Before the first registration macOS can return notFound even for a valid app.
    public var missingExpectedLoginItem: Bool {
        loginStatus == .unavailable && store.settings.general.launchAtLogin
    }

    public func refresh() {
        // Respect changes made in System Settings. Only a user action may register the app.
        generation += 1
        pendingRead = nil
        reflect(service.status)
    }

    public func refreshInBackground() async {
        let request = generation
        let read = pendingRead ?? Task { [service] in await service.readStatus() }
        pendingRead = read
        let current = await read.value
        guard request == generation else { return }
        generation += 1
        pendingRead = nil
        reflect(current)
    }

    private func reflect(_ current: LoginItemStatus) {
        if current != loginStatus {
            loginError = nil
            loginStatus = current
        }
        guard loginStatus != .unavailable,
              store.settings.general.launchAtLogin != loginStatus.registered else { return }
        store.reflectLoginRegistration(loginStatus.registered)
    }

    public func setLogin(_ enabled: Bool) {
        guard store.loadError == nil else { return }
        loginError = nil
        do {
            if service.status.registered != enabled { try service.setRegistered(enabled) }
        } catch {
            loginError = enabled ? String(localized: "无法添加登录项，请检查系统设置中的登录项权限。", table: "Settings") : String(localized: "无法移除登录项，请在系统设置中检查。", table: "Settings")
        }
        refresh()
        if loginStatus.registered != enabled && loginError == nil {
            loginError = String(localized: "登录项状态未更新，请在系统设置中检查。", table: "Settings")
        }
        if loginError != nil { store.logEvent?(.loginFailed) }
    }

    /// Removing a login item must work even when settings cannot be loaded.
    public func removeLoginItem() async throws {
        refresh()
        if loginStatus.registered {
            try service.setRegistered(false)
            // Registration state can lag the request. Send it once, then poll.
            for attempt in 0...12 {
                if attempt > 0 { try await Task.sleep(for: .milliseconds(250)) }
                refresh()
                if !loginStatus.registered && !missingExpectedLoginItem { return }
            }
        }
        guard !loginStatus.registered, !missingExpectedLoginItem else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    public func openLoginItems() { service.openLoginItems() }
}
