#!/bin/bash
# Exercise the signed core, real Swift owner and controller without app data.
set -eu
cd "$(dirname "$0")/../.."
umask 077
work=$(mktemp -d /private/tmp/wltests.XXXXXXXX)
trap 'rm -r "$work"' EXIT
src=Packages/WaylineKit/Sources
source Scripts/modules.sh
build_modules "$(uname -m)" "$work"
xcrun swiftc -package-name waylinekit -D DEBUG "${flags[@]}" \
    "$src/WaylineBridgeMihomo/"{CoreProcess,MihomoController,CountrySnapshot,DNSProcess,DNSProbeReport}.swift Tests/Process/{ProcessTests,Concurrency}.swift \
    "${objects[@]}" -o "$work/test"
python3 -I Tests/Process/fixture.py "$work" "${1:-WaylineCore/.build/WaylineCore}"
python3 -I Tests/Process/orphan.py "${1:-WaylineCore/.build/WaylineCore}"
python3 -I Tests/Process/dns.py "${1:-WaylineCore/.build/WaylineCore}"
python3 -I Tests/Process/concurrency.py "$work" "${1:-WaylineCore/.build/WaylineCore}"
