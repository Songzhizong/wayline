import Foundation
import ServiceManagement

/// Only explicit management commands can reach the app's authorization UI.
public enum ServiceOperation: Sendable, Equatable {
    case install, activate(UUID), remove(UUID, drained: Bool)
}

public enum ServiceFiles {
    static let root = HelperIdentity.root

    private static func protected(_ path: String, _ type: mode_t) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == type &&
            info.st_uid == 0 && info.st_mode & 0o022 == 0 &&
            (type == S_IFDIR || info.st_nlink == 1)
    }

    private static func absent(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && errno == ENOENT
    }

    public static var absent: Bool {
        absent(HelperIdentity.plist) && absent(root)
    }

    #if DEBUG
    // Only the root-owned record supplies the debug daemon's client location.
    // Never execute or load anything from the recorded directory as root.
    public static var installedClient: String? {
        guard protected(root, S_IFDIR), protected(root + "/application", S_IFREG),
              let path = line("application"), path.hasPrefix("/"), path.hasSuffix(".app") else { return nil }
        return path
    }
    #endif

    public static func installation(owner: uid_t) -> UUID? {
        #if DEBUG
        // The daemon runs outside the app. The GUI must match its own bundle,
        // never a caller-supplied path or another checkout's installation.
        guard let application = geteuid() == 0 ? installedClient : HelperIdentity.app else { return nil }
        #else
        let application = HelperIdentity.app
        #endif
        guard owner != 0, ["/Library", "/Library/LaunchDaemons", root].allSatisfy({ protected($0, S_IFDIR) }),
              [HelperIdentity.plist, HelperIdentity.executable, root + "/owner", root + "/installation",
               root + "/application"].allSatisfy({ protected($0, S_IFREG) }),
              line("owner") == String(owner), line("application") == application,
              let id = line("installation") else { return nil }
        return UUID(uuidString: id)
    }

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

    private static func line(_ name: String) -> String? {
        try? String(contentsOfFile: root + "/" + name, encoding: .utf8).trimmingCharacters(in: .newlines)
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
