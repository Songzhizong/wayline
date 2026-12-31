#!/bin/bash
# Exercise packaging and installation using a disposable identity and an isolated app copy.
set -euo pipefail
cd "$(dirname "$0")/.."
arch=x86_64
if [[ "$(sysctl -in hw.optional.arm64)" == 1 ]]; then arch=arm64; fi
source_app="${1:-.build/release/$arch/Wayline.app}"
[[ -d "$source_app" ]] || { echo "请提供本机架构正式构建副本。"; exit 1; }
root="$(mktemp -d)"
trap 'rm -r "$root"' EXIT
mkdir -p "$root/test/.build" "$root/stage"
# Fail permission setup in an isolated copy. Publication must not replace the old installation ID.
cp Packages/WaylineKit/Sources/WaylineApplication/SetupRecord.swift "$root/Permissions.swift"
cat >> "$root/Permissions.swift" <<'SWIFT'

private func fchmod(_ fd: Int32, _ mode: mode_t) -> Int32 { -1 }
// The Swift interpreter may include frontend flags before the script arguments.
let root = URL(fileURLWithPath: CommandLine.arguments.last!)
let id = UUID()
let record = SetupRecord(root: root, installation: id)
try Data((id.uuidString + "\nlocal").utf8).write(to: root.appending(path: "setup-v1"))
do {
    _ = try record.transfer(to: UUID(), reusingService: false)
    fatalError("expected permission failure")
} catch CocoaError.fileWriteNoPermission {}
precondition(record.completed == .local)
let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
precondition(!remaining.contains { $0.hasPrefix(".setup-") })
SWIFT
xcrun swift -swift-version 6 "$root/Permissions.swift" "$root"
xcrun swiftc -swift-version 6 -parse-as-library -D LOCAL_INSTALL_TEST Wayline/App/{UpdateArchive,UpdateImage,UpdateLaunch}.swift \
    Packages/WaylineKit/Sources/WaylineApplication/SetupRecord.swift \
    Packages/WaylineKit/Sources/WaylineProxyService/{InstalledFile,HelperProtocol,ServiceFiles}.swift \
    Packages/WaylineKit/Sources/WaylineApplication/ReleaseCheck.swift Scripts/LocalInstall.swift Tests/LocalInstallTests.swift -o "$root/test-install"
