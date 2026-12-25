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
cd "$root/test"
export WAYLINE_SIGNING_PASSWORD="$(/usr/bin/openssl rand -hex 24)"
printf '%s\n%s\n' "$WAYLINE_SIGNING_PASSWORD" "$WAYLINE_SIGNING_PASSWORD" | ./Scripts/create-release-identity.sh "$root" > "$root/result"
export WAYLINE_BUILD_IDENTITY="$(tail -1 "$root/result" | cut -d= -f2)"
export WAYLINE_SIGNING_P12="$(/usr/bin/base64 < "$root/Wayline-Release.p12")"
export WAYLINE_LOCAL_STAGE="$root/stage" WAYLINE_LOCAL_STAMP=20261224-010203
info="$root/Wayline.app/Contents/Info.plist"
export WAYLINE_LOCAL_VERSION="$(plutil -extract CFBundleShortVersionString raw "$info")"
export WAYLINE_LOCAL_BUILD="$(plutil -extract CFBundleVersion raw "$info")"
./Scripts/with-release-keychain.sh /bin/bash -eu -c '
    app="$1/Wayline.app"
    sign() { codesign -f --preserve-metadata=identifier,flags --timestamp=none --sign "$WAYLINE_BUILD_IDENTITY" "$1"; }
    sign "$app/Contents/Helpers/WaylineCore"
    sign "$app/Contents/Helpers/WaylineHelper"
    shasum -a 256 "$app/Contents/Helpers/WaylineCore" | cut -d" " -f1 | xxd -r -p > "$app/Contents/Resources/Core.sha256"
    sign "$app"
    cp -R "$app" "$WAYLINE_LOCAL_STAGE/"
    plutil -replace WaylineLocalBuild -string "$WAYLINE_LOCAL_STAMP" "$WAYLINE_LOCAL_STAGE/Wayline.app/Contents/Info.plist"
    sign "$WAYLINE_LOCAL_STAGE/Wayline.app"
    ./Scripts/dmg.sh --local "$2"
' test "$root" "$arch"
unset WAYLINE_SIGNING_PASSWORD WAYLINE_SIGNING_P12
"$root/test-install" "$root" "$(cat "$root/stage/image-path")" "$arch" "$WAYLINE_BUILD_IDENTITY" \
    "$WAYLINE_LOCAL_VERSION" "$WAYLINE_LOCAL_BUILD" "$WAYLINE_LOCAL_STAMP"
