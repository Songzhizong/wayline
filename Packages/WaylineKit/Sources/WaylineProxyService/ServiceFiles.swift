import Foundation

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

    private static func line(_ name: String) -> String? {
        try? String(contentsOfFile: root + "/" + name, encoding: .utf8).trimmingCharacters(in: .newlines)
    }
}
