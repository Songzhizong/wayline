#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
[[ $EUID != 0 ]]
Scripts/build.sh 1
export TMPDIR="$PWD/.build/temp"
identity=$(Scripts/identity.sh)
app=.build/v1/WaylineHelperLab.app
client=Contents/MacOS/Client
helper=Contents/XPCServices/local.wayline.helperlab.xpc.xpc
tmp=$(mktemp -d "$PWD/.build/fixtures.XXXXXXXX")
trap 'rm -r "$tmp"' EXIT
for mode in ok wrongID wrongLeaf mismatch; do
    echo "== $mode"
    "$app/$client" "$mode"
done

fixture() {
    local source=$1 label=$2 key=$3 id=$4 mode=$5
    local copy=$tmp/$label.app
    echo "== $label"
    cp -R "$source" "$copy"
    plutil -replace CFBundleIdentifier -string "$id" "$copy/Contents/Info.plist"
    codesign -f --timestamp=none -o runtime -s "$key" "$copy"
    codesign --verify --strict --all-architectures "$copy"
    codesign -dvv "$copy" 2>&1 | grep -E 'Identifier=|Signature=|Authority='
    cmp "$source/$helper/Contents/MacOS/Helper" "$copy/$helper/Contents/MacOS/Helper"
    "$copy/$client" "$mode"
}
fixture "$app" wrongClient "$identity" local.wayline.helperlab.testclient reject
fixture "$app" adhoc - local.wayline.helperlab.app reject
Scripts/build.sh 1 CONTROL
control=.build/v1-CONTROL/WaylineHelperLab.app
"$control/$client" reject
fixture "$control" matchingControl "$identity" local.wayline.helperlab.testclient ok

for variant in SLOW RESTART PLAIN; do
    Scripts/build.sh 1 "$variant"
    case $variant in SLOW) mode=timeout;; RESTART) mode=restart;; PLAIN) mode=ok;; esac
    ".build/v1-$variant/WaylineHelperLab.app/$client" "$mode"
done

Scripts/build.sh 2
new=.build/v2/WaylineHelperLab.app
for part in . "$helper"; do
    first=$(codesign -dr- "$app/$part" 2>&1 | grep '^designated')
    second=$(codesign -dr- "$new/$part" 2>&1 | grep '^designated')
    [[ "$first" == "$second" ]]
    for arch in arm64 x86_64; do
        oldhash=$(codesign --arch "$arch" -dvvv "$app/$part" 2>&1 | grep '^CDHash=')
        newhash=$(codesign --arch "$arch" -dvvv "$new/$part" 2>&1 | grep '^CDHash=')
        [[ "$oldhash" != "$newhash" ]]
        echo "$part $arch $oldhash -> $newhash"
    done
done
"$new/$client"
"$app/$client"
xcrun swiftc -swift-version 6 -parse-as-library -module-cache-path .build/cache Tests/Recovery.swift -o .build/recovery
.build/recovery
echo "PASS stage B"
