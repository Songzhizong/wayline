#!/bin/bash
# Signed anonymous XPC, file descriptors and subprocesses. The optional real
# Core uses a socket pair, a loopback sandbox and an in-memory proxy backend.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $EUID != 0 ]]
[[ $# == 0 || ( $# == 1 && "$1" == --runtime ) ]] || exit 64
umask 077
work=$(mktemp -d /private/tmp/wlh.XXXXXXXX)
trap 'rm -r "$work"' EXIT
mkdir -p "$work/run" "$work/Library/Wayline"
core="$work/Library/Wayline/WaylineCore"
leaf="$(python3 -I Scripts/signing.py)"
src=Packages/WaylineKit/Sources
if [[ $# == 0 ]]; then
    xcrun clang -Wall -Werror Tests/Helper/Core.c -o "$core"
    xcrun clang -Wall -Werror -O2 Tests/Helper/Core.c -o "$work/next"
    codesign -f --options runtime --timestamp=none -s "$leaf" -i local.wayline.fixture.core "$work/next"
else
    python3 -IB - "$work" <<'PY'
from pathlib import Path
import sys
sys.path.insert(0, 'Tests/Runtime')
import managed
work = Path(sys.argv[1])
managed.fixture(work / 'run').rename(work / 'Library/Wayline/WaylineCore')
(work / 'policy').write_text(managed.run.SANDBOX)
PY
fi
codesign -f --options runtime --timestamp=none -s "$leaf" -i local.wayline.fixture.core "$core"
chmod 755 "$core"
# Substitute only the deployment platform, using an ordinary user's private
# directory as /Library and /private/var/run. The XPC client and service share
# a test process whose signing identifier deliberately matches neither app.
{
    cat "$src"/WaylineNetworkValues/ProxyExceptions.swift
    cat "$src"/WaylineProxyService/{HelperProtocol,ServiceFiles,ProxyPlan,LocalProxyConflict,HelperLease,Transaction,TransactionBackend,TransactionJournal}.swift
    cat "$src"/WaylineHelper/{ListenerOwner,ManagedCore,CoreUpdate,TUNSupervisor}.swift
    sed '/^@main enum Daemon/,$d' "$src"/WaylineHelper/Daemon.swift
    sed '/^public actor HelperClient/,$d' "$src"/WaylineSystemProxy/HelperClient.swift
    cat Tests/Helper/Managed.swift
} | sed -E \
    -e '/^import (CWaylineTUN|WaylineNetworkValues|WaylineProxyService)$/d' \
    -e "s|\"/Library|\"$work/Library|g; s|\"/private/var/run|\"$work/run|g" \
    -e 's/local\.wayline\.(helper|app)"/local.wayline.fixture"/g' \
    -e 's|local\.wayline\.core"|local.wayline.fixture.core"|g' \
    -e 's/(st_uid|audit_token_to_[er]uid\(token\)|effectiveUserIdentifier) == 0/\1 == getuid()/g' \
    -e 's/supervised \? 0 : uid/supervised ? getuid() : uid/g' \
    -e "s|\"PATH\": \"/usr/bin:/bin:/usr/sbin:/sbin\"|\"PATH\": \"$work\"|g" \
    -e 's/UInt32\(PROC_ALL_PIDS\), 0/UInt32(PROC_PPID_ONLY), UInt32(getpid())/' \
    -e 's/NSXPCConnection\(machServiceName: .*$/NSXPCConnection(listenerEndpoint: fixtureListener.endpoint)/' \
    > "$work/Check.swift"
if grep -E 'NSXPCConnection\(machServiceName:|"/private/var/run|"/Library/' "$work/Check.swift"; then exit 1; fi
if [[ $# == 0 ]]; then
    xcrun swiftc -package-name WaylineKit -swift-version 6 -parse-as-library "$work/Check.swift" -lbsm -o "$work/check"
    codesign -f --options runtime --timestamp=none -s "$leaf" -i local.wayline.fixture "$work/check"
    "$work/check"
    exit
fi

# Keep the desktop trust check and bundle layout. Use a distinct fixture
# identity, a short private socket path and no command to flush the DNS cache.
source Scripts/modules.sh
WAYLINE_CONFIGURATION=release build_modules "$(uname -m)" "$work"
app="$work/Trial.app"
mkdir -p "$work/desktop" "$app/Contents/"{MacOS,Resources}
cp Configuration/CommandLineInfo.plist "$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string local.wayline.fixture "$app/Contents/Info.plist"
sed -e "s|/private/var/run/wl-|$work/run/wl-|g" -e 's/"local\.wayline\.core"/"local.wayline.fixture.core"/g' \
    "$src/WaylineBridgeMihomo/CoreProcess.swift" > "$work/CoreProcess.swift"
xcrun swiftc -package-name waylinekit -D MANAGED_RUNTIME "${flags[@]}" "$work"/{Check,CoreProcess}.swift \
    "$src/WaylineBridgeMihomo/"{MihomoController,CountrySnapshot,DNSProcess,DNSProbeReport}.swift \
    "${objects[@]}" -lbsm -o "$app/Contents/MacOS/Wayline"
codesign -f --options runtime --timestamp=none -s "$leaf" -i local.wayline.fixture "$app"
codesign --verify --strict --deep "$app"
port="$(python3 -IB -c 'import sys; sys.path.insert(0,"Tests/Runtime"); from loopback import bind, port; print(port(bind()))')"
/usr/bin/sandbox-exec -p "$(cat "$work/policy")" "$app/Contents/MacOS/Wayline" "$port"
