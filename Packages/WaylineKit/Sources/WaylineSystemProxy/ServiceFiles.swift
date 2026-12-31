import WaylineProxyService
import Foundation
import ServiceManagement

/// Only explicit management commands can reach the app's authorization UI.
public enum ServiceOperation: Sendable, Equatable {
    case install, activate(UUID), remove(UUID, drained: Bool), removeRetired(UUID)
}

/// Local maintenance errors never travel over the Helper's XPC protocol.
public enum RetiredServiceError: LocalizedError {
    case differentSigner, stillLoaded, fingerprint

    public var errorDescription: String? {
        switch self {
        case .differentSigner:
            String(localized: "已安装的服务由另一张证书签名。请用原版恢复并移除，或在服务停止后从高级设置移除旧服务。", table: "Runtime")
        case .stillLoaded:
            String(localized: "旧服务仍已加载。请用原版停止接管并移除服务。若已恢复网络，可在「登录项与扩展」中关闭旧 WaylineHelper 后重试。", table: "Runtime")
        case .fingerprint:
            String(localized: "无法使用此指纹验证旧服务。请核对原安装包说明中的证书 SHA-1 指纹。", table: "Runtime")
        }
    }
}

extension ServiceFiles {
    /// Refuse a stale Core even if the Helper and XPC protocol still match.
    public static func verifyManagedInstallation() throws {
        guard installation(owner: getuid()) != nil else { throw HelperFailure.installation }
        if try needsCoreUpdate(for: Bundle.main.bundleURL) { throw HelperFailure.version }
    }

    static func verifyHelper(for app: URL) throws {
        try HelperCode.verify(installed: URL(fileURLWithPath: HelperIdentity.executable),
                              bundled: app.appending(path: "Contents/Helpers/" + HelperIdentity.name),
                              requirement: HelperIdentity.requirement(client: false))
    }

    private static func needsCoreUpdate(for app: URL) throws -> Bool {
        try verifyHelper(for: app)
        let helpers = app.appending(path: "Contents/Helpers")
        try requireInstalledCore()
        let pin = try HelperIdentity.requirement(client: false, core: true)
        let installed = try verifiedHashes(at: URL(fileURLWithPath: HelperIdentity.coreExecutable), requirement: pin)
        return try verifiedHashes(at: helpers.appending(path: "WaylineCore"), requirement: pin) != installed
    }

    /// Return the protected installation that the staged release can continue using.
    public static func reusableInstallation(for app: URL) throws -> (id: UUID, updateCore: Bool)? {
        guard let id = installation(owner: getuid()) else { return nil }
        let resources = app.appending(path: "Contents/Resources/" + HelperIdentity.label + ".plist")
        guard try Data(contentsOf: resources) == Data(contentsOf: URL(fileURLWithPath: HelperIdentity.plist)) else {
            return nil
        }
        do {
            return (id, try needsCoreUpdate(for: app))
        } catch HelperFailure.version { return nil }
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
