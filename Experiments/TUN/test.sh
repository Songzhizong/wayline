#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
[[ $EUID != 0 ]]
identity=$(../Helper/Scripts/identity.sh)
mkdir -p .build
work=$(mktemp -d .build/run.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
install_id=$(uuidgen)
for role in broker core other; do
    xcrun clang -mmacosx-version-min=15.0 -Wall -Wextra -Werror -DLEAF="\"$identity\"" \
        -DINSTALL="\"$install_id\"" handoff.c -framework CoreFoundation -framework Security -lbsm -o "$work/$role"
    codesign -f --timestamp=none -o runtime -i "local.wayline.tunlab.$role" -s "$identity" "$work/$role"
    codesign --verify --strict "$work/$role"
done
(
    cd "$work"
    for scenario in ok wrongSignerID wrongUser wrongPID wrongInstall stale expired replay interrupted; do
        ./broker "$scenario"
    done
)
python3 -I -B verify.py
python3 -I -B test_traffic.py