cp -R Scripts Configuration "$root/test/"
if [[ -d .build/dmg-tools ]]; then cp -R .build/dmg-tools "$root/test/.build/"; fi
cp -R "$source_app" "$root/Wayline.app"
# Exercise the real headless entry point and swap, substituting only its XPC
# peer. This executable can only touch the disposable copy next to the app.
sed -n '/^@main$/,/^}/p' Wayline/App/WaylineApp.swift > "$root/Entry.swift"
cat >> "$root/Entry.swift" <<'SWIFT'
import Foundation
enum WaylineApp { static func main() { exit(64) } }
enum HelperClient {
    static func synchronizeCore(installation: UUID) async throws {
        let bundle = Bundle.main.bundleURL
        let dir = bundle.deletingLastPathComponent()
        let expected = try String(contentsOf: dir.appending(path: "expected-id"), encoding: .utf8)
        guard expected == installation.uuidString else { exit(65) }
        let image = try Data(contentsOf: bundle.appending(path: "Contents/Helpers/WaylineCore"))
        try image.write(to: dir.appending(path: "Library/Wayline/WaylineCore"), options: .atomic)
    }
}
SWIFT
xcrun swiftc -swift-version 6 -parse-as-library Wayline/App/{UpdateArchive,UpdateLaunch}.swift "$root/Entry.swift" -o "$root/fixture"
xcrun clang Tests/Helper/Core.c -o "$root/old-core"
cd "$root/test"
export WAYLINE_SIGNING_PASSWORD="$(/usr/bin/openssl rand -hex 24)"
printf '%s\n%s\n' "$WAYLINE_SIGNING_PASSWORD" "$WAYLINE_SIGNING_PASSWORD" | ./Scripts/create-release-identity.sh "$root" > "$root/result"
export WAYLINE_BUILD_IDENTITY="$(tail -1 "$root/result" | cut -d= -f2)"
export WAYLINE_SIGNING_P12="$(/usr/bin/base64 < "$root/Wayline-Release.p12")"
export WAYLINE_LOCAL_STAGE="$root/stage" WAYLINE_LOCAL_STAMP=20261224-010203
info="$root/Wayline.app/Contents/Info.plist"
source Scripts/local-version.sh
plutil -replace CFBundleShortVersionString -string 0.2.1 "$info"
plutil -replace CFBundleVersion -string 20 "$info"
git init -q
git add Configuration/CommandLineInfo.plist
git -c user.name=Test -c user.email=user@example.org commit -qm initial
local_dmg_version "$info"
[[ "$WAYLINE_LOCAL_VERSION-$WAYLINE_LOCAL_BUILD" == 0.2.1-20 ]]
plutil -replace CFBundleShortVersionString -string 0.3.0 Configuration/CommandLineInfo.plist
plutil -replace CFBundleVersion -string 21 Configuration/CommandLineInfo.plist
git -c user.name=Test -c user.email=user@example.org commit -qam release
git tag v0.3.0
git tag v0.4.0-beta
plutil -replace CFBundleVersion -string 22 Configuration/CommandLineInfo.plist
local_dmg_version "$info"
[[ "$WAYLINE_LOCAL_VERSION-$WAYLINE_LOCAL_BUILD" == 0.3.0-21 ]]
./Scripts/with-release-keychain.sh /bin/bash -eu -c '
    app="$1/Wayline.app"
    sign() { codesign -f --preserve-metadata=identifier,flags --timestamp=none --sign "$WAYLINE_BUILD_IDENTITY" "$1"; }
    sign "$app/Contents/Helpers/WaylineCore"
    sign "$app/Contents/Helpers/WaylineHelper"
    shasum -a 256 "$app/Contents/Helpers/WaylineCore" | cut -d" " -f1 | xxd -r -p > "$app/Contents/Resources/Core.sha256"
    cp "$1/fixture" "$app/Contents/MacOS/Wayline"
    codesign -f --options runtime --timestamp=none -i local.wayline.app -s "$WAYLINE_BUILD_IDENTITY" "$app"
    cp -R "$app" "$WAYLINE_LOCAL_STAGE/"
    cp "$1/old-core" "$app/Contents/Helpers/WaylineCore"
    codesign -f --options runtime --timestamp=none -i local.wayline.core -s "$WAYLINE_BUILD_IDENTITY" "$app/Contents/Helpers/WaylineCore"
    shasum -a 256 "$app/Contents/Helpers/WaylineCore" | cut -d" " -f1 | xxd -r -p > "$app/Contents/Resources/Core.sha256"
    sign "$app"
    # An older installed app may still contain the archive. Only the new app omits it.
    resources="$WAYLINE_LOCAL_STAGE/Wayline.app/Contents/Resources"
    if [[ -f "$resources/WaylineCore-source.tar.gz" ]]; then
        python3 -I Scripts/core-notices.py "$resources/WaylineCore-source.tar.gz" > "$resources/WaylineCore-Notices.txt"
        rm "$resources/WaylineCore-source.tar.gz"
    fi
    plutil -replace CFBundleShortVersionString -string "$WAYLINE_LOCAL_VERSION" "$WAYLINE_LOCAL_STAGE/Wayline.app/Contents/Info.plist"
    plutil -replace CFBundleVersion -string "$WAYLINE_LOCAL_BUILD" "$WAYLINE_LOCAL_STAGE/Wayline.app/Contents/Info.plist"
    plutil -replace WaylineLocalBuild -string "$WAYLINE_LOCAL_STAMP" "$WAYLINE_LOCAL_STAGE/Wayline.app/Contents/Info.plist"
    sign "$WAYLINE_LOCAL_STAGE/Wayline.app"
    ./Scripts/dmg.sh --local "$2"
    cp "$1/fixture" "$1/new-helper"
    codesign -f --options runtime --timestamp=none -i local.wayline.helper -s "$WAYLINE_BUILD_IDENTITY" "$1/new-helper"
' test "$root" "$arch"
unset WAYLINE_SIGNING_PASSWORD WAYLINE_SIGNING_P12
image="$(cat "$root/stage/image-path")"
check_update() {
    GITHUB_OUTPUT="$root/output" ./Scripts/verify-helper-update.sh "$image" "$1" "$WAYLINE_BUILD_IDENTITY" "$arch"
    grep -Fxq "reauthorize_$arch=$2" "$root/output"
    rm "$root/output"
}
check_update "$root/Wayline.app" false  # Only WaylineCore differs.
candidate="$root/stage/Wayline.app"
check_update "$candidate" false
helper="$candidate/Contents/Helpers/WaylineHelper"
mv "$helper" "$root/original-helper"
mv "$root/new-helper" "$helper"
check_update "$candidate" true
mv -f "$root/original-helper" "$helper"
plist="$candidate/Contents/Resources/local.wayline.helper.plist"
echo >> "$plist"
check_update "$candidate" true
rm "$plist"
if ./Scripts/verify-helper-update.sh "$image" "$candidate" "$WAYLINE_BUILD_IDENTITY" "$arch"; then
    echo "Missing launchd configuration passed verification" >&2
    exit 1
fi
"$root/test-install" "$root" "$image" "$arch" "$WAYLINE_BUILD_IDENTITY" \
    "$WAYLINE_LOCAL_VERSION" "$WAYLINE_LOCAL_BUILD" "$WAYLINE_LOCAL_STAMP"
