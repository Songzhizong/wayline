#!/bin/bash
# Exercise the signed core, real Swift owner and controller without app data.
set -eu
cd "$(dirname "$0")/../.."
umask 077
work=$(mktemp -d /private/tmp/wltests.XXXXXXXX)
trap 'rm -r "$work"' EXIT
src=Packages/WaylineKit/Sources
xcrun clang -I "$src/CWaylineHTTP/include" -c "$src/CWaylineHTTP/WaylineHTTP.c" -o "$work/http.o"
xcrun swiftc -D DEBUG -swift-version 6 -parse-as-library -I "$src/CWaylineHTTP/include" \
    "$src/WaylineBridgeMihomo/"{CoreProcess,MihomoController,CountrySnapshot}.swift Tests/Process/ProcessTests.swift \
    "$work/http.o" -lcurl -o "$work/test"
python3 -I Tests/Process/fixture.py "$work" "${1:-WaylineCore/.build/WaylineCore}"
python3 -I Tests/Process/orphan.py "${1:-WaylineCore/.build/WaylineCore}"
python3 -I Tests/Process/dns.py "${1:-WaylineCore/.build/WaylineCore}"
