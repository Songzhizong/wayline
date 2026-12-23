#!/bin/bash
set -euo pipefail
out="$1"
if [[ "${CONFIGURATION:-}" == Release ]]; then export WAYLINE_CONFIGURATION=release; fi
cd "$(dirname "$0")/.."
identity="$(python3 -I Scripts/signing.py --initialize)"
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
slices=(x86_64 arm64)
if [[ -n "${WAYLINE_SLICE:-}" ]]; then slices=("$WAYLINE_SLICE"); fi
for arch in "${slices[@]}"; do
    args=(--package-path Packages/WaylineKit -c "${WAYLINE_CONFIGURATION:-debug}" --triple "$arch-apple-macosx15.0"
          -Xswiftc -target -Xswiftc "$arch-apple-macosx15.0")
    if [[ "$(xcode-select -p)" == */CommandLineTools && "$(swift --version 2>&1)" == *"Swift version 6.4."* ]]; then
        args+=(--build-system native)
    fi
    if [[ "${WAYLINE_CONFIGURATION:-debug}" == release ]]; then
        # Exclude the debug map before ld computes LC_UUID. Stripping it after
        # linking leaves checkout paths and object timestamps reflected in the UUID.
        args+=(-Xlinker -S)
    fi
    xcrun swift build "${args[@]}" --product WaylineHelper
    bin="$(xcrun swift build "${args[@]}" --show-bin-path)"
    cp "$bin/WaylineHelper" "$work/$arch"
    # The privileged executable must never resolve libraries through developer tools.
    while IFS= read -r entry; do
        [[ "$entry" == /usr/lib/swift ]] && continue
        xcrun install_name_tool -delete_rpath "$entry" "$work/$arch"
    done < <(otool -l "$work/$arch" | awk '/cmd LC_RPATH/ {getline; getline; print $2}')
    otool -l "$work/$arch" | awk '/cmd LC_RPATH/ {getline; getline; if ($2 != "/usr/lib/swift") exit 1}'
done
mkdir -p "$out/Helpers" "$out/Resources"
# Incremental builds must not also advertise the retired SMAppService daemon.
rm -f "$out/Library/LaunchDaemons/local.wayline.helper.plist"
label=local.wayline.helper
name=WaylineHelper
if [[ "${WAYLINE_CONFIGURATION:-debug}" == debug ]]; then
    label=local.wayline.helper.dev
    name=WaylineDevSvc
    rm -f "$out/Helpers/WaylineHelper" "$out/Resources/local.wayline.helper.plist"
else
    rm -f "$out/Helpers/WaylineDevSvc" "$out/Resources/local.wayline.helper.dev.plist"
fi
daemon="$out/Helpers/$name"
if [[ -n "${WAYLINE_SLICE:-}" ]]; then
    install -m 755 "$work/$WAYLINE_SLICE" "$daemon"
    if [[ "${WAYLINE_CONFIGURATION:-debug}" == release ]]; then
        xcrun strip -S "$daemon"
    fi
else
    xcrun lipo -create "$work"/{arm64,x86_64} -output "$daemon"
fi
codesign --force --options runtime --timestamp=none --identifier "$label" --sign "$identity" "$daemon"
codesign --verify --strict --all-architectures \
    -R="identifier \"$label\" and certificate leaf = H\"$identity\"" "$daemon"
archs="$(xcrun lipo -archs "$daemon")"
if [[ -n "${WAYLINE_SLICE:-}" ]]; then
    [[ "$archs" == "$WAYLINE_SLICE" ]]
else
    [[ "$archs" == "x86_64 arm64" || "$archs" == "arm64 x86_64" ]]
fi
otool -arch all -L "$daemon" | awk '/^\t/ && $1 !~ /^\/(usr\/lib|System\/Library)\// {exit 1}'
plutil -lint "Configuration/$label.plist"
install -m 644 "Configuration/$label.plist" "$out/Resources/"
