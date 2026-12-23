#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/modules.sh
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
build_modules "$(uname -m)" "$work/check"
xcrun swiftc "${flags[@]}" Packages/WaylineKit/Sources/WaylineHelper/ListenerOwner.swift \
    Tests/Helper/Owner.swift "${objects[@]}" -o "$work/check-owner"
leaf="$(python3 -I Scripts/signing.py)"
codesign --force --options runtime --timestamp=none --identifier local.wayline.listener-test --sign "$leaf" "$work/check-owner"
python3 -IB Tests/Helper/owner.py .build/Wayline.app/Contents/Helpers/WaylineCore "$work/check-owner"
xcrun swiftc -swift-version 6 -parse-as-library Packages/WaylineKit/Sources/WaylineHelper/LeaseTimer.swift \
    Tests/Helper/Timer.swift -o "$work/check-timer"
"$work/check-timer"
