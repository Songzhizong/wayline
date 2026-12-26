#!/bin/bash
# Exercise the fixed maintenance script with temporary paths, no elevation.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $EUID != 0 ]]
unset TEST_SERVICE_ROOT
if [[ $# == 0 ]]; then
    "$0" release
    exec "$0" debug
fi
work=$(mktemp -d /private/tmp/wayline-uninstall.XXXXXXXX)
trap 'rm -r "$work"' EXIT
name=WaylineHelper
core_id=local.wayline.core
root="$work/System/Wayline"
manifest=local.wayline.helper.plist
if [[ $1 == debug ]]; then
    name=WaylineDevSvc
    core_id=local.wayline.core.dev
    root="$work/System/WaylineDev"
    manifest=local.wayline.helper.dev.plist
fi
app="$work/User's Project "'$local'"/Wayline.app"
mkdir -p "$root/Recovery" "$work/System/LaunchDaemons" "$app/Contents/Resources"
chmod 755 "$work/System" "$work/System/LaunchDaemons" "$root"
cp Configuration/"$manifest" "$app/Contents/Resources/"
cp Configuration/"$manifest" "$work/System/LaunchDaemons/"
chmod 644 "$work/System/LaunchDaemons/$manifest"
uuidgen > "$root/installation"
id -u > "$root/owner"
echo "$app" > "$root/application"
chmod 644 "$root"/{owner,application,installation}
touch "$root/Recovery/transaction.lock"
cp /usr/bin/true "$root/$name"
chmod 755 "$root/$name"
leaf="$(python3 -I Scripts/signing.py)"
codesign -f -s "$leaf" --timestamp=none -i "${manifest%.plist}" "$root/$name"
wrong=0000000000000000000000000000000000000000
# Use the actual Swift implementation to generate the script, never run the
# AppleScript authorization entry point or access a live service.
cat > "$work/Check.swift" <<'SWIFT'
import Foundation
enum HelperIdentity {
    static let clientID = "local.wayline.app", name = "WaylineHelper"
    static let root = ProcessInfo.processInfo.environment["TEST_SERVICE_ROOT"] ?? "/Library/Wayline"
    static let label = "local.wayline.helper", mach = label + ".proxy"
    static let coreID = "local.wayline.core", coreExecutable = root + "/WaylineCore"
    static let executable = root + "/" + name
    static let plist = URL(fileURLWithPath: root).deletingLastPathComponent().path + "/LaunchDaemons/" + label + ".plist"
    static let app = CommandLine.arguments[1]
    static let tunDirectory = "/private/var/run/local.wayline.tun.release"
    static func requirement(client: Bool, core: Bool = false) throws -> String {
        "identifier \"\(core ? coreID : client ? clientID : label)\""
    }
}
enum HelperFailure: Error { case installation, publication, approval, service, identity, recovery, version }
enum RemovalChecks { static func isStopped() throws -> Bool { fatalError() } }
enum RetiredServiceConfirmation { static func requestFingerprint() throws -> String { fatalError() } }
SWIFT
# Check root ownership as the fixture's sole user and redirect the two system ancestors.
sed -e "s|\"/Library|\"$work/System|g" -e 's/st_uid == 0/st_uid == getuid()/g' \
    Packages/WaylineKit/Sources/WaylineProxyService/ServiceFiles.swift >> "$work/Check.swift"
sed '/^import WaylineProxyService/d' Packages/WaylineKit/Sources/WaylineSystemProxy/HelperCode.swift >> "$work/Check.swift"
sed -n '/^extension ServiceFiles {/,/^}/p' Packages/WaylineKit/Sources/WaylineSystemProxy/ServiceFiles.swift >> "$work/Check.swift"
sed -n '/^public enum RetiredServiceError/,/^}/p' Packages/WaylineKit/Sources/WaylineSystemProxy/ServiceFiles.swift >> "$work/Check.swift"
sed -n '/^public enum ServiceOperation/,/^}/p' Packages/WaylineKit/Sources/WaylineSystemProxy/ServiceFiles.swift >> "$work/Check.swift"
sed -e '/import WaylineSystemProxy/d' -e '/private static func authorize(/,$d' Wayline/App/ServiceInstaller.swift >> "$work/Check.swift"
cat >> "$work/Check.swift" <<'SWIFT'
    static func authorize(_ script: String) throws -> String { fatalError() }
    static func fixture() throws {
        let id = UUID(uuidString: CommandLine.arguments[2])!
        if CommandLine.arguments.count == 3 { print(try script(.remove(id, drained: false))); return }
        if CommandLine.arguments[3] == "install" { print(try script(.install)); return }
        if CommandLine.arguments[3] == "verify" {
            guard HelperIdentity.root.hasPrefix("/private/tmp/wayline-uninstall.") else { fatalError() }
            do {
                try ServiceFiles.verifyCore()
                let current = try ServiceFiles.reusableInstallation(for: URL(fileURLWithPath: HelperIdentity.app))
                guard let current, current.id == id else { print("changed"); return }
                print(current.updateCore ? "update-core" : "reusable")
            } catch HelperFailure.version { print("legacy") }
              catch HelperFailure.identity { print("invalid") }
            return
        }
        if CommandLine.arguments.count == 4 {
            print(try script(.removeRetired(id), previousFingerprint: CommandLine.arguments[3]))
            return
        }
        let requirement = "identifier \"\(HelperIdentity.label)\" and certificate leaf = H\"\(CommandLine.arguments[3])\""
        do {
            try HelperCode.verifyPublisher(at: URL(fileURLWithPath: CommandLine.arguments[4]), requirement: requirement)
            print("current")
        } catch RetiredServiceError.differentSigner { print("retired") }
          catch HelperFailure.identity { print("invalid") }
    }
}
try ServiceInstaller.fixture()
SWIFT
if [[ $1 == debug ]]; then
    sed -i '' 's|local.wayline.tun.release|local.wayline.tun.dev|g;s|/Library/Wayline|/Library/WaylineDev|g;s|WaylineHelper|WaylineDevSvc|g;s/local.wayline.app"/local.wayline.app.dev"/g;s/local.wayline.helper"/local.wayline.helper.dev"/g;s/local.wayline.core"/local.wayline.core.dev"/g' "$work/Check.swift"
fi
xcrun swiftc -swift-version 6 "$work/Check.swift" -o "$work/check"
id="$(cat "$root/installation")"
check_core() {
    [[ "$(TEST_SERVICE_ROOT="$root" "$work/check" "$app" "$id" verify)" == "$1" ]]
}
check_core legacy
[[ "$("$work/check" "$app" "$id" "$leaf" "$root/$name")" == current ]]
[[ "$("$work/check" "$app" "$id" "$wrong" "$root/$name")" == retired ]]
[[ "$("$work/check" "$app" "$id" "$wrong" /usr/bin/true)" == invalid ]]
cp "$root/$name" "$work/unsigned"
codesign --remove-signature "$work/unsigned"
[[ "$("$work/check" "$app" "$id" "$leaf" "$work/unsigned")" == invalid ]]
fixture() {
    "$work/check" "$app" "$id" "$@" > "$work/original"
    {
        echo 'launchctl() { test "$1" = print || exit 3; return "$JOB"; }'
        echo 'pgrep() { return "$PROC"; }'
        sed -e "s|/private/var/run/|$work/|g" -e "s|/Library|$work/System|g" -e "s/0:755/$EUID:755/g" -e "s/0:644/$EUID:644/g" "$work/original"
    } > "$work/remove"
    if grep -E '/Library|/Applications|/private/var/run|osascript' "$work/remove"; then exit 1; fi
}
fixture
expect_blocked() {
    if result=$(JOB="$1" PROC="$2" /bin/sh "$work/remove"); then
        [[ -n "${3:-}" && "$result" == "$3" ]] || { echo "unexpected removal result" >&2; exit 1; }
    else
        [[ -z "${3:-}" ]] || return 1
    fi
    [[ -d "$app" && -f "$root/$name" && -f "$work/System/LaunchDaemons/$manifest" ]]
}
expect_blocked 0 1
expect_blocked 1 1
expect_blocked 113 0
expect_blocked 113 2
managed="$work/${manifest%.plist}.core"
touch "$managed"
expect_blocked 113 1 recovery-pending
unlink "$managed"
touch "$root/Recovery/recovery.plist"
expect_blocked 113 1 recovery-pending
unlink "$root/Recovery/recovery.plist"
tun="$work/local.wayline.tun.release"
if [[ $1 == debug ]]; then tun="$work/local.wayline.tun.dev"; fi
mkdir "$tun"
touch "$tun/session"
expect_blocked 113 1 recovery-pending
unlink "$tun/session"
touch "$root/unrelated"
expect_blocked 113 1
unlink "$root/unrelated"
mv "$root/installation" "$work/id"
uuidgen > "$root/installation"
expect_blocked 113 1
mv "$work/id" "$root/installation"
# The legacy layout has no Core. It must remain removable.
cp -Rp "$root" "$work/saved"
touch "$root/WaylineCore.update"
[[ "$(JOB=113 PROC=1 /bin/sh "$work/remove")" == ok ]]
[[ -d "$app" && ! -e "$root" && ! -e "$work/System/LaunchDaemons/$manifest" ]]
mv "$work/saved" "$root"
cp "$app/Contents/Resources/$manifest" "$work/System/LaunchDaemons/"
chmod 644 "$work/System/LaunchDaemons/$manifest"
mkdir -p "$app/Contents/Helpers"
cp "$root/$name" "$app/Contents/Helpers/$name"
cp /usr/bin/true "$app/Contents/Helpers/WaylineCore"
chmod 755 "$app/Contents/Helpers/WaylineCore"
codesign -f -s "$leaf" --timestamp=none -i "$core_id" "$app/Contents/Helpers/WaylineCore"
shasum -a 256 "$app/Contents/Helpers/WaylineCore" | cut -d' ' -f1 | xxd -r -p > "$app/Contents/Resources/Core.sha256"
# Parse the generated install script but never invoke its authorization or publication commands.
"$work/check" "$app" "$id" install > "$work/install"
/bin/sh -n "$work/install"
grep -Fq 'verify_binary "$stage/state/WaylineCore"' "$work/install"
grep -Fq "$(shasum -a 256 "$app/Contents/Helpers/WaylineCore" | cut -d' ' -f1)" "$work/install"
ln -s "$app/Contents/Helpers/WaylineCore" "$root/WaylineCore"
check_core invalid
expect_blocked 113 1
unlink "$root/WaylineCore"
cp "$root/$name" "$root/WaylineCore"
check_core invalid
expect_blocked 113 1
unlink "$root/WaylineCore"
cp /usr/bin/false "$root/WaylineCore"
chmod 755 "$root/WaylineCore"
codesign -f -s "$leaf" --timestamp=none -i "$core_id" "$root/WaylineCore"
check_core update-core
unlink "$root/WaylineCore"
cp "$app/Contents/Helpers/WaylineCore" "$root/WaylineCore"
check_core reusable
chmod 777 "$root/WaylineCore"
check_core invalid
expect_blocked 113 1
chmod 755 "$root/WaylineCore"
chmod +a 'everyone allow write' "$root/WaylineCore"
check_core invalid
expect_blocked 113 1
chmod -N "$root/WaylineCore"
ln "$root/WaylineCore" "$work/linked"
check_core invalid
expect_blocked 113 1
unlink "$work/linked"
check_core reusable
touch "$managed"
expect_blocked 113 1 recovery-pending
unlink "$managed"
if [[ $1 == release ]]; then
    # Run the terminal recovery tool against the same isolated installation.
    # Preserve the real signature, plist digest, mode and allowlist checks.
    cp -Rp "$root" "$work/cli-saved"
    chmod 700 "$root/Recovery"
    chmod 600 "$root/Recovery/transaction.lock"
    {
        echo 'launchctl() { return "$JOB"; }'
        echo 'pgrep() { return "$PROC"; }'
        sed -e "s|/private/var/run/|$work/|g" -e "s|^root=/Library/Wayline$|root=$root|" \
            -e "s|^plist=/Library/LaunchDaemons/|plist=$work/System/LaunchDaemons/|" \
            -e 's|^app=/Applications/Wayline.app$|app="$TEST_APP"|' \
            -e "s|for d in /Library /Library/LaunchDaemons|for d in $work/System $work/System/LaunchDaemons|" \
            -e 's/\$EUID == 0/$EUID == $SUDO_UID/;s/"0:\$2"/"$SUDO_UID:$2"/' Scripts/retired-service.sh
    } > "$work/cli"
    sed -e 's|$HOME/Library/Application Support/WaylineBuild|$TEST_RECORDS|g' \
        -e 's|exec sudo /bin/bash "$0" --remove "$pin"|echo "verified $pin"|' "$work/cli" > "$work/inspect"
    mkdir "$work/records"
    inspect_cli() { TEST_APP="$app" TEST_RECORDS="$work/records" /bin/bash "$work/inspect" "$@"; }
    if inspect_cli --remove >/dev/null; then exit 1; fi
    echo "$leaf" > "$work/records/release-identity"
    [[ "$(inspect_cli --remove | tail -1)" == "verified $leaf" ]]
    try_cli() { TEST_APP="$app" JOB="$1" PROC=1 SUDO_UID="$EUID" /bin/bash "$work/cli" --remove "$2"; }
    if try_cli 0 "$leaf" || try_cli 113 "$wrong"; then exit 1; fi
    touch "$root/Recovery/recovery.plist"
    if try_cli 113 "$leaf"; then exit 1; fi
    unlink "$root/Recovery/recovery.plist"
    touch "$tun/session"
    if try_cli 113 "$leaf"; then exit 1; fi
    unlink "$tun/session"
    touch "$managed"
    if try_cli 113 "$leaf"; then exit 1; fi
    unlink "$managed"
    touch "$root/WaylineCore.update"
    try_cli 113 "$leaf"
    [[ -d "$app" && ! -e "$root" && ! -e "$work/System/LaunchDaemons/$manifest" ]]
    try_cli 113 "$leaf"
    mv "$work/cli-saved" "$root"
    cp "$app/Contents/Resources/$manifest" "$work/System/LaunchDaemons/"
    chmod 644 "$work/System/LaunchDaemons/$manifest"
fi
fixture "$wrong"
expect_blocked 113 1 wrong-publisher
fixture "$leaf"
expect_blocked 0 0 still-loaded
expect_blocked 0 1 still-loaded
expect_blocked 113 0 still-loaded
touch "$root/Recovery/recovery.plist"
expect_blocked 113 1 recovery-pending
unlink "$root/Recovery/recovery.plist"
touch "$root/WaylineCore.update"
[[ "$(JOB=113 PROC=1 /bin/sh "$work/remove")" == ok ]]
[[ -d "$app" && ! -e "$root" && ! -e "$work/System/LaunchDaemons/$manifest" ]]
echo "PASS $1 managed Core identity, upgrade compatibility, legacy removal and recovery checks"
