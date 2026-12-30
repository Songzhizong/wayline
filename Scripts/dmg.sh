#!/bin/bash
# Build and verify only. No installation, background registration or network changes.
set -euo pipefail
cd "$(dirname "$0")/.."
local_slice=
if [[ $# == 2 && "$1" == --local ]]; then
    [[ -n "${WAYLINE_RELEASE_KEYCHAIN:-}" && ( "$2" == arm64 || "$2" == x86_64 ) ]]
    local_slice="$2"
    leaf="$(python3 -I Scripts/signing.py --release)"
elif [[ $# == 0 ]]; then
    leaf="$(python3 -I Scripts/signing.py --initialize --release)"
    WAYLINE_BUILD_IDENTITY="$leaf" ./Scripts/build.sh --release
elif [[ $# == 1 && "$1" == --package-only ]]; then
    leaf="$(python3 -I Scripts/signing.py --release)"
else
    echo "usage: $0 [--package-only]" >&2
    exit 64
fi
layout=Configuration/DiskImage
primary=.build/release/arm64/Wayline.app/Contents
intel=.build/release/x86_64/Wayline.app/Contents
if [[ -n "$local_slice" ]]; then
    primary="$WAYLINE_LOCAL_STAGE/Wayline.app/Contents"
fi
version="$(plutil -extract CFBundleShortVersionString raw "$primary/Info.plist")"
build="$(plutil -extract CFBundleVersion raw "$primary/Info.plist")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[0-9]+$ ]]
base="Wayline-$version"
image_base="$base-$build"
output=dist
if [[ -n "$local_slice" ]]; then
    [[ "$WAYLINE_LOCAL_STAMP" =~ ^[0-9]{8}-[0-9]{6}$ ]]
    [[ "$(plutil -extract WaylineLocalBuild raw "$primary/Info.plist")" == "$WAYLINE_LOCAL_STAMP" ]]
    [[ "$version" == "$WAYLINE_LOCAL_VERSION" && "$build" == "$WAYLINE_LOCAL_BUILD" ]]
    base="$image_base-Local-$WAYLINE_LOCAL_STAMP"
    image_base="$base"
    output=dist/local
else
    for item in Info.plist Resources/{WaylineCore-source.sha256,WaylineCore-SOURCE.txt,WaylineCore-Notices.txt,GPL-3.0.txt,Country.mmdb} \
                Resources/Routing/{services.json,Routing-Keys.txt,presets.json}; do
        cmp "$primary/$item" "$intel/$item"
    done
    if plutil -extract WaylineLocalBuild raw "$primary/Info.plist" >/dev/null 2>&1; then exit 1; fi
fi
mkdir -p "$output"
stage="$(mktemp -d "$PWD/.build/wayline-dist.XXXXXXXX")"
trap 'rm -r "$stage"' EXIT
sed -e "s/@VERSION@/$version/g" -e "s/@BUILD@/$build/g" -e "s/@IDENTITY@/$leaf/g" \
    "$layout/Install.txt" > "$stage/$base-Install.txt"
if [[ -z "$local_slice" ]]; then
    archive="$stage/$base-WaylineCore-source.tar.gz"
    cp .build/release/arm64/WaylineCore-source.tar.gz "$archive"
    cmp "$archive" .build/release/x86_64/WaylineCore-source.tar.gz
    shasum -a 256 < "$archive" | cut -d' ' -f1 | cmp - "$primary/Resources/WaylineCore-source.sha256" || {
        echo '源码归档与应用签名中记录的摘要不符，请使用同一批正式构建。' >&2
        exit 1
    }
    tar -xOf "$archive" WaylineCore-source/WaylineCore/COPYING | cmp - "$primary/Resources/GPL-3.0.txt"
    tar -xOf "$archive" WaylineCore-source/WaylineCore/SOURCE.txt | cmp - "$primary/Resources/WaylineCore-SOURCE.txt"
    tar -xOf "$archive" WaylineCore-source/Configuration/GeoIP/Country.mmdb | cmp - "$primary/Resources/Country.mmdb"
fi
cp "$primary/Resources/GPL-3.0.txt" "$stage/$base-GPL-3.0.txt"

export PYTHONPATH="$PWD/.build/dmg-tools"
if ! python3 -c 'import ds_store, mac_alias' 2>/dev/null; then
    python3 -m pip install --target "$PYTHONPATH" --only-binary=:all: --require-hashes -r "$layout/requirements.txt"
fi
xcrun swift "$layout/Background.swift" "$stage/install.tiff"
if [[ -z "$local_slice" ]]; then
    baseline="${WAYLINE_BASELINE_DIR:-$stage/baseline}"
    if [[ -z "${WAYLINE_BASELINE_DIR:-}" ]]; then
        mkdir "$baseline"
        python3 -I Scripts/release-baseline.py "$baseline"
    fi
    prior=("$baseline"/Wayline-*-Apple-Silicon.dmg)
    [[ ${#prior[@]} == 1 && -f "${prior[0]}" ]] || { echo 'Expected one baseline DMG pair' >&2; exit 1; }
    prior_base="${prior[0]%-Apple-Silicon.dmg}"
    [[ -f "$prior_base-Intel.dmg" ]]
fi
package_slice() (
slice="$1"
case "$slice" in
    arm64) chip=Apple-Silicon ;;
    x86_64) chip=Intel ;;
esac
app=".build/release/$slice/Wayline.app"
if [[ -n "$local_slice" ]]; then
    app="$WAYLINE_LOCAL_STAGE/Wayline.app"
    {
        echo "Wayline $version ($build) · 本地构建 $WAYLINE_LOCAL_STAMP"
        echo '本机自用包，与正式版共用数据。请勿分发。'
        echo "shasum -a 256 -c $base-$chip.dmg.sha256"
        sed -n '/^结果应为 OK/,$p' "$stage/$base-Install.txt" | sed '/^正式版源码：/d'
    } > "$stage/local.txt"
    mv "$stage/local.txt" "$stage/$base-Install.txt"
fi
verify_app() {
    ./Scripts/verify-release.sh "$1" "$leaf" "$slice"
    cmp "$1/Contents/Resources/Routing/services.json" "$primary/Resources/Routing/services.json"
    [[ ! -e "$1/Contents/Resources/WaylineCore-source.tar.gz" && -s "$1/Contents/Resources/WaylineCore-Notices.txt" ]]
    if [[ -z "$local_slice" ]]; then
        cmp "$1/Contents/Resources/WaylineCore-source.sha256" "$primary/Resources/WaylineCore-source.sha256"
    fi
    cmp "$1/Contents/Resources/GPL-3.0.txt" "$stage/$base-GPL-3.0.txt"
}
verify_app "$app"
work="$(mktemp -d "$PWD/.build/wayline-package.XXXXXXXX")"
mounted=false
cleanup() {
    if "$mounted"; then hdiutil detach "$work/mount" || return; fi
    rm -r "$work"
}
trap cleanup EXIT
name="$image_base-$chip"
volume="Wayline $version $chip"
mkdir "$work/mount"
hdiutil create -quiet -size 220m -fs HFS+ -volname "$volume" "$work/write.dmg"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$work/mount" "$work/write.dmg"
mounted=true
ditto --noextattr --noacl "$app" "$work/mount/Wayline.app"
cp "$stage/$base-Install.txt" "$work/mount/安装说明.txt"
ln -s /Applications "$work/mount/Applications"
mkdir "$work/mount/.background"
cp "$stage/install.tiff" "$work/mount/.background/install.tiff"
python3 "$layout/layout.py" "$work/mount" "$volume"
hdiutil detach -quiet "$work/mount"
mounted=false
hdiutil convert -quiet -format UDZO -o "$work/$name.dmg" "$work/write.dmg"
codesign --sign "$leaf" --timestamp=none --identifier local.wayline.image "$work/$name.dmg"
codesign --verify --strict -R="identifier \"local.wayline.image\" and certificate leaf = H\"$leaf\"" "$work/$name.dmg"
hdiutil verify -quiet "$work/$name.dmg"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$work/mount" "$work/$name.dmg"
mounted=true
[[ "$(readlink "$work/mount/Applications")" == /Applications ]]
[[ -s "$work/mount/.DS_Store" && ! -e "$work/mount/Wayline.pkg" ]]
cmp "$stage/$base-Install.txt" "$work/mount/安装说明.txt"
cmp "$stage/install.tiff" "$work/mount/.background/install.tiff"
verify_app "$work/mount/Wayline.app"
if [[ -z "$local_slice" ]]; then
    ./Scripts/verify-helper-update.sh "$prior_base-$chip.dmg" "$work/mount/Wayline.app" "$leaf" "$slice"
fi
hdiutil detach -quiet "$work/mount"
mounted=false
mv "$work/$name.dmg" "$stage/"
)
if [[ -n "$local_slice" ]]; then
    package_slice "$local_slice"
else
    package_slice arm64
    package_slice x86_64
fi
(
    cd "$stage"
    shopt -s nullglob
    for item in *.dmg *.tar.gz; do
        shasum -a 256 "$item" > "$item.sha256"
    done
    shasum -a 256 *.dmg *.tar.gz *.txt > "$base-SHA256SUMS"
    shasum -a 256 -c "$base-SHA256SUMS"
)
# Keep prior artifacts untouched until both images pass the read-only checks.
if [[ -n "$local_slice" ]]; then
    images=("$stage/$base"-*.dmg)
    printf '%s/%s\n' "$output" "${images[0]##*/}" > "$WAYLINE_LOCAL_STAGE/image-path"
    for asset in "${images[0]}" "${images[0]}.sha256"; do
        mv "$asset" "$output/"
        echo "$output/${asset##*/}"
    done
    exit 0
fi
for asset in "$stage/$base"-*; do
    mv "$asset" dist/
    printf 'dist/%s\n' "${asset##*/}"
done
