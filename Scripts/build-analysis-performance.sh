#!/bin/bash
# Build a signed Release-optimized isolated app. Never install it or start the helper.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 2 && "$1" == /* && ! -e "$1" && ( "$2" == candidate || "$2" == baseline ) ]] || exit 64
umask 077
dest="$1"
mkdir "$dest"
root="$PWD"
arch=$(uname -m)
extra=(-D ANALYSIS_PERFORMANCE)
if [[ "$2" == baseline ]]; then
    git archive 7446abf Wayline WaylineCore Packages/WaylineKit Scripts/modules.sh | tar -x -C "$dest"
    extra=(-D BEFORE_ANALYSIS)
    sourceRoot="$dest"
else
    sourceRoot="$root"
    cp -R Wayline "$dest/"
    mkdir "$dest/WaylineCore"
    cp WaylineCore/{*.go,go.mod,go.sum,*.patch,compile.sh,source.py} "$dest/WaylineCore/"
fi
export WAYLINE_CONFIGURATION=release
(
    cd "$sourceRoot"
    source Scripts/modules.sh
    mkdir -p .build
    build_modules "$arch" "$dest/lib"
)
(
    cd "$dest/WaylineCore"
    python3 -I source.py --vendor
    ./compile.sh "$arch"
)
identity="$(python3 -I Scripts/signing.py)"
out="$dest/Wayline.app/Contents"
mkdir -p "$out/MacOS" "$out/Helpers" "$out/Resources"
install -m 755 "$dest/WaylineCore/WaylineCore" "$out/Helpers/WaylineCore"
codesign --force -i local.wayline.core --timestamp=none --sign "$identity" "$out/Helpers/WaylineCore"
shasum -a 256 "$out/Helpers/WaylineCore" | cut -d' ' -f1 | xxd -r -p > "$out/Resources/Core.sha256"
# Compile app
cp Configuration/CommandLineInfo.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string local.wayline.performance "$out/Info.plist"
bash Scripts/package-resources.sh "$dest/Wayline/Resources" "$out" "$dest"
cp Configuration/GeoIP/{Country.mmdb,Country.json} "$out/Resources/"
sed -i '' '/^@main$/d' "$dest/Wayline/App/WaylineApp.swift"
printf '\n' >> "$dest/Wayline/App/LocalProxy.swift"
cat Tests/AnalysisPerformance/Session.swift >> "$dest/Wayline/App/LocalProxy.swift"
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(find "$dest/Wayline" -name '*.swift' | sort)
xcrun swiftc -j 4 -swift-version 6 -parse-as-library -target "$arch-apple-macos15.0" -module-cache-path .build/cache \
    -I "$dest/lib/Modules" -I "$sourceRoot/Packages/WaylineKit/Sources/CWaylineHTTP/include" \
    -I "$sourceRoot/Packages/WaylineKit/.build/checkouts/Yams/Sources/CYaml/include" \
    -O -whole-module-optimization -num-threads 4 -D COMMAND_LINE_BUILD "${extra[@]}" -module-name Wayline \
    "${sources[@]}" "$dest/lib/libWaylineStandalone.a" -lcurl -o "$out/MacOS/Wayline"
xcrun strip -S "$out/MacOS/Wayline"
codesign --force --options runtime --timestamp=none --sign "$identity" "$dest/Wayline.app"
codesign --verify --strict "$dest/Wayline.app"
if [[ "$2" == candidate ]]; then
    xcrun swiftc -O -package-name waylinekit -swift-version 6 -parse-as-library -target "$arch-apple-macos15.0" \
        -module-cache-path .build/cache -I "$dest/lib/Modules" -I Packages/WaylineKit/Sources/CWaylineHTTP/include \
        -I Packages/WaylineKit/.build/checkouts/Yams/Sources/CYaml/include \
        Tests/AnalysisPerformance/Seed.swift "$dest/lib/libWaylineStandalone.a" -lcurl -o "$dest/seed"
fi
