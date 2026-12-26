import CryptoKit
import Foundation
import ServiceManagement
import WaylineSystemProxy

/// Only foreground service management requests administrator authorization.
/// No shell commands, paths or credentials are accepted over XPC.
@MainActor enum ServiceInstaller {
    static func perform(_ operation: ServiceOperation) throws {
        guard Bundle.main.bundlePath == HelperIdentity.app, getuid() >= 501,
              getuid() == geteuid() else { throw HelperFailure.installation }
        var previousFingerprint: String?
        if case .removeRetired = operation {
            guard try RemovalChecks.isStopped() else { throw RetiredServiceError.stillLoaded }
            previousFingerprint = try RetiredServiceConfirmation.requestFingerprint()
        }
        let result = try authorize(script(operation, previousFingerprint: previousFingerprint))
        if result == "still-loaded" { throw RetiredServiceError.stillLoaded }
        if result == "wrong-publisher" { throw RetiredServiceError.fingerprint }
        if result == "recovery-pending" { throw HelperFailure.recovery }
        if result == "not-loaded" {
            let status = SMAppService.statusForLegacyPlist(at: URL(fileURLWithPath: HelperIdentity.plist))
            throw status == .requiresApproval ? HelperFailure.approval : .publication
        }
        guard result == "ok" else { throw HelperFailure.service }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func script(_ operation: ServiceOperation, previousFingerprint: String? = nil) throws -> String {
        #if DEBUG
        guard Bundle.main.bundleIdentifier == HelperIdentity.clientID,
              HelperIdentity.app.hasSuffix(".app"),
              HelperIdentity.app.rangeOfCharacter(from: .controlCharacters) == nil else { throw HelperFailure.installation }
        #endif
        // The project directory is user-controlled. Quote it once as a shell
        // literal and reference only quoted variables in the privileged script.
        let quotedPath = "'" + HelperIdentity.app.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let contents = HelperIdentity.app + "/Contents"
        let helper = contents + "/Helpers/" + HelperIdentity.name
        let template = contents + "/Resources/" + HelperIdentity.label + ".plist"
        let data = try Data(contentsOf: URL(fileURLWithPath: template))
        // Do not let a writable resource select any extra launchd keys.
        let expected: NSDictionary = [
            "Label": HelperIdentity.label, "ProgramArguments": [HelperIdentity.executable],
            "AssociatedBundleIdentifiers": [HelperIdentity.clientID],
            "MachServices": [HelperIdentity.mach: true], "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false], "ThrottleInterval": 5
        ]
        guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary,
              values == expected else { throw HelperFailure.identity }
        let pin: String, corePin: String
        let retired: Bool
        if case .removeRetired = operation {
            guard let previousFingerprint, previousFingerprint.utf8.count == 40,
                  previousFingerprint.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) })
            else { throw RetiredServiceError.fingerprint }
            pin = "identifier \"\(HelperIdentity.label)\" and certificate leaf = H\"\(previousFingerprint)\""
            corePin = "identifier \"\(HelperIdentity.coreID)\" and certificate leaf = H\"\(previousFingerprint)\""
            retired = true
        } else {
            pin = try HelperIdentity.requirement(client: false)
            corePin = try HelperIdentity.requirement(client: false, core: true)
            retired = false
        }
        let common = """
        set -eu
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        umask 077
        app=\(quotedPath)
        root=\(HelperIdentity.root)
        plist=\(HelperIdentity.plist)
        program=\(HelperIdentity.executable)
        core=\(HelperIdentity.coreExecutable)
        label=system/\(HelperIdentity.label)
        owner=\(getuid())
        test "$(stat -f '%u' /dev/console)" = "$owner"
        protected_dir() {
            test -d "$1" && test ! -L "$1" && test "$(stat -f '%u:%Lp' "$1")" = 0:755 || exit 1
            test "$(ls -lde "$1" | wc -l)" -eq 1
        }
        protected_dir /Library
        protected_dir /Library/LaunchDaemons
        absent() { test ! -e "$1" && test ! -L "$1"; }
        verify_binary() {
            test -f "$1" && test ! -L "$1" && test "$(stat -f '%u:%Lp:%l' "$1")" = 0:755:1 || exit 1
            test "$(ls -lde "$1" | wc -l)" -eq 1
            if ! codesign --verify --strict --all-architectures -R="$2" "$1"; then
                if test \(retired ? 1 : 0) = 1; then echo wrong-publisher; exit 0; fi
                exit 1
            fi
        }
        verify_pair() {
            verify_binary "$1" '\(pin)'
            test -f "$2" && test ! -L "$2" && test "$(stat -f '%u:%Lp:%l' "$2")" = 0:644:1 || exit 1
            test "$(shasum -a 256 "$2" | cut -d' ' -f1)" = "\(digest(data))"
        }
        inspect() {
            job=0
            launchctl print "$label" >/dev/null 2>&1 || job=$?
            proc=0
            pgrep -x -U 0 \(HelperIdentity.name) >/dev/null 2>&1 || proc=$?
            case "$job:$proc" in 0:0|0:1|113:0|113:1) ;; *) exit 1 ;; esac
        }
        inspect

        """
        let publish = """
        if ! launchctl bootstrap system "$plist"; then echo not-loaded; exit 0; fi
        echo ok
        """
        switch operation {
        case .install:
            let appPin = try HelperIdentity.requirement(client: true)
            let hash = digest(try Data(contentsOf: URL(fileURLWithPath: helper)))
            let coreHash = try Data(contentsOf: URL(fileURLWithPath: contents + "/Resources/Core.sha256"))
            guard coreHash.count == SHA256.byteCount else { throw HelperFailure.identity }
            return common + """
            test "$job:$proc" = 113:1
            absent "$plist"
            absent "$root"
            test ! -L "$app"
            codesign --verify --deep --strict --all-architectures -R='\(appPin)' "$app"
            stage=$(mktemp -d /Library/.wayline.XXXXXXXX)
            trap 'rm -r "$stage"' EXIT
            mkdir "$stage/state"
            install -o root -g wheel -m 755 "$app/Contents/Helpers/\(HelperIdentity.name)" "$stage/state/\(HelperIdentity.name)"
            install -o root -g wheel -m 755 "$app/Contents/Helpers/WaylineCore" "$stage/state/WaylineCore"
            install -o root -g wheel -m 644 "$app/Contents/Resources/\(HelperIdentity.label).plist" "$stage/job"
            verify_pair "$stage/state/\(HelperIdentity.name)" "$stage/job"
            verify_binary "$stage/state/WaylineCore" '\(corePin)'
            test "$(shasum -a 256 "$stage/state/\(HelperIdentity.name)" | cut -d' ' -f1)" = "\(hash)"
            test "$(shasum -a 256 "$stage/state/WaylineCore" | cut -d' ' -f1)" = "\(coreHash.map { String(format: "%02x", $0) }.joined())"
            printf '%s\\n' "$app" > "$stage/state/application"
            uuidgen > "$stage/state/installation"
            chmod 644 "$stage/state/installation" "$stage/state/application"
            echo "$owner" > "$stage/state/owner"
            chmod 644 "$stage/state/owner"
            chmod 755 "$stage/state"
            mv "$stage/state" "$root"
            # Publish the job last. Leave a complete, removable installation
            # if the user has disabled background activity.
            if ! mv "$stage/job" "$plist"; then
                for part in application installation \(HelperIdentity.name) WaylineCore; do unlink "$root/$part"; done
                unlink "$root/owner"; rmdir "$root"
                exit 1
            fi
            \(publish)
            """
        case .activate(let id), .remove(let id, _), .removeRetired(let id):
            let existing = common + """
            protected_dir "$root"
            for record in application installation owner; do
                test -f "$root/$record" && test ! -L "$root/$record" && test "$(stat -f '%u:%Lp:%l' "$root/$record")" = 0:644:1 || exit 1
                test "$(ls -lde "$root/$record" | wc -l)" -eq 1
            done
            test "$(cat "$root/application")" = "$app"
            test "$(cat "$root/installation")" = "\(id.uuidString)"
            test "$(cat "$root/owner")" = "$owner"
            verify_pair "$program" "$plist"
            if ! absent "$core"; then verify_binary "$core" '\(corePin)'; fi

            """
            if case .activate = operation {
                return existing + """
                test -f "$core"
                if test "$job" = 0; then echo ok; exit 0; fi
                test "$job:$proc" = 113:1
                \(publish)
                """
            }
            let drained: Bool
            if case .remove(_, let confirmed) = operation { drained = confirmed } else { drained = false }
            return existing + """
            if test \(retired ? 1 : 0) = 1 && test "$job:$proc" != 113:1; then echo still-loaded; exit 0; fi
            test -z "$(find "$root" -mindepth 1 -maxdepth 1 ! -name owner ! -name installation ! -name application ! -name Recovery ! -name \(HelperIdentity.name) ! -name WaylineCore ! -name WaylineCore.update -print -quit)"
            safe_to_remove() {
                if ! absent \(HelperIdentity.tunDirectory)/session || ! absent /private/var/run/\(HelperIdentity.label).core; then
                    echo recovery-pending
                    exit 0
                fi
                test ! -L "$root/Recovery"
                if ! absent "$root/Recovery/recovery.plist"; then echo recovery-pending; exit 0; fi
                if test -e "$root/Recovery"; then
                    test -d "$root/Recovery"
                    test ! -L "$root/Recovery/transaction.lock"
                    if test -e "$root/Recovery/transaction.lock"; then test -f "$root/Recovery/transaction.lock"; fi
                    test -z "$(find "$root/Recovery" -mindepth 1 ! -name transaction.lock -print -quit)"
                fi
            }
            safe_to_remove
            if test "$job" = 0; then
                test "\(drained ? 1 : 0)" = 1
                launchctl bootout system "$plist"
            else
                test "$proc" = 1
            fi
            # bootout can return before SIGTERM handling finishes.
            remaining=50
            inspect
            while test "$job:$proc" != 113:1; do
                test "$remaining" -gt 0
                remaining=$((remaining - 1))
                sleep 0.1
                inspect
            done
            safe_to_remove
            if test -d "$root/Recovery"; then
                if test -f "$root/Recovery/transaction.lock"; then unlink "$root/Recovery/transaction.lock"; fi
                rmdir "$root/Recovery"
            fi
            unlink "$plist"
            unlink "$program"
            if ! absent "$core"; then unlink "$core"; fi
            if ! absent "$core.update"; then unlink "$core.update"; fi
            unlink "$root/installation"
            unlink "$root/application"
            unlink "$root/owner"
            rmdir "$root"
            echo ok
            """
        }
    }

    private static func authorize(_ script: String) throws -> String {
        let escaped = script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"" + escaped + "\" with administrator privileges"
        var error: NSDictionary?
        guard let appleScript = NSAppleScript(source: source),
              let result = appleScript.executeAndReturnError(&error).stringValue, error == nil else {
            if (error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue == -128 { throw CancellationError() }
            throw HelperFailure.service
        }
        return result
    }
}
