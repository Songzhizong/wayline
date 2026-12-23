#!/bin/bash
# Build and verify only. No installation, background registration or network changes.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# == 0 ]]; then
    leaf="$(python3 -I Scripts/signing.py --initialize --release)"
    WAYLINE_BUILD_IDENTITY="$leaf" ./Scripts/build.sh --release
elif [[ $# == 1 && "$1" == --package-only ]]; then
    leaf="$(python3 -I Scripts/signing.py --release)"
else
    echo "usage: $0 [--package-only]" >&2
    exit 64
fi
layout=Configuration/DiskImage
arm=.build/release/arm64/Wayline.app/Contents
intel=.build/release/x86_64/Wayline.app/Contents
version="$(plutil -extract CFBundleShortVersionString raw "$arm/Info.plist")"
build="$(plutil -extract CFBundleVersion raw "$arm/Info.plist")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[0-9]+$ ]]
base="Wayline-$version-$build"
for item in Info.plist Resources/{WaylineCore-source.tar.gz,WaylineCore-SOURCE.txt,GPL-3.0.txt}; do
    cmp "$arm/$item" "$intel/$item"
done
mkdir -p dist
stage="$(mktemp -d "$PWD/.build/wayline-dist.XXXXXXXX")"
trap 'rm -r "$stage"' EXIT
sed -e "s/@VERSION@/$version/g" -e "s/@BUILD@/$build/g" -e "s/@IDENTITY@/$leaf/g" \
    "$layout/Install.txt" > "$stage/$base-Install.txt"
cp "$arm/Resources/WaylineCore-source.tar.gz" "$stage/$base-WaylineCore-source.tar.gz"
cp "$arm/Resources/GPL-3.0.txt" "$stage/$base-GPL-3.0.txt"

export PYTHONPATH="$PWD/.build/dmg-tools"
if ! python3 -c 'import ds_store, mac_alias' 2>/dev/null; then
    python3 -m pip install --target "$PYTHONPATH" ds_store==1.3.4 mac_alias==2.2.4
fi
xcrun swift "$layout/Background.swift" "$stage/install.tiff"
baseline="${WAYLINE_BASELINE_DIR:-$stage/baseline}"
if [[ -z "${WAYLINE_BASELINE_DIR:-}" ]]; then
    mkdir "$baseline"
    python3 -I Scripts/release-baseline.py "$baseline"
fi
prior=("$baseline"/Wayline-*-Apple-Silicon.dmg)
[[ ${#prior[@]} == 1 && -f "${prior[0]}" ]] || { echo 'Expected one baseline DMG pair' >&2; exit 1; }
prior_base="${prior[0]%-Apple-Silicon.dmg}"
[[ -f "$prior_base-Intel.dmg" ]]
package_slice() (
slice="$1"
case "$slice" in
    arm64) chip=Apple-Silicon ;;
    x86_64) chip=Intel ;;
esac
app=".build/release/$slice/Wayline.app"
verify_app() {
    ./Scripts/verify-release.sh "$1" "$leaf" "$slice"
    cmp "$1/Contents/Resources/WaylineCore-source.tar.gz" "$stage/$base-WaylineCore-source.tar.gz"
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
name="$base-$chip"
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
./Scripts/verify-helper-update.sh "$prior_base-$chip.dmg" "$work/mount/Wayline.app" "$leaf" "$slice" || {
    status=$?
    [[ $status == 3 ]] || exit "$status"
    touch "$stage/helper-change"
}
hdiutil detach -quiet "$work/mount"
mounted=false
./Scripts/package-install-zip.sh "$app" "$stage/$base-Install.txt" "$stage/$name.zip" "$leaf" "$slice"
mv "$work/$name.dmg" "$stage/"
)
package_slice arm64
package_slice x86_64
[[ ! -e "$stage/helper-change" ]] || exit 1
(
    cd "$stage"
    for item in *.dmg *.zip *.tar.gz; do
        shasum -a 256 "$item" > "$item.sha256"
    done
    shasum -a 256 *.dmg *.zip *.tar.gz *.txt > "$base-SHA256SUMS"
    shasum -a 256 -c "$base-SHA256SUMS"
)
# Keep prior artifacts untouched until both images pass the read-only checks.
mv "$stage/$base"-* dist/
printf '%s\n' dist/"$base"-*
