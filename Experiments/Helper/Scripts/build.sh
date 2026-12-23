#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
[[ $EUID != 0 ]]
version=${1:-1}
[[ $version =~ ^[1-9][0-9]*$ ]]
identity=$(Scripts/identity.sh)
[[ $identity =~ ^[A-F0-9]{40}$ ]]
variant=${2:-NORMAL}
case "$variant" in NORMAL|CONTROL|SLOW|RESTART|PLAIN) ;; *) exit 64;; esac
out=.build/v$version
opts=(--options runtime)
if [[ $variant != NORMAL ]]; then out=$out-$variant; fi
if [[ $variant == PLAIN ]]; then opts=(); fi
mkdir -p "$out" .build/cache .build/temp
export TMPDIR="$PWD/.build/temp"
app=$out/WaylineHelperLab.app
id=local.wayline.helperlab.xpc
helper=$app/Contents/XPCServices/$id.xpc
mkdir -p "$helper/Contents/MacOS" "$app/Contents/MacOS"
echo "let leaf = \"$identity\"" > "$out/Signing.swift"
echo "let buildVersion = \"$version\"" > "$out/Version.swift"
for role in Helper Client; do
    bundle=$helper
    bid=$id
    kind=XPC!
    extra='<key>XPCService</key><dict><key>ServiceType</key><string>Application</string></dict>'
    if [[ $role == Client ]]; then
        bundle=$app
        bid=local.wayline.helperlab.app
        kind=APPL
        extra=''
    fi
    cat > "$bundle/Contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$role</string>
<key>CFBundleIdentifier</key><string>$bid</string>
<key>CFBundlePackageType</key><string>$kind</string>
<key>CFBundleVersion</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
$extra
</dict></plist>
PLIST
    plutil -lint "$bundle/Contents/Info.plist"
    for arch in arm64 x86_64; do
        xcrun swiftc -D "$variant" -swift-version 6 -target "$arch-apple-macosx15.0" -module-cache-path .build/cache Sources/{Shared,$role}.swift "$out/Version.swift" "$out/Signing.swift" -o "$out/$role-$arch"
    done
    bin=$bundle/Contents/MacOS/$role
    xcrun lipo -create "$out/$role-"{arm64,x86_64} -output "$bin"
    arches=$(xcrun lipo -archs "$bin")
    [[ $arches == "x86_64 arm64" || $arches == "arm64 x86_64" ]]
    codesign -f --timestamp=none ${opts[@]+"${opts[@]}"} -s "$identity" "$bundle"
    codesign --verify --strict --all-architectures -R="identifier \"$bid\" and certificate leaf = H\"$identity\"" "$bundle"
    codesign -dvvr- "$bundle" 2>&1 | grep -E 'flags=|designated|Format='
done
