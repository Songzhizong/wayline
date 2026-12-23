import WaylineProxyService
import Foundation
import ServiceManagement

/// Only explicit management commands can reach the app's authorization UI.
public enum ServiceOperation: Sendable, Equatable {
    case install, activate(UUID), remove(UUID, drained: Bool)
}

extension ServiceFiles {
    /// Return the protected installation that the staged release can continue using.
    public static func reusableInstallation(for app: URL) throws -> UUID? {
        guard let id = installation(owner: getuid()) else { return nil }
        let resources = app.appending(path: "Contents/Resources/" + HelperIdentity.label + ".plist")
        guard try Data(contentsOf: resources) == Data(contentsOf: URL(fileURLWithPath: HelperIdentity.plist)) else {
            return nil
        }
        do {
            try HelperCode.verify(installed: URL(fileURLWithPath: HelperIdentity.executable),
                                  bundled: app.appending(path: "Contents/Helpers/" + HelperIdentity.name),
                                  requirement: HelperIdentity.requirement(client: false))
        } catch HelperFailure.version { return nil }
        return id
    }
}

public enum ServiceRegistration: Equatable, Sendable {
    case absent, incomplete, pending(UUID), eligible(UUID), unconfirmed(UUID)

    static func resolve(absent: Bool, installation: UUID?, status: @autoclosure () -> SMAppService.Status) -> Self {
        if absent { return .absent }
        guard let installation else { return .incomplete }
        switch status() {
        case .requiresApproval: return .pending(installation)
        case .enabled: return .eligible(installation)
        case .notFound, .notRegistered: return .unconfirmed(installation)
        @unknown default: return .unconfirmed(installation)
        }
    }

    public var description: String {
        switch self {
        case .absent: String(localized: "未安装")
        case .incomplete: String(localized: "安装异常或属于其他副本")
        case .pending: String(localized: "系统已限制后台活动", table: "Settings")
        case .eligible: String(localized: "已允许，需核验连接", table: "Settings")
        case .unconfirmed: String(localized: "已安装，后台状态未确认", table: "Settings")
        }
    }

    func target() throws -> UUID {
        switch self {
        case .absent: throw HelperFailure.installation
        case .incomplete: throw HelperFailure.incomplete
        case .pending: throw HelperFailure.approval
        case .eligible(let id), .unconfirmed(let id): return id
        }
    }

    // Unknown legacy status may be probed, but cannot grant a new lease.
    func requirePermission() throws {
        _ = try target()
        guard case .eligible = self else { throw HelperFailure.permissionUnknown }
    }

    func registrationAction(activate: Bool) throws -> ServiceOperation? {
        if self == .absent { return .install }
        let id = try target()
        return activate ? .activate(id) : nil
    }
}
