import Foundation
import MachO.dyld.utils
import Security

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

    // Match the installer's ls -lde check. An ACL can grant writes even to a
    // root-owned 0755 file. Darwin reports ENOENT for an absent extended ACL.
    private static func noACL(_ path: String) -> Bool {
        guard let acl = acl_get_file(path, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
        acl_free(UnsafeMutableRawPointer(acl))
        return false
    }

    /// Missing Core is the legacy service layout. It must still be possible to
    /// drain and remove that service, but it can never launch a managed Core.
    public static func requireInstalledCore() throws {
        let path = HelperIdentity.coreExecutable
        guard protected("/Library", S_IFDIR), protected(root, S_IFDIR) else { throw HelperFailure.identity }
        if absent(path) { throw HelperFailure.version }
        var file = stat()
        guard lstat(path, &file) == 0, file.st_mode == (S_IFREG | 0o755),
              file.st_uid == 0, file.st_nlink == 1,
              ["/Library", root, path].allSatisfy(noACL) else { throw HelperFailure.identity }
    }

    /// The service verifies its own fixed executable immediately before spawn.
    /// No part of the path or the signing requirement comes from the client.
    public static func verifyCore() throws {
        try requireInstalledCore()
        _ = try verifiedHashes(at: URL(fileURLWithPath: HelperIdentity.coreExecutable),
                               requirement: HelperIdentity.requirement(client: false, core: true))
    }

    // Each signed CodeDirectory covers one slice, including its architecture
    // and entitlements. Re-signing with the same certificate can change CMS
    // bytes without changing the code that will actually be executed.
    public static func verifiedHashes(at url: URL, requirement: String) throws -> Set<Data> {
        var pin: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &pin) == errSecSuccess,
              let pin else { throw HelperFailure.identity }
        var hashes = Set<Data>()
        var valid = true
        let result = macho_for_each_slice(url.path) { _, offset, _, stop in
            let attributes = [kSecCodeAttributeUniversalFileOffset as String: offset] as CFDictionary
            var code: SecStaticCode?
            var info: CFDictionary?
            guard SecStaticCodeCreateWithPathAndAttributes(url as CFURL, [], attributes, &code) == errSecSuccess,
                  let code,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), pin) == errSecSuccess,
                  SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
                  let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
                  !hash.isEmpty, hashes.insert(hash).inserted else {
                valid = false
                stop.pointee = true
                return
            }
        }
        guard result == 0, valid, !hashes.isEmpty else { throw HelperFailure.identity }
        return hashes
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
