#!/bin/bash
set -euo pipefail
resources="$1"
out="$2"
work="$3"
mkdir -p "$out/Resources"
cp -R "$resources/Routing" "$out/Resources/"
if catalog_tool="$(xcrun --find xcstringstool 2>/dev/null)"; then
    for catalog in "$resources"/*.xcstrings; do
        "$catalog_tool" compile --output-directory "$out/Resources" "$catalog"
    done
else
    for catalog in "$resources"/*.xcstrings; do
        python3 -I Scripts/compile-string-catalog.py "$catalog" "$out/Resources"
    done
fi
cp "$resources"/Flags/Flag-*.png "$resources"/Flags/CircleFlags-LICENSE.txt "$out/Resources/"
cp "$resources"/PublicSuffixList.txt "$resources"/Service-*.svg "$resources"/SubscriptionFolder.png "$resources"/WaylineBrand.png "$out/Resources/"
cp "$resources"/Websites/Website-* "$out/Resources/"
cp "$resources"/Icons/Personal/*.svg "$out/Resources/"
mkdir -p "$work/AppIcon.iconset"
icon=AppIcon
if [[ "${WAYLINE_CONFIGURATION:-release}" == debug ]]; then icon=AppIconDev; fi
cp "$resources/Assets.xcassets/$icon.appiconset/"*.png "$work/AppIcon.iconset/"
iconutil --convert icns "$work/AppIcon.iconset" --output "$out/Resources/WaylineCat.icns"
