#!/bin/bash
# Read-only. No registration, unregistration, probe or settings launch.
set -euo pipefail
cd "$(dirname "$0")"
[[ $EUID != 0 && ! -L Artifacts ]] || { echo "Failed check at line $LINENO" >&2; exit 1; }
app=Artifacts/WaylineHelperLabC.app
contents=$app/Contents
manager=$contents/MacOS/WaylineLabManager
helper=$contents/Helpers/WaylineLabDaemon
label=local.wayline.helperlab.c.daemon
mach=local.wayline.helperlab.c.probe
plist=$contents/Library/LaunchDaemons/$label.plist
leaf=$(../Scripts/identity.sh)
echo "app=$PWD/$app user=$EUID"
[[ -x $manager && -x $helper && -z $(find "$app" -type l -print) ]] || { echo "Failed check at line $LINENO" >&2; exit 1; }
[[ -z $(find "$app" \( ! -user "$EUID" -o -perm -0020 -o -perm -0002 \) -print) ]] || { echo "Failed check at line $LINENO" >&2; exit 1; }
plutil -lint "$plist" "$contents/Info.plist"
cmp "$plist" Daemon.plist
cmp "$contents/Info.plist" Info.plist
[[ $(plutil -extract Label raw "$plist") == "$label" ]] || { echo "Failed check at line $LINENO" >&2; exit 1; }
[[ $(plutil -extract BundleProgram raw "$plist") == Contents/Helpers/WaylineLabDaemon ]] || { echo "Failed check at line $LINENO" >&2; exit 1; }
[[ $(/usr/libexec/PlistBuddy -c "Print :MachServices:$mach" "$plist") == true ]] || { echo "Failed check at line $LINENO" >&2; exit 1; }
for item in "$helper" "$app"; do
    id=$label
    binary=$helper
    if [[ $item == "$app" ]]; then id=local.wayline.helperlab.c.app; binary=$manager; fi
    codesign --verify --strict --all-architectures -R="identifier \"$id\" and certificate leaf = H\"$leaf\"" "$item"
    arches=$(xcrun lipo -archs "$binary")
    echo "$id $arches"
    [[ $arches == 'arm64 x86_64' || $arches == 'x86_64 arm64' ]] || { echo "Failed check at line $LINENO" >&2; exit 1; }
    for arch in arm64 x86_64; do
        codesign --arch "$arch" -dvvv "$item" 2>&1 | grep -E 'flags=.*\(runtime\)'
        xcrun vtool -arch "$arch" -show-build "$binary" | grep -E 'minos 15\.0$'
    done
    shasum -a 256 "$binary"
done
codesign --verify --deep --strict --all-architectures "$app"
shasum -a 256 "$plist" "$contents/Info.plist"
for path in "/Library/LaunchDaemons/$label.plist" "/Library/PrivilegedHelperTools/$label" "/Applications/WaylineHelperLabC.app"; do
    [[ ! -e "$path" && ! -L "$path" ]] || { echo "Collision: $path"; exit 1; }
done
if result=$(launchctl print "system/$label" 2>&1); then
    echo "System job exists"; exit 1
else
    rc=$?
    [[ $rc == 113 && $result == *"Could not find service"* ]] || { echo "$result"; exit 1; }
fi
launchctl print system | awk -v name="$mach" 'index($0,name){found=1} END{if(found){print "Mach name collision";exit 1}}'
state=$("$manager" status)
echo "SMAppService.status=$state"
case "$state" in
    notRegistered) ;;
    notFound) echo "REVIEW: no status record resolved. Check BTM logs before any first attempt."; exit 65 ;;
    *) echo "BLOCKED: unexpected status $state"; exit 1 ;;
esac
echo "PASS local preflight only. No notarization. User-writable development path."
