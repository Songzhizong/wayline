#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/modules.sh
case "${1:-}" in
    ""|--universal)
        [[ $# == 0 || ( $# == 1 && "$1" == --universal ) ]] || exit 64
        product=.build/Wayline.app
        options=(-D DEBUG)
        export WAYLINE_CONFIGURATION=debug
        if [[ $# == 0 ]]; then
            if [[ "$(sysctl -in hw.optional.arm64)" == 1 ]]; then
                export WAYLINE_SLICE=arm64
            else
                export WAYLINE_SLICE=x86_64
            fi
            slices=("$WAYLINE_SLICE")
        else
            unset WAYLINE_SLICE
            slices=(x86_64 arm64)
        fi
        ;;
    --release)
        if [[ $# == 1 ]]; then
            "$0" --release arm64
            exec "$0" --release x86_64
        fi
        [[ "$2" == arm64 || "$2" == x86_64 ]] || exit 64
        export WAYLINE_SLICE="$2"
        slices=("$2")
        product=".build/release/$2/Wayline.app"
        options=(-O -whole-module-optimization -num-threads 4)
        export WAYLINE_CONFIGURATION=release
        ;;
    *) echo "usage: $0 [--universal | --release [arm64|x86_64]]" >&2; exit 64 ;;
esac
destination="$product"
work=
finish_build() {
    local status=$?
    if (( status != 0 )); then
        echo "构建失败，未发布新版 ${destination}，请勿启动旧产物。" >&2
    fi
    if [[ -n "${work:-}" ]]; then rm -r "$work"; fi
}
trap finish_build EXIT
identity="$(python3 -I Scripts/signing.py --initialize)"
export WAYLINE_BUILD_IDENTITY="$identity"
mkdir -p "$(dirname "$destination")"
work="$(mktemp -d .build/wayline-build.XXXXXXXX)"
product="$work/Wayline.app"
out="$product/Contents"
mkdir -p "$out/MacOS"
# Compile both slices from one snapshot even when the editor saves during a build.
cp -R Wayline "$work/Wayline"
for arch in "${slices[@]}"; do
    build_modules "$arch" "$work/$arch"
    sources=()
    while IFS= read -r file; do sources+=("$file"); done < <(find "$work/Wayline" -name '*.swift' | sort)
    xcrun swiftc -j 4 "${flags[@]}" "${options[@]}" -D COMMAND_LINE_BUILD -module-name Wayline "${sources[@]}" "${objects[@]}" -o "$dir/Wayline"
done
if [[ -n "${WAYLINE_SLICE:-}" ]]; then
    install -m 755 "$work/$WAYLINE_SLICE/Wayline" "$out/MacOS/Wayline"
    if [[ "${WAYLINE_CONFIGURATION:-debug}" == release ]]; then
        xcrun strip -S "$out/MacOS/Wayline"
    fi
else
    xcrun lipo -create "$work"/{arm64,x86_64}/Wayline -output "$out/MacOS/Wayline"
fi
mkdir -p "$out/Resources"
if catalog_tool="$(xcrun --find xcstringstool 2>/dev/null)"; then
    for catalog in "$work"/Wayline/Resources/*.xcstrings; do
        "$catalog_tool" compile --output-directory "$out/Resources" "$catalog"
    done
else
    for catalog in "$work"/Wayline/Resources/*.xcstrings; do
        python3 -I Scripts/compile-string-catalog.py "$catalog" "$out/Resources"
    done
fi
cp Wayline/Resources/Flags/Flag-*.png Wayline/Resources/Flags/CircleFlags-LICENSE.txt "$out/Resources/"
cp Wayline/Resources/Service-*.svg Wayline/Resources/SubscriptionFolder.png Wayline/Resources/WaylineBrand.png "$out/Resources/"
cp Wayline/Resources/Icons/Tabler/server-2.svg "$out/Resources/Tabler-server-2.svg"
cp Wayline/Resources/Icons/Tabler/route.svg "$out/Resources/Tabler-route.svg"
cp Wayline/Resources/Icons/Tabler/LICENSE.txt "$out/Resources/Tabler-LICENSE.txt"
mkdir -p "$work/AppIcon.iconset"
cp Wayline/Resources/Assets.xcassets/AppIcon.appiconset/*.png "$work/AppIcon.iconset/"
iconutil --convert icns "$work/AppIcon.iconset" --output "$out/Resources/WaylineCat.icns"
cp Configuration/CommandLineInfo.plist "$out/Info.plist"
appID=local.wayline.app
if [[ "${1:-}" != --release ]]; then
    appID=local.wayline.app.dev
    plutil -replace CFBundleIdentifier -string "$appID" "$out/Info.plist"
    plutil -insert WaylineDevelopmentRoot -string "$PWD/Local" "$out/Info.plist"
fi
./Scripts/embed-core.sh "$out"
./Scripts/embed-helper.sh "$out"
codesign --force --options runtime --timestamp=none --sign "$identity" "$product"
codesign --verify --strict --all-architectures \
    -R="identifier \"$appID\" and certificate leaf = H\"$identity\"" "$product"
touch "$product"
xcrun lipo -archs "$out/MacOS/Wayline"
# Publish only a verified bundle. A failed swap leaves the previous app intact.
if [[ -e "$destination" ]]; then
    xcrun swift -module-cache-path .build/cache -e 'import Darwin
        let paths = Array(CommandLine.arguments.suffix(2))
        if renamex_np(paths[0], paths[1], UInt32(RENAME_SWAP)) != 0 {
            perror("renamex_np")
            exit(1)
        }' "$product" "$destination"
else
    mv "$product" "$destination"
fi
