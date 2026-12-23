#!/bin/bash
# Read-only verification of a mounted or installed release. No local signing key required.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
if [[ $# != 3 || ! $2 =~ ^[0-9A-Fa-f]{40}$ || ( $3 != arm64 && $3 != x86_64 ) ]]; then
    echo "Usage: $0 <Wayline.app> <trusted publisher fingerprint> arm64|x86_64" >&2
    exit 64
fi
bundle="$1"
leaf="$2"
arch="$3"
info="$bundle/Contents/Info.plist"
resources="$bundle/Contents/Resources"
[[ "$(plutil -extract CFBundleIdentifier raw "$info")" == local.wayline.app ]]
if plutil -extract WaylineDevelopmentRoot raw "$info" >/dev/null 2>&1; then
    echo 'Unexpected development configuration.' >&2
    exit 1
fi
codesign --verify --strict --deep --all-architectures "$bundle"
for pair in app:MacOS/Wayline helper:Helpers/WaylineHelper core:Helpers/WaylineCore; do
    binary="$bundle/Contents/${pair#*:}"
    codesign --verify --strict --all-architectures \
        -R="identifier \"local.wayline.${pair%:*}\" and certificate leaf = H\"$leaf\"" "$binary"
    [[ "$(file -b "$binary")" == "Mach-O 64-bit executable $arch"* ]]
    if grep -aFq '/Users/' "$binary"; then
        echo "Unexpected home path in ${pair#*:}" >&2
        exit 1
    fi
done
shasum -a 256 "$bundle/Contents/Helpers/WaylineCore" | cut -d' ' -f1 | xxd -r -p | cmp - "$resources/Core.sha256"
sourceArchive="$resources/WaylineCore-source.tar.gz"
tar -xOf "$sourceArchive" WaylineCore-source/WaylineCore/COPYING | cmp - "$resources/GPL-3.0.txt"
tar -xOf "$sourceArchive" WaylineCore-source/WaylineCore/SOURCE.txt | cmp - "$resources/WaylineCore-SOURCE.txt"
tar -xOf "$sourceArchive" WaylineCore-source/Configuration/GeoIP/Country.mmdb | cmp - "$resources/Country.mmdb"
echo "Wayline $(plutil -extract CFBundleVersion raw "$info") ($arch) verified."
