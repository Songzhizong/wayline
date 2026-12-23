import ServiceManagement
import WaylineApplication

@MainActor
final class MacLoginItem: LoginItemService {
    private let item = SMAppService.mainApp

    var status: LoginItemStatus { Self.currentStatus() }

    func readStatus() async -> LoginItemStatus {
        await Task.detached(priority: .utility) { Self.currentStatus() }.value
    }

    private nonisolated static func currentStatus() -> LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .notRegistered: .disabled
        case .requiresApproval: .requiresApproval
        case .notFound: .unavailable
        @unknown default: .unavailable
        }
    }

    func setRegistered(_ registered: Bool) throws {
        if registered { try item.register() }
        else { try item.unregister() }
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}

@MainActor
final class PreviewLoginItem: LoginItemService {
    var status = LoginItemStatus.disabled
    func setRegistered(_ registered: Bool) { status = registered ? .enabled : .disabled }
    func openLoginItems() {}
}
