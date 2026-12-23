#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
[[ $EUID != 0 && ! -L Artifacts && ! -L Work ]] || { echo "Failed check at line $LINENO" >&2; exit 1; }
mkdir -p Artifacts Work/{cache,temp}
export TMPDIR="$PWD/Work/temp"
dest=Artifacts/WaylineHelperLabC.app
[[ ! -e $dest && ! -L $dest ]] || { echo 'Refusing to overwrite candidate. Check registration before removal.'; exit 1; }
leaf=$(../Scripts/identity.sh)
[[ $leaf =~ ^[A-F0-9]{40}$ ]] || { echo "Failed check at line $LINENO" >&2; exit 1; }
work=$(mktemp -d "$PWD/Work/build.XXXXXXXX")
app=$work/WaylineHelperLabC.app
contents=$app/Contents
mkdir -p "$contents"/{Helpers,MacOS,Library/LaunchDaemons}
daemon=local.wayline.helperlab.c.daemon
install -m 644 Info.plist "$contents/Info.plist"
install -m 644 Daemon.plist "$contents/Library/LaunchDaemons/$daemon.plist"
echo "let ownerUID: UInt32 = $EUID" > "$work/Owner.swift"
echo "let leaf = \"$leaf\"" > "$work/Signing.swift"
for role in Daemon Manager; do
    dir=Helpers
    if [[ $role == Manager ]]; then dir=MacOS; fi
    for arch in arm64 x86_64; do
        xcrun swiftc -swift-version 6 -target "$arch-apple-macosx15.0" -module-cache-path Work/cache \
          ../Sources/Shared.swift Identity.swift "$work/Owner.swift" "$work/Signing.swift" "$role.swift" -o "$work/$role-$arch"
    done
    xcrun lipo -create "$work/$role-"{arm64,x86_64} -output "$contents/$dir/WaylineLab$role"
done
codesign --options runtime --timestamp=none -f -s "$leaf" -i "$daemon" "$contents/Helpers/WaylineLabDaemon"
codesign --options runtime --timestamp=none -f -s "$leaf" "$app"
chmod 755 "$app" "$contents" "$contents"/{Helpers,Library,Library/LaunchDaemons,MacOS,_CodeSignature,Helpers/WaylineLabDaemon,MacOS/WaylineLabManager}
chmod 644 "$contents/_CodeSignature/CodeResources"
codesign --verify --deep --strict --all-architectures "$app"
mv "$app" "$dest"
echo "Built $dest for UID $EUID"
find "$dest" -type f -exec shasum -a 256 {} + > Work/package.sha256
