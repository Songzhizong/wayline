#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/modules.sh
case "${1:-}" in
    ""|--universal)
        [[ $# == 0 || ( $# == 1 && "$1" == --universal ) ]] || exit 64
        product=.build/Wayline.app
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
    --release|--local-release)
        [[ $# == 1 || ( $# == 2 && ( "$2" == arm64 || "$2" == x86_64 ) ) ]] || exit 64
        if [[ "$1" == --release && -z "${WAYLINE_SERVICE_DIR:-}" ]]; then
            services="$(mktemp -d)"
            trap 'rm -r "$services"' EXIT
            python3 -I Scripts/service_library.py --fetch-release "$services"
            WAYLINE_SERVICE_DIR="$services" "$0" "$@"
            exit
        fi
        if [[ "$1" == --release && $# == 1 ]]; then
            "$0" --release arm64
            exec "$0" --release x86_64
        fi
        [[ $# == 2 ]] || exit 64
        export WAYLINE_SLICE="$2"
        slices=("$2")
        product=".build/release/$2/Wayline.app"
        if [[ "$1" == --local-release ]]; then
            [[ -n "${WAYLINE_RELEASE_KEYCHAIN:-}" && -n "${WAYLINE_LOCAL_STAGE:-}" ]]
            product="$WAYLINE_LOCAL_STAGE/Wayline.app"
        fi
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
# Both architectures compile the same app snapshot even if the editor saves mid-build.
cp -R Wayline "$work/Wayline"
if [[ "${1:-}" == --release ]]; then
    python3 -I Scripts/service_library.py --verify "$WAYLINE_SERVICE_DIR" --bundle "$work/Wayline/Resources/Routing"
fi
if [[ "$WAYLINE_CONFIGURATION" == debug ]]; then
    python3 -I Scripts/build-debug-app.py "$work" "${slices[@]}"
else
    for arch in "${slices[@]}"; do
        build_modules "$arch" "$work/$arch"
        sources=()
        while IFS= read -r file; do sources+=("$file"); done < <(find "$work/Wayline" -name '*.swift' | sort)
        xcrun swiftc -j 4 "${flags[@]}" "${options[@]}" -D COMMAND_LINE_BUILD -module-name Wayline "${sources[@]}" "${objects[@]}" -o "$dir/Wayline"
    done
fi
if [[ -n "${WAYLINE_SLICE:-}" ]]; then
    install -m 755 "$work/$WAYLINE_SLICE/Wayline" "$out/MacOS/Wayline"
    if [[ "${WAYLINE_CONFIGURATION:-debug}" == release ]]; then
        xcrun strip -S "$out/MacOS/Wayline"
    fi
else
    xcrun lipo -create "$work"/{arm64,x86_64}/Wayline -output "$out/MacOS/Wayline"
fi
cp Configuration/CommandLineInfo.plist "$out/Info.plist"
appID=local.wayline.app
if [[ "${1:-}" == --local-release ]]; then
    plutil -replace CFBundleShortVersionString -string "$WAYLINE_LOCAL_VERSION" "$out/Info.plist"
    plutil -replace CFBundleVersion -string "$WAYLINE_LOCAL_BUILD" "$out/Info.plist"
    plutil -insert WaylineLocalBuild -string "$WAYLINE_LOCAL_STAMP" "$out/Info.plist"
elif [[ "${1:-}" != --release ]]; then
    appID=local.wayline.app.dev
    plutil -replace CFBundleIdentifier -string "$appID" "$out/Info.plist"
    plutil -insert WaylineDevelopmentRoot -string "$PWD/Local" "$out/Info.plist"
fi
if [[ "$WAYLINE_CONFIGURATION" == debug ]]; then
    python3 -I Scripts/package-debug.py "$work/Wayline/Resources" "$out"
else
    bash Scripts/package-resources.sh "$work/Wayline/Resources" "$out" "$work"
    ./Scripts/embed-core.sh "$out"
    if [[ "$1" == --local-release && "${WAYLINE_LOCAL_REUSE_HELPER:-}" == 1 ]]; then
        install -m 755 "$WAYLINE_LOCAL_BASE/Contents/Helpers/WaylineHelper" "$out/Helpers/"
        install -m 644 "$WAYLINE_LOCAL_BASE/Contents/Resources/local.wayline.helper.plist" "$out/Resources/"
    else
        ./Scripts/embed-helper.sh "$out"
        if [[ "$1" == --local-release ]]; then
            plutil -insert WaylineLocalHelper -bool YES "$out/Info.plist"
        fi
    fi
fi
codesign --force --options runtime --timestamp=none --sign "$identity" "$product"
codesign --verify --strict --all-architectures \
    -R="identifier \"$appID\" and certificate leaf = H\"$identity\"" "$product"
touch "$product"
xcrun lipo -archs "$out/MacOS/Wayline"
if [[ "${1:-}" == --release ]]; then
    install -m 644 "WaylineCore/.build/WaylineCore-release-$WAYLINE_SLICE.tar.gz" "$(dirname "$destination")/WaylineCore-source.tar.gz"
fi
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
