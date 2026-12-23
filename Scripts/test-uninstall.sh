#!/bin/bash
# Exercise the fixed maintenance script with temporary paths, no elevation.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $EUID != 0 ]]
if [[ $# == 0 ]]; then
    "$0" release
    exec "$0" debug
fi
work=$(mktemp -d /private/tmp/wayline-uninstall.XXXXXXXX)
trap 'rm -r "$work"' EXIT
name=WaylineHelper
root="$work/System/Wayline"
manifest=local.wayline.helper.plist
if [[ $1 == debug ]]; then
    name=WaylineDevSvc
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
touch "$root/Recovery/transaction.lock"
cp /usr/bin/true "$root/$name"
chmod 755 "$root/$name"
# Use the actual Swift implementation to generate the script, never run the
# AppleScript authorization entry point or access a live service.
cat > "$work/Check.swift" <<'SWIFT'
import Foundation
enum HelperIdentity {
    static let clientID = "local.wayline.app", name = "WaylineHelper", root = "/Library/Wayline"
    static let label = "local.wayline.helper", mach = label + ".proxy"
    static let executable = "/Library/Wayline/WaylineHelper", plist = "/Library/LaunchDaemons/" + label + ".plist"
    static let app = CommandLine.arguments[1]
    static func requirement(client: Bool, core: Bool = false) throws -> String { "always" }
}
enum HelperFailure: Error { case installation, publication, approval, service, identity }
SWIFT
sed -n '/^public enum ServiceOperation/,/^}/p' Packages/WaylineKit/Sources/WaylineSystemProxy/ServiceFiles.swift >> "$work/Check.swift"
sed -e '/import WaylineSystemProxy/d' -e '/private static func authorize(/,$d' Wayline/App/ServiceInstaller.swift >> "$work/Check.swift"
cat >> "$work/Check.swift" <<'SWIFT'
    static func authorize(_ script: String) throws -> String { fatalError() }
    static func fixture() throws {
        print(try script(.remove(UUID(uuidString: CommandLine.arguments[2])!, drained: false)))
    }
}
try ServiceInstaller.fixture()
SWIFT
if [[ $1 == debug ]]; then
    sed -i '' 's|/Library/Wayline|/Library/WaylineDev|g;s|WaylineHelper|WaylineDevSvc|g;s/local.wayline.app"/local.wayline.app.dev"/g;s/local.wayline.helper"/local.wayline.helper.dev"/g' "$work/Check.swift"
fi
xcrun swiftc -swift-version 6 "$work/Check.swift" -o "$work/check"
"$work/check" "$app" "$(cat "$root/installation")" > "$work/original"
{
    echo 'launchctl() { test "$1" = print || exit 3; return "$JOB"; }'
    echo 'pgrep() { return "$PROC"; }'
    sed -e "s|/Library|$work/System|g" -e "s/0:755/$EUID:755/g" -e "s/0:644/$EUID:644/g" "$work/original"
} > "$work/remove"
if grep -E '/Library|/Applications|osascript' "$work/remove"; then exit 1; fi
expect_blocked() {
    if JOB="$1" PROC="$2" /bin/sh "$work/remove"; then echo "unsafe removal" >&2; exit 1; fi
    [[ -d "$app" && -f "$root/$name" && -f "$work/System/LaunchDaemons/$manifest" ]]
}
expect_blocked 0 1
expect_blocked 1 1
expect_blocked 113 0
expect_blocked 113 2
touch "$root/Recovery/recovery.plist"
expect_blocked 113 1
unlink "$root/Recovery/recovery.plist"
touch "$root/unrelated"
expect_blocked 113 1
unlink "$root/unrelated"
mv "$root/installation" "$work/id"
uuidgen > "$root/installation"
expect_blocked 113 1
mv "$work/id" "$root/installation"
JOB=113 PROC=1 /bin/sh "$work/remove"
[[ -d "$app" && ! -e "$root" && ! -e "$work/System/LaunchDaemons/$manifest" ]]
echo "PASS $1 removal guards, disabled service, installation identity and recovery checks"
